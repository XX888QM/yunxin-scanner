import CoreData
import SwiftUI
import UniformTypeIdentifiers

struct ScanPageEditorView: View {
	@Environment(\.managedObjectContext) private var context
	@Environment(\.scenePhase) private var scenePhase
	@ObservedObject var scan: Scan
	let initialMatch: ScanSearchMatch?
	let initialRescanPageID: UUID?
	let initialRescanTaskID: UUID?
	@ObservedObject private var accessSession = ScanAccessSession.shared
	@ObservedObject private var ocr = OcrQueue.shared
	@FetchRequest(sortDescriptors: [NSSortDescriptor(keyPath: \Scan.timestamp, ascending: false)]) private var libraryScans: FetchedResults<Scan>
	@State private var grant: ScanAccessGrant?
	@State private var isAuthorizing = false
	@State private var authorizationError: String?
	@State private var selectedIDs = Set<NSManagedObjectID>()
	@State private var sourceGrants: [NSManagedObjectID: ScanAccessGrant] = [:]
	@State private var draggingID: NSManagedObjectID?
	@State private var undoPage: ScanCapture?
	@State private var quality: [NSManagedObjectID: [ScanQualityIssue]] = [:]
	@State private var ignoredQuality = Set<NSManagedObjectID>()
	@State private var editingPage: ScanCapture?
	@State private var showingExport = false
	@State private var showingCopyName = false
	@State private var copyTitle = ""
	@State private var showingRescanConfirmation = false
	@State private var rescanPage: ScanCapture?
	@State private var rescanConfirmedRevision: Int32?
	@State private var actionError: String?
	@State private var retryAction: (() -> Void)?

	init(scan: Scan, initialMatch: ScanSearchMatch?, initialRescanPageID: UUID? = nil, initialRescanTaskID: UUID? = nil) {
		_scan = ObservedObject(wrappedValue: scan)
		self.initialMatch = initialMatch
		self.initialRescanPageID = initialRescanPageID
		self.initialRescanTaskID = initialRescanTaskID
	}

	private var hasAccess: Bool {
		guard let grant else { return false }
		do { try accessSession.validate(grant, scans: [scan]); return true } catch { return false }
	}
	private var orderedPages: [ScanCapture] { scan.capturesArray }
	private var selectedPages: [ScanCapture] {
		let all = libraryScans.flatMap(\.capturesArray)
		let byID = Dictionary((orderedPages + all).map { ($0.objectID, $0) }, uniquingKeysWith: { first, _ in first })
		return selectedIDs.compactMap { byID[$0] }.sorted { lhs, rhs in
			let leftScan = lhs.parent?.timestamp ?? .distantPast
			let rightScan = rhs.parent?.timestamp ?? .distantPast
			if leftScan != rightScan { return leftScan < rightScan }
			return lhs.order < rhs.order
		}
	}
	private var exportPages: [ScanCapture] { selectedIDs.isEmpty ? orderedPages : selectedPages }

	var body: some View {
		Group {
			if !hasAccess {
				VStack(spacing: 12) {
					if isAuthorizing {
						ProgressView()
						Text(L10n.t("正在验证…", "Authenticating…"))
					} else {
						Image(systemName: "lock.circle").font(.system(size: 28)).foregroundColor(ScanTheme.muted)
						Text(authorizationError ?? L10n.t("验证已取消或未完成。请重试，或返回扫描件。", "Authentication was canceled or did not complete. Retry or go back to Scans."))
							.multilineTextAlignment(.center)
							.accessibilityIdentifier("pages.authorization.error")
						Button(L10n.t("重试验证", "Retry authentication")) {
							authorizationError = nil
							Task { await authorize() }
						}
					.buttonStyle(SettingsPressStyle())
					.accessibilityIdentifier("pages.authorization.retry")
					}
				}
				.frame(maxWidth: .infinity, maxHeight: .infinity).padding(24).background(ScanTheme.canvas.ignoresSafeArea())
			} else {
				List {
					Section {
						ForEach(orderedPages, id: \.objectID) { page in pageRow(page) }
						.onMove(perform: movePages)
					}
					Section(L10n.t("跨文件合并", "Merge from another scan")) {
						ForEach(libraryScans.filter { $0.objectID != scan.objectID && !$0.isDeleted && $0.deletedAt == nil }, id: \.objectID) { source in
							if source.locked && !sourceIsAuthorized(source) {
								Button(L10n.t("解锁后选择页面", "Unlock to choose pages")) { authorizeSource(source) }.buttonStyle(.borderless)
							} else {
								DisclosureGroup(source.title ?? L10n.t("未命名扫描件", "Untitled scan")) {
									ForEach(source.capturesArray, id: \.objectID) { page in
										Button { toggleSelection(page) } label: {
											Label(L10n.t("第 \(Int(page.order) + 1) 页", "Page \(Int(page.order) + 1)"), systemImage: selectedIDs.contains(page.objectID) ? "checkmark.circle.fill" : "circle")
										}
						.buttonStyle(.borderless)
						.accessibilityIdentifier("pages.merge.page.\(source.id?.uuidString.lowercased() ?? "missing").\(Int(page.order) + 1)")
						.accessibilityAddTraits(selectedIDs.contains(page.objectID) ? .isSelected : [])
						.accessibilityValue(selectedIDs.contains(page.objectID) ? "selected" : "unselected")
									}
								}
							}
						}
					}
				}
				.listStyle(.insetGrouped)
				.navigationTitle(L10n.t("页面整理", "Pages"))
				.toolbar {
					ToolbarItem(placement: .navigationBarLeading) { EditButton().accessibilityIdentifier("pages.reorder") }
					ToolbarItemGroup(placement: .navigationBarTrailing) {
						Button { rotateSelection() } label: { Image(systemName: "rotate.right") }.disabled(selectedIDs.isEmpty).accessibilityIdentifier("pages.rotate")
						Button { beginExport() } label: { Image(systemName: "square.and.arrow.up") }
						Button { copyTitle = scan.title ?? ""; showingCopyName = true } label: { Image(systemName: "doc.on.doc") }
							.accessibilityLabel(L10n.t("合并并另存", "Merge and save copy"))
							.accessibilityIdentifier("pages.copy.open").disabled(selectedIDs.isEmpty)
					}
				}
				.safeAreaInset(edge: .bottom) {
					if let undoPage {
						Button(L10n.t("已删除一页 · 撤销", "Page deleted · Undo")) { restore(undoPage) }
						.frame(maxWidth: .infinity).padding().background(ScanTheme.well)
						.accessibilityIdentifier("pages.undo")
					}
				}
			}
		}
		.background(ScanTheme.canvas.ignoresSafeArea())
		.task {
			await authorize()
			guard hasAccess, let initialRescanPageID,
				AppState.shared.pendingOCRConfirmationPageID == initialRescanPageID,
				let page = orderedPages.first(where: { $0.id == initialRescanPageID }) else { return }
			AppState.shared.pendingOCRConfirmationPageID = nil
			AppState.shared.pendingOCRConfirmationTaskID = nil
			requestRescan(page)
		}
		.onChange(of: scenePhase) { phase in
			accessSession.sceneDidChange(phase)
			if phase != .active { clearProtectedState() }
			else { Task { await authorize() } }
		}
		.onChange(of: accessSession.generation) { _ in clearProtectedState() }
		.onChange(of: scan.locked) { _ in clearProtectedState() }
		.onDisappear { clearProtectedState() }
		.sheet(isPresented: $showingExport) { exportSheet }
		.sheet(isPresented: Binding(get: { editingPage != nil }, set: { if !$0 { editingPage = nil } })) {
			if let page = editingPage { OCRPageEditorSheet(page: page, grant: grant, access: accessSession) }
		}
		.alert(L10n.t("另存为扫描件", "Save as scan"), isPresented: $showingCopyName) {
			TextField(L10n.t("标题", "Title"), text: $copyTitle).accessibilityIdentifier("pages.copy.title")
			Button(L10n.t("取消", "Cancel"), role: .cancel) {}.accessibilityIdentifier("pages.copy.cancel")
			Button(L10n.t("另存", "Save copy")) { makeCopy() }.accessibilityIdentifier("pages.copy.confirm")
		} message: { Text(L10n.t("所选页面将按原图字节另存。", "Selected pages are copied with their original image bytes.")) }
		.alert(L10n.t("重新识别文字？", "Recognize this page again?"), isPresented: $showingRescanConfirmation) {
			Button(L10n.t("取消", "Cancel"), role: .cancel) { rescanPage = nil; rescanConfirmedRevision = nil }
			Button(L10n.t("重新识别", "Recognize again")) { confirmRescan() }
		} message: { Text(L10n.t("本页已有手动修订或抑制记录；重新识别会替换这些记录。", "This page has corrected or hidden OCR. Re-recognition replaces those edits.")) }
		.alert(L10n.t("操作未保存", "Could not save"), isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
			Button(L10n.t("取消", "Cancel"), role: .cancel) { retryAction = nil }
			if retryAction != nil { Button(L10n.t("重试", "Retry")) { let action = retryAction; retryAction = nil; action?() } }
		} message: { Text(actionError ?? "") }
	}

	private func pageRow(_ page: ScanCapture) -> some View {
		VStack(alignment: .leading, spacing: 10) {
			HStack(spacing: 12) {
				Button { toggleSelection(page) } label: {
					Image(uiImage: page.thumbnail ?? UIImage()).resizable().aspectRatio(contentMode: .fill)
						.frame(width: 76, height: 100).clipped().overlay(alignment: .topLeading) {
							if selectedIDs.contains(page.objectID) { Image(systemName: "checkmark.circle.fill").foregroundColor(ScanTheme.gold).padding(4) }
						}
				}
				.buttonStyle(.plain)
				.accessibilityLabel(L10n.t("选择第 \(Int(page.order) + 1) 页", "Select page \(Int(page.order) + 1)"))
				.accessibilityIdentifier("pages.page.\(Int(page.order) + 1)")
				.accessibilityAddTraits(selectedIDs.contains(page.objectID) ? .isSelected : [])
				.accessibilityValue(String(page.rotationQuarterTurns))
				.onDrag { draggingID = page.objectID; return NSItemProvider(object: page.objectID.uriRepresentation() as NSURL) }
				.onDrop(of: [UTType.url], delegate: ScanPageDropDelegate(page: page, scan: scan, edits: ScanPageEdits(access: accessSession), grant: grant, draggingID: $draggingID, onError: presentError))
				VStack(alignment: .leading, spacing: 6) {
					Text(L10n.t("第 \(Int(page.order) + 1) 页", "Page \(Int(page.order) + 1)" )).font(.headline)
					if let match = initialMatch, match.page.pageID == page.id, let current = match.current(in: scan) {
						Text(current.snippet).font(.caption).foregroundColor(ScanTheme.gold).lineLimit(2)
					}
					HStack {
						Button(L10n.t("OCR 编辑", "Edit OCR")) { editingPage = page }
							.buttonStyle(.borderless).accessibilityIdentifier("pages.ocr.edit.\(Int(page.order) + 1)")
						Button(L10n.t("重识别", "Rescan")) { requestRescan(page) }
							.buttonStyle(.borderless).accessibilityIdentifier("pages.rescan.\(Int(page.order) + 1)")
						Button(role: .destructive) { delete(page) } label: { Image(systemName: "trash") }
							.disabled(undoPage != nil).buttonStyle(.borderless)
							.accessibilityIdentifier("pages.delete.\(Int(page.order) + 1)")
					}
					.font(.caption)
				}
				Spacer(minLength: 0)
			}
			if let issues = quality[page.objectID], !issues.isEmpty, !ignoredQuality.contains(page.objectID) {
				qualityNotice(issues, page: page)
			}
		}
		.padding(.vertical, 4)
		.task(id: "\(page.objectID.uriRepresentation().absoluteString)-\(page.imageRevision)-\(page.contentRevision)") { await assess(page) }
	}

	private func qualityNotice(_ issues: [ScanQualityIssue], page: ScanCapture) -> some View {
		VStack(alignment: .leading, spacing: 7) {
			Text(issues.map(issueTitle).joined(separator: " · ")).font(.caption).foregroundColor(ScanTheme.ink)
			Text(L10n.t("这是本机启发式提醒，不能确认整页完整。", "Local heuristic only; it cannot confirm page completeness.")).font(.caption2).foregroundColor(ScanTheme.muted)
			HStack {
				Button(L10n.t("重扫此页", "Rescan page")) {
					guard let grant, hasAccess else { return }
					CameraScanViewModel.shared.present(.replace(page, grant))
				}.buttonStyle(.borderless).accessibilityIdentifier("pages.quality.rescan.\(Int(page.order) + 1)")
				Button(L10n.t("忽略", "Ignore")) { ignoredQuality.insert(page.objectID) }
					.buttonStyle(.borderless).accessibilityIdentifier("pages.quality.ignore.\(Int(page.order) + 1)")
			}
			.font(.caption)
		}
		.padding(10).frame(maxWidth: .infinity, alignment: .leading).background(ScanTheme.well, in: RoundedRectangle(cornerRadius: 12))
	}

	@ViewBuilder private var exportSheet: some View {
		let source = exportPages.first?.parent ?? scan
		let references = exportPages.compactMap { page -> ScanPageReference? in
			guard let scanID = page.parent?.id, let pageID = page.id else { return nil }
			return ScanPageReference(scanID: scanID, pageID: pageID)
		}
		let seed = ScanExportRequest(pages: references, kind: .pdf, options: ScanExportOptions(), targetBytes: nil, redactions: [], displayName: source.title ?? L10n.t("扫描件", "Scan"))
		if source.scanCategory == .identity {
			ScanIdentityExportView(scan: source, seed: seed, layout: .pages) { showingExport = false }
		} else {
			ScanExportSheet(request: seed)
		}
	}

	private func authorize() async {
		guard !isAuthorizing, scenePhase == .active else { return }
		isAuthorizing = true; defer { isAuthorizing = false }
		do { let newGrant = try await accessSession.authorize(scans: [scan], reason: L10n.t("整理扫描页面", "Edit scan pages")); try accessSession.validate(newGrant, scans: [scan]); grant = newGrant }
		catch {
			grant = nil
			authorizationError = L10n.t("验证已取消或未成功。你可以重试，或返回扫描件。", "Authentication was canceled or did not complete. You can retry or go back to Scans.")
		}
	}

	private func assess(_ page: ScanCapture) async {
		ignoredQuality.remove(page.objectID)
		guard let data = page.imageData else { quality[page.objectID] = [.insufficientEvidence]; return }
		let imageRevision = page.imageRevision, contentRevision = page.contentRevision, pageID = page.objectID
		let textRects = page.currentOCRItems.map { CGRect(x: $0.boxX, y: $0.boxY, width: $0.boxWidth, height: $0.boxHeight) }
		let worker = Task.detached(priority: .utility) {
			guard !Task.isCancelled, let image = UIImage(data: data) else { return [ScanQualityIssue.insufficientEvidence] }
			return ScanQuality.assess(image: image, textRects: textRects)
		}
		let result = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
		guard !Task.isCancelled, hasAccess, let current = scan.capturesArray.first(where: { $0.objectID == pageID }), current.imageRevision == imageRevision, current.contentRevision == contentRevision else { return }
		quality[pageID] = result
	}

	private func movePages(from offsets: IndexSet, to destination: Int) {
		guard hasAccess else { return }
		var pages = orderedPages
		pages.move(fromOffsets: offsets, toOffset: destination)
		do { try ScanPageEdits(access: accessSession).reorder(pages, in: scan, grant: grant!); selectedIDs.removeAll() }
		catch { presentError(error, retry: { self.movePages(from: offsets, to: destination) }) }
	}

	private func toggleSelection(_ page: ScanCapture) {
		if !selectedIDs.insert(page.objectID).inserted { selectedIDs.remove(page.objectID) }
	}

	private func rotateSelection() {
		let pages = selectedPages
		let sources = Array(Set(pages.compactMap(\.parent)))
		guard hasAccess, !pages.isEmpty else { return }
		Task {
			do {
				let rotationGrant = try await accessSession.authorize(scans: sources, reason: L10n.t("旋转所选页面", "Rotate selected pages"))
				try accessSession.validate(rotationGrant, scans: sources)
				try ScanPageEdits(access: accessSession).rotate(pages, by: 1, grant: rotationGrant)
				selectedIDs.removeAll()
			} catch { presentError(error, retry: { self.rotateSelection() }) }
		}
	}

	private func delete(_ page: ScanCapture) {
		guard hasAccess else { return }
		let action = { [weak page] in guard let page, let grant = self.grant else { return }; do { try ScanPageEdits(access: self.accessSession).trash(page, grant: grant); self.undoPage = page } catch { self.presentError(error, retry: { self.delete(page) }) } }
		action()
	}

	private func restore(_ page: ScanCapture) {
		guard hasAccess else { return }
		do { try ScanPageEdits(access: accessSession).restore(page, grant: grant!); undoPage = nil }
		catch { presentError(error, retry: { self.restore(page) }) }
	}

	private func makeCopy() {
		let pagesToCopy = selectedPages
		let sources = Array(Set(pagesToCopy.compactMap(\.parent)))
		guard !pagesToCopy.isEmpty, !copyTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
		Task {
			do {
				let copyGrant = try await accessSession.authorize(scans: sources, reason: L10n.t("合并并另存扫描页面", "Merge and save scan pages"))
				_ = try ScanPageEdits(access: accessSession).copy(pages: pagesToCopy, title: copyTitle, in: context, grant: copyGrant)
				showingCopyName = false; selectedIDs.removeAll()
			} catch {
				showingCopyName = false; presentError(error, retry: { self.makeCopy() })
			}
		}
	}

	private func beginExport() {
		guard hasAccess else { return }
		let sourceIDs = Set(exportPages.compactMap { $0.parent?.objectID })
		guard sourceIDs.count <= 1 else {
			actionError = L10n.t("选页导出一次只能来自同一份扫描件；跨文件页面可用“合并并另存”。", "Selected-page export supports one scan at a time. Use Save copy to merge scans.")
			retryAction = nil; return
		}
		showingExport = true
	}
	private func requestRescan(_ page: ScanCapture) {
		guard hasAccess else { return }
		rescanPage = page
		rescanConfirmedRevision = page.contentRevision
		if page.currentOCRItems.contains(where: { $0.correctedText != nil || $0.isSuppressed }) { showingRescanConfirmation = true }
		else { confirmRescan() }
	}
	private func confirmRescan() {
		guard let page = rescanPage, let confirmedRevision = rescanConfirmedRevision, let grant, hasAccess else { return }
		let accepted = ocr.enqueueConfirmedReRecognition(capture: page, confirmedContentRevision: confirmedRevision, access: accessSession, grant: grant)
		if !accepted { presentError(ScanPageEditError.stale) }
		else if let initialRescanTaskID { try? ScanTaskStore().remove(id: initialRescanTaskID) }
		rescanPage = nil; rescanConfirmedRevision = nil; showingRescanConfirmation = false
	}
	private func authorizeSource(_ source: Scan) {
		Task {
			do {
				let sourceGrant = try await accessSession.authorize(scans: [source], reason: L10n.t("查看并合并受保护的扫描件", "Unlock a scan to merge its pages"))
				try accessSession.validate(sourceGrant, scans: [source]); sourceGrants[source.objectID] = sourceGrant
			} catch { presentError(error) }
		}
	}
	private func sourceIsAuthorized(_ source: Scan) -> Bool {
		guard let sourceGrant = sourceGrants[source.objectID] else { return false }
		return (try? accessSession.validate(sourceGrant, scans: [source])) != nil
	}
	private func issueTitle(_ issue: ScanQualityIssue) -> String {
		switch issue {
		case .possibleBlur: return L10n.t("可能模糊", "Possible blur")
		case .possibleGlare: return L10n.t("可能反光", "Possible glare")
		case .possibleCrop: return L10n.t("文字靠近边缘", "Text near page edge")
		case .insufficientEvidence: return L10n.t("证据不足", "Insufficient evidence")
		}
	}
	private func clearProtectedState() {
		grant = nil; sourceGrants.removeAll(); selectedIDs.removeAll(); editingPage = nil
		showingExport = false; showingCopyName = false; showingRescanConfirmation = false
		rescanPage = nil; rescanConfirmedRevision = nil; draggingID = nil
	}
	private func presentError(_ error: Error) { presentError(error, retry: nil) }
	private func presentError(_ error: Error, retry: (() -> Void)?) {
		actionError = error.localizedDescription; retryAction = retry
	}
}

private struct ScanPageDropDelegate: DropDelegate {
	let page: ScanCapture
	let scan: Scan
	let edits: ScanPageEdits
	let grant: ScanAccessGrant?
	@Binding var draggingID: NSManagedObjectID?
	let onError: (Error) -> Void

	func dropEntered(info: DropInfo) {
		guard let draggingID, let grant, let moving = scan.capturesArray.first(where: { $0.objectID == draggingID }), moving.objectID != page.objectID else { return }
		var pages = scan.capturesArray
		guard let from = pages.firstIndex(of: moving), let to = pages.firstIndex(of: page) else { return }
		pages.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
		do { try edits.reorder(pages, in: scan, grant: grant) } catch { onError(error) }
	}
	func performDrop(info: DropInfo) -> Bool { draggingID = nil; return true }
}

private struct OCRPageEditorSheet: View {
	@Environment(\.dismiss) private var dismiss
	@Environment(\.managedObjectContext) private var context
	@Environment(\.scenePhase) private var scenePhase
	@ObservedObject var page: ScanCapture
	let grant: ScanAccessGrant?
	@ObservedObject var access: ScanAccessSession
	#if DEBUG && targetEnvironment(simulator) && !WIDGET
	@ObservedObject private var revisionRaceGate = ScannerOCRRevisionRaceGate.shared
	#endif
	@State private var texts: [UUID: String] = [:]
	@State private var suppressed = Set<UUID>()
	@State private var selectedItemID: UUID?
	@State private var openedItemIDs = Set<UUID>()
	@State private var openedContentRevision: Int32?
	@State private var errorText: String?

	private var hasCurrentAccess: Bool {
		guard scenePhase == .active, !page.isDeleted, page.deletedAt == nil,
		      let grant, let scan = page.parent, let openedContentRevision,
		      (try? access.validate(grant, scans: [scan])) != nil,
		      page.contentRevision == openedContentRevision else { return false }
		return Set(page.currentOCRItems.compactMap(\.id)) == openedItemIDs
	}

	var body: some View {
		NavigationView {
			ScrollViewReader { proxy in
				Group {
				if hasCurrentAccess {
				VStack(spacing: 0) {
					OCRPageCanvas(page: page, selectedItemID: $selectedItemID).frame(height: 190)
					List {
						ForEach(page.currentOCRItems, id: \.objectID) { item in
							if let id = item.id {
								VStack(alignment: .leading, spacing: 7) {
									Button { selectedItemID = id } label: {
										Label(L10n.t("第 \(Int(item.order) + 1) 行 · 点按定位", "Line \(Int(item.order) + 1) · Tap to locate"), systemImage: selectedItemID == id ? "scope" : "text.viewfinder")
											.font(.caption).foregroundColor(selectedItemID == id ? ScanTheme.gold : ScanTheme.muted)
									}.buttonStyle(.borderless)
									Text(L10n.t("原文：\(item.transcript ?? "")", "Original: \(item.transcript ?? "")"))
										.font(.caption).foregroundColor(ScanTheme.muted)
									HStack(alignment: .firstTextBaseline) {
										Text(L10n.t("修订：", "Edited:" )).font(.caption).foregroundColor(ScanTheme.muted)
										TextField(L10n.t("修订文字", "Corrected text"), text: Binding(get: { texts[id] ?? "" }, set: { texts[id] = $0 }))
											.accessibilityIdentifier("pages.ocr.corrected.\(Int(page.order) + 1).\(id.uuidString.lowercased())")
									}
									Toggle(L10n.t("抑制此行", "Hide this line"), isOn: Binding(get: { suppressed.contains(id) }, set: { value in
										if value { suppressed.insert(id) } else { suppressed.remove(id) }
									}))
								}
								.id(id)
							}
						}
						if page.currentOCRItems.isEmpty {
							Text(page.recognizedItemsArray.isEmpty
								? L10n.t("本页没有可编辑的当前 OCR。", "No current OCR rows to edit.")
								: L10n.t("这些识别属于旧图，不能编辑；请重新识别当前页面。", "These OCR rows belong to an older image and cannot be edited. Recognize the current page again."))
						}
					}
				}
				} else {
					Text(L10n.t("页面或访问已变化，请重新打开。", "Page or access changed. Reopen it."))
						.frame(maxWidth: .infinity, maxHeight: .infinity)
				}
				}
				.navigationTitle(L10n.t("OCR 纠错", "Edit OCR"))
				.toolbar {
					ToolbarItem(placement: .cancellationAction) { Button(L10n.t("取消", "Cancel")) { dismiss() } }
					ToolbarItem(placement: .confirmationAction) {
						Menu {
							Button(L10n.t("复制并保留换行", "Copy with line breaks")) { copy(preserveLineBreaks: true) }
								.accessibilityIdentifier("pages.ocr.copy.lines")
							Button(L10n.t("整理成段落复制", "Copy as paragraph")) { copy(preserveLineBreaks: false) }
								.accessibilityIdentifier("pages.ocr.copy.paragraph")
						} label: { Label(L10n.t("复制", "Copy"), systemImage: "doc.on.doc") }
						.disabled(!hasCurrentAccess || page.currentOCRItems.isEmpty)
					}
					ToolbarItem(placement: .bottomBar) {
						Button(L10n.t("保存修订", "Save edits")) { save() }
							.disabled(!hasCurrentAccess || page.currentOCRItems.isEmpty)
							.accessibilityIdentifier("pages.ocr.save")
					}
				}
				.alert(L10n.t("保存失败", "Save failed"), isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) { Button("OK", role: .cancel) {} } message: { Text(errorText ?? "") }
				.onAppear {
					openedContentRevision = page.contentRevision
					openedItemIDs = Set(page.currentOCRItems.compactMap(\.id))
					for item in page.currentOCRItems {
						guard let id = item.id else { continue }
						texts[id] = item.correctedText ?? item.transcript ?? ""
						if item.isSuppressed { suppressed.insert(id) }
					}
					selectedItemID = page.currentOCRItems.first?.id
				}
				.onChange(of: selectedItemID) { id in if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } } }
				.onChange(of: page.contentRevision) { revision in
					if let openedContentRevision, revision != openedContentRevision { invalidateDraft() }
				}
				.onChange(of: access.generation) { _ in invalidateDraft() }
				.onChange(of: scenePhase) { phase in if phase != .active { invalidateDraft() } }
				.onReceive(NotificationCenter.default.publisher(for: .NSManagedObjectContextObjectsDidChange, object: context)) { _ in
					if openedContentRevision != nil && !hasCurrentAccess { invalidateDraft() }
				}
			}
		}
		#if DEBUG && targetEnvironment(simulator) && !WIDGET
		.safeAreaInset(edge: .top, spacing: 0) {
			if revisionRaceGate.isEnabled && revisionRaceGate.isWaiting {
				VStack(spacing: 6) {
					Text("真实 OCR 已暂停，当前草稿仍可编辑")
					Button("继续真实 OCR") { revisionRaceGate.release() }
						.accessibilityIdentifier("ocr.revisionRace.release")
				}
				.frame(maxWidth: .infinity)
				.padding(8)
				.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
				.padding(.horizontal, 12)
			} else {
				EmptyView()
			}
		}
		#endif
	}

	private func invalidateDraft() {
		openedContentRevision = nil
		openedItemIDs.removeAll()
		texts.removeAll()
		suppressed.removeAll()
		selectedItemID = nil
		dismiss()
	}

	private func copy(preserveLineBreaks: Bool) {
		guard hasCurrentAccess else { return }
		UIPasteboard.general.string = ScanTextCopy.text(from: ScanTextCopy.drafts(from: page.currentOCRItems, textOverrides: texts, suppressedIDs: suppressed), preserveLineBreaks: preserveLineBreaks)
	}

	private func save() {
		guard hasCurrentAccess, let grant, let openedContentRevision else { errorText = L10n.t("页面或访问已变化，请重新打开。", "Page or access changed. Reopen it."); return }
		do {
			let items = page.currentOCRItems
			guard Set(items.compactMap(\.id)) == openedItemIDs else { throw ScanPageEditError.stale }
			let changes = items.compactMap { item -> (item: ScanRecognizedItem, text: String?, suppressed: Bool)? in
				guard let id = item.id, let text = texts[id] else { return nil }
				return (item, text == item.transcript ? nil : text, suppressed.contains(id))
			}
			try ScanPageEdits(access: access).correct(changes, on: page, expectedContentRevision: openedContentRevision, grant: grant)
			dismiss()
		} catch { errorText = error.localizedDescription }
	}
}

private struct OCRPageCanvas: View {
	let page: ScanCapture
	@Binding var selectedItemID: UUID?

	var body: some View {
		GeometryReader { geometry in
			if let image = page.image, image.size.width > 0, image.size.height > 0 {
				let scale = min(geometry.size.width / image.size.width, geometry.size.height / image.size.height)
				let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
				ZStack(alignment: .topLeading) {
					Image(uiImage: image).resizable().frame(width: size.width, height: size.height)
					ForEach(page.currentOCRItems, id: \.objectID) { item in
						let bounds = item.displayBounds
						if let id = item.id, bounds.width > 0, bounds.height > 0 {
							RoundedRectangle(cornerRadius: 3)
								.stroke(selectedItemID == id ? ScanTheme.gold : Color.blue.opacity(0.65), lineWidth: selectedItemID == id ? 2.5 : 1)
								.frame(width: bounds.width * size.width, height: bounds.height * size.height)
								.position(x: (bounds.minX + bounds.width / 2) * size.width, y: (1 - bounds.maxY + bounds.height / 2) * size.height)
								.contentShape(Rectangle()).onTapGesture { selectedItemID = id }
						}
					}
				}
				.frame(width: size.width, height: size.height).frame(maxWidth: .infinity, maxHeight: .infinity)
			} else {
				Text(L10n.t("无法读取原图", "Image unavailable")).frame(maxWidth: .infinity, maxHeight: .infinity)
			}
		}
		.background(ScanTheme.canvas)
	}
}
