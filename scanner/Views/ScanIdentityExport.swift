import CoreData
import SwiftUI
import UIKit

@MainActor
struct ScanIdentityExportView: View {
	private struct ResultPresentation: Identifiable {
		let id: UUID
		let request: ScanExportRequest
	}

	@Environment(\.dismiss) private var dismiss
	@Environment(\.managedObjectContext) private var context
	@Environment(\.scenePhase) private var scenePhase
	@ObservedObject var scan: Scan
	@ObservedObject private var access = ScanAccessSession.shared
	@State private var grant: ScanAccessGrant?
	@State private var isAuthorizing = false
	@State private var layout: ScanIdentityLayout
	@State private var selected: Set<UUID>
	@State private var turns: [UUID: Int16] = [:]
	@State private var masks: [UUID: [CGRect]] = [:]
	@State private var excludedAutomatic: [UUID: Set<UUID>] = [:]
	@State private var purpose = ""
	@State private var recipient = L10n.t("本人办理", "For the named person")
	@State private var dateText = Date.now.formatted(date: .numeric, time: .omitted)
	@State private var copyTitle = L10n.t("证件用途副本", "Identity copy")
	@State private var reviewState = ScanIdentityReviewState()
	@State private var status: String?
	@State private var accessNeedsReauthorization = false
	@State private var targetBytes: Int64?
	@State private var kind: ScanExportKind = .pdf
	@State private var quality: ScanExportQuality = .sharp
	@State private var filter: ScanExportFilter = .color
	@State private var paper: ScanExportPaper = .a4
	@State private var targetChoice = "none"
	@State private var targetWorkflow = ScanExportWorkflowState()
	@State private var searchable = true
	@State private var resultPresentation: ResultPresentation?
	@State private var pendingExclusion: (UUID, UUID)?
	@State private var showExclusionConfirmation = false
	@State private var showZoomPreview = false
	@State private var zoomPreview = ScanIdentityZoomState()
	private let seed: ScanExportRequest?
	private let onDone: (() -> Void)?
	private let onConfirmedRequest: ((ScanIdentityConfirmedRequest) -> Void)?
	private let initialPurpose: String
	private let identityMode: ScanIdentityExportMode
	private let sourceCategory: ScanCategory
	@State private var observedSourceObjectIDs: Set<NSManagedObjectID>
	@State private var pageImageRevisions: [UUID: Int32]
	@State private var pageContentRevisions: [UUID: [Int32]]

	init(scan: Scan, seed: ScanExportRequest? = nil, layout: ScanIdentityLayout = .pages, onDone: (() -> Void)? = nil, initialPurpose: String? = nil, packagePDFOnly: Bool = false, onConfirmedRequest: ((ScanIdentityConfirmedRequest) -> Void)? = nil) {
		self.scan = scan
		self.seed = seed
		self.onDone = onDone
		self.onConfirmedRequest = onConfirmedRequest
		self.initialPurpose = initialPurpose ?? ""
		self.sourceCategory = scan.scanCategory
		var observedObjectIDs: Set<NSManagedObjectID> = [scan.objectID]
		for page in scan.capturesArray {
			observedObjectIDs.insert(page.objectID)
			observedObjectIDs.formUnion(page.recognizedItemsArray.map(\.objectID))
		}
		_observedSourceObjectIDs = State(initialValue: observedObjectIDs)
		let revisions = Self.pageRevisions(scan)
		_pageImageRevisions = State(initialValue: revisions.image)
		_pageContentRevisions = State(initialValue: revisions.content)
		let mode: ScanIdentityExportMode = packagePDFOnly ? .package : .ordinary
		self.identityMode = mode
		_kind = State(initialValue: mode.initialKind(seed: seed))
		_purpose = State(initialValue: self.initialPurpose)
		_layout = State(initialValue: layout)
		_selected = State(initialValue: Set(seed?.pages.map(\.pageID) ?? scan.capturesArray.compactMap(\.id)))
		if let seed {
			_quality = State(initialValue: seed.options.quality)
			_filter = State(initialValue: seed.options.filter); _paper = State(initialValue: seed.options.paper)
			_targetBytes = State(initialValue: seed.targetBytes); _searchable = State(initialValue: seed.options.searchable)
			let choice = ScanExportSheet.targetChoice(for: seed.targetBytes)
			_targetChoice = State(initialValue: choice)
			_targetWorkflow = State(initialValue: ScanExportWorkflowState(customTargetText: choice == "custom" ? ScanExportSheet.megabyteText(for: seed.targetBytes) : ""))
		}
	}

	private var pages: [ScanCapture] {
		let values = scan.capturesArray.filter { page in page.id.map(selected.contains) == true }
		return values.sorted { $0.order < $1.order }
	}

	private var watermark: String {
		[purpose, recipient, dateText].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " · ")
	}

	private var customTargetBinding: Binding<String> {
		Binding(get: { targetWorkflow.customTargetText }, set: { value in
			guard value != targetWorkflow.customTargetText else { return }
			_ = targetWorkflow.editCustomTarget(value)
			targetChoice = "custom"
			targetBytes = nil
		})
	}

	private var targetChoiceBinding: Binding<String> {
		Binding(get: { targetChoice }, set: selectIdentityTarget)
	}

	private var draftKey: String {
		[layout == .pages ? "pages" : "frontBack", scan.capturesArray.sorted { $0.order < $1.order }.compactMap { page in page.id.map { "\($0):\(page.order):\(page.contentRevision):\(page.imageRevision):\(page.ocrRevision)" } }.joined(separator: ","), selected.sorted { $0.uuidString < $1.uuidString }.map(\.uuidString).joined(),
		 turns.sorted { $0.key.uuidString < $1.key.uuidString }.map { "\($0.key):\($0.value)" }.joined(),
		 masks.sorted { $0.key.uuidString < $1.key.uuidString }.map { "\($0.key):\($0.value)" }.joined(),
		 excludedAutomatic.sorted { $0.key.uuidString < $1.key.uuidString }.map { "\($0.key):\($0.value.sorted { $0.uuidString < $1.uuidString })" }.joined(),
		 purpose, recipient, dateText].joined(separator: "|")
	}

	private static func pageRevisions(_ scan: Scan) -> (image: [UUID: Int32], content: [UUID: [Int32]]) {
		var image: [UUID: Int32] = [:]
		var content: [UUID: [Int32]] = [:]
		for page in scan.capturesArray {
			guard let id = page.id else { continue }
			image[id] = page.imageRevision
			content[id] = [page.contentRevision, page.imageRevision, page.ocrRevision]
		}
		return (image, content)
	}

	private var prepareBlocker: String? {
		guard !readyToConfirm else { return nil }
		if pages.isEmpty { return L10n.t("请至少选择一页。", "Select at least one page.") }
		if layout == .frontBack, pages.count != 2 { return L10n.t("正反合页需要恰好选中两页。", "Front and back needs exactly two selected pages.") }
		if [purpose, recipient, dateText].contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
			return L10n.t("请填写用途、接收方和日期。", "Fill in the purpose, recipient and date.")
		}
		if !reviewState.watermarkConfirmed {
			return L10n.t("还需点「确认本次用途和水印」。离开 App 或改动用途、页面、遮挡、旋转后，都要重新确认。", "Tap “Confirm this purpose and watermark”. Confirm again after leaving the app or changing the purpose, pages, masks or rotation.")
		}
		if targetChoice == "custom", !targetWorkflow.hasAppliedCustomTarget(targetBytes) {
			return L10n.t("请先输入并应用自定义文件大小目标。", "Enter and apply the custom size target first.")
		}
		let unmasked = pages.first { page in
			guard page.ocrRevision != page.imageRevision, let id = page.id else { return false }
			return (masks[id] ?? []).isEmpty
		}
		if let unmasked {
			return L10n.t("第 \(unmasked.pageNumber) 页还没有可用的文字识别结果，请先在这一页手动添加遮挡。", "Page \(unmasked.pageNumber) has no current text recognition. Add a manual mask on it first.")
		}
		return L10n.t("还需点「我已核对所有所选页面」。离开 App 或改动页面、遮挡、旋转后，都要重新核对。", "Tap “I reviewed every selected page”. Review again after leaving the app or changing pages, masks or rotation.")
	}

	private var hasCurrentAccess: Bool {
		guard scenePhase == .active, !accessNeedsReauthorization, scan.scanCategory == sourceCategory, let grant else { return false }
		return (try? access.validate(grant, scans: [scan])) != nil
	}

	private var readyToConfirm: Bool {
		guard hasCurrentAccess, !pages.isEmpty,
		      identityMode.allowsFormatSelection || kind == .pdf,
		      reviewState.watermarkConfirmed,
		      !purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
		      !recipient.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
		      !dateText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
		      layout != .frontBack || pages.count == 2 else { return false }
		if targetChoice == "custom", !targetWorkflow.hasAppliedCustomTarget(targetBytes) { return false }
		return pages.allSatisfy { page in
			guard let id = page.id else { return false }
			let fresh = page.ocrRevision == page.imageRevision
			return (fresh || !(masks[id] ?? []).isEmpty) && reviewState.manualReviewRevisions[id] == Int64(page.contentRevision)
		}
	}

	var body: some View {
		NavigationView {
			ScrollView {
				VStack(alignment: .leading, spacing: 16) {
					if hasCurrentAccess, let grant {
						section(L10n.t("用途与接收方", "Purpose and recipient")) {
							TextField(L10n.t("用途", "Purpose"), text: $purpose).textFieldStyle(.roundedBorder).accessibilityIdentifier("identity.purpose")
							TextField(L10n.t("接收方", "Recipient"), text: $recipient).textFieldStyle(.roundedBorder).accessibilityIdentifier("identity.recipient")
							TextField(L10n.t("日期", "Date"), text: $dateText).textFieldStyle(.roundedBorder).accessibilityIdentifier("identity.date")
							TextField(L10n.t("副本名称", "Copy title"), text: $copyTitle).textFieldStyle(.roundedBorder).accessibilityIdentifier("identity.title")
							Button(reviewState.watermarkConfirmed ? L10n.t("已确认用途水印", "Purpose watermark confirmed") : L10n.t("确认本次用途和水印", "Confirm this purpose and watermark")) { reviewState.confirmPurpose() }
								.buttonStyle(SettingsPressStyle()).accessibilityIdentifier("identity.confirmWatermark")
						}
						section(L10n.t("页面和布局", "Pages and layout")) {
							HStack {
								layoutButton(.pages, title: L10n.t("逐页副本", "Separate pages"))
								layoutButton(.frontBack, title: L10n.t("正反合页", "Front and back"))
							}
							ForEach(scan.capturesArray, id: \.objectID) { page in
								if let id = page.id {
									Toggle(L10n.t("选择第 \(page.pageNumber) 页", "Include page \(page.pageNumber)"), isOn: Binding(get: { selected.contains(id) }, set: { include in
										if include { selected.insert(id) } else { selected.remove(id) }
									})).accessibilityIdentifier("identity.page.\(Int(page.order) + 1)")
								}
							}
							Text(layout == .frontBack ? L10n.t("需恰好选中两页；其他原件页不会被删除。当前：\(pages.count) 页。", "Select exactly two pages; other source pages remain unchanged. Selected: \(pages.count).") : L10n.t("按所选顺序逐页输出，共 \(pages.count) 页。", "Output each selected page in order: \(L10n.count(pages.count, "page"))."))
								.font(.system(size: 13)).foregroundColor(ScanTheme.muted)
						}
						section(L10n.t("逐页检查遮挡", "Review masks page by page")) {
							Text(L10n.t("自动识别可能漏掉证件信息。请逐页核对原件，必要时添加或调整遮挡，再确认每一页。", "Automatic detection may miss identity information. Review every source page and add or adjust masks as needed before confirming each page."))
								.font(.system(size: 13, weight: .medium)).foregroundColor(ScanTheme.gold)
							ForEach(pages, id: \.objectID) { page in
								if let id = page.id { pageEditor(page, id: id, grant: grant) }
							}
							Button(L10n.t("我已核对所有所选页面", "I reviewed every selected page")) {
								guard selectedReferences() != nil else { return }
								reviewState.recordReviewedPages(pages.compactMap { page in page.id.map { ($0, Int64(page.contentRevision)) } })
							}.buttonStyle(SettingsPressStyle()).accessibilityIdentifier("identity.reviewAll")
							if reviewState.manualReviewRevisions.count == pages.count && !pages.allSatisfy({ $0.ocrRevision == $0.imageRevision }) {
								Text(L10n.t("OCR 不完整：至少为每张未识别页面添加并核对手动遮挡。", "OCR is incomplete. Add and review a manual mask on each page without current OCR."))
									.foregroundColor(ScanTheme.gold).font(.system(size: 13))
							}
						}
						section(L10n.t("文件参数", "File settings")) {
							if identityMode.allowsFormatSelection {
								picker(title: L10n.t("格式", "Format"), values: [(.pdf, "PDF"), (.jpeg, L10n.t("图片", "Images")), (.text, L10n.t("文本", "Text"))], selection: $kind)
							}
							if kind != .text { picker(title: L10n.t("清晰度", "Quality"), values: ScanExportQuality.allCases.map { ($0, $0.title) }, selection: $quality) }
							picker(title: L10n.t("颜色", "Color"), values: ScanExportFilter.allCases.map { ($0, $0.title) }, selection: $filter)
							picker(title: L10n.t("纸张", "Paper"), values: ScanExportPaper.allCases.map { ($0, $0.title) }, selection: $paper)
							picker(title: L10n.t("文件大小目标", "Size target"), values: [("none", L10n.t("不限", "No limit")), ("2", "2 MB"), ("5", "5 MB"), ("10", "10 MB"), ("custom", L10n.t("自定义", "Custom"))], selection: targetChoiceBinding)
							if targetChoice == "custom" {
								HStack(spacing: 8) {
									TextField(L10n.t("MB", "MB"), text: customTargetBinding).textFieldStyle(.roundedBorder).keyboardType(.decimalPad).accessibilityIdentifier("identity.target.customMB")
									Button(L10n.t("应用目标", "Apply target"), action: applyIdentityTarget).disabled(!targetWorkflow.customTargetDraftIsDirty)
										.accessibilityIdentifier("identity.target.apply")
								}
							}
							Toggle(L10n.t("PDF 保留安全文字", "Keep safe text searchable in PDF"), isOn: $searchable)
						}
						Button(L10n.t("核对并生成预览", "Review and prepare preview"), action: confirmAndPrepare)
							.buttonStyle(SettingsPressStyle()).disabled(!readyToConfirm)
							.accessibilityIdentifier("identity.prepare")
						if let prepareBlocker {
							Text(prepareBlocker).font(.system(size: 13)).foregroundColor(ScanTheme.gold)
								.fixedSize(horizontal: false, vertical: true)
								.accessibilityIdentifier("identity.prepareBlocker")
						}
					} else {
						if grant == nil && status == nil {
							ProgressView(L10n.t("正在验证扫描件…", "Verifying scan access…"))
						} else if grant != nil {
							Text(L10n.t("扫描件或授权状态已变化。请关闭并重新打开后复核。", "Scan or access state changed. Close and reopen before reviewing again."))
								.font(.system(size: 14, weight: .semibold)).foregroundColor(ScanTheme.gold)
						}
					}
					if let status { Text(status).font(.system(size: 14, weight: .semibold)).foregroundColor(ScanTheme.ink) }
				}
				.padding(20)
			}
			.background(ScanTheme.canvas.ignoresSafeArea())
			.navigationTitle(L10n.t("证件用途副本", "Identity copy"))
			.navigationBarTitleDisplayMode(.inline)
			.toolbar { ToolbarItem(placement: .cancellationAction) { Button(L10n.t("关闭", "Close"), action: close).accessibilityIdentifier("identity.close") } }
			.confirmationDialog(L10n.t("移除自动遮挡？", "Remove automatic mask?"), isPresented: $showExclusionConfirmation) {
				Button(L10n.t("确认移除", "Confirm removal"), role: .destructive) {
					defer { pendingExclusion = nil }
					guard hasCurrentAccess, let (pageID, itemID) = pendingExclusion,
					      let page = pages.first(where: { $0.id == pageID }),
					      ScanRedactionPlan.uniqueItemIDs(page.currentOCRItems.compactMap(\.id)).contains(itemID) else { return }
					excludedAutomatic[pageID, default: []].insert(itemID)
				}
				Button(L10n.t("取消", "Cancel"), role: .cancel) { pendingExclusion = nil }
			} message: { Text(L10n.t("此文字将不再自动遮挡；请确认你已检查该页。", "This text will no longer be masked automatically. Confirm you reviewed the page.")) }
		}
		.task { await authorize() }
		.onChange(of: access.generation) { _ in
			accessNeedsReauthorization = true
			grant = nil
			invalidateReviewState()
			if scenePhase == .active { Task { await authorize() } }
		}
		.onChange(of: scan.locked) { _ in revokeForSourceAccessChange() }
		.onChange(of: scan.deletedAt) { _ in revokeForSourceAccessChange() }
		.onChange(of: scan.scanCategory) { _ in revokeForSourceAccessChange() }
		.onChange(of: scenePhase) { phase in
			if ScanAccessSession.shouldRevokeAccess(phase: phase, ignoringSceneLock: ScanAuth.shouldIgnoreSceneLock) {
				accessNeedsReauthorization = true
				grant = nil
				invalidateReviewState()
			} else if phase == .active, grant == nil { Task { await authorize() } }
		}
		.onReceive(NotificationCenter.default.publisher(for: Notification.Name.NSManagedObjectContextObjectsDidChange, object: context)) { notification in
			handleSourceContextChange(notification)
		}
		.onChange(of: draftKey) { _ in
			reviewState.invalidate()
			resultPresentation = nil
		}
		.sheet(item: $resultPresentation, onDismiss: resultSheetDismissed) { presentation in
			ScanExportSheet(request: presentation.request, onIdentityEdit: { _ in
				resultPresentation = nil
			}).id(presentation.id)
		}
		.sheet(isPresented: $showZoomPreview, onDismiss: clearZoomPreview) {
			if let image = zoomPreview.image, let grant, scenePhase == .active, (try? access.validate(grant, scans: [scan])) != nil {
				ScanIdentityZoomPreview(image: image, rotation: zoomPreview.rotation, masks: zoomPreview.masks, automatic: zoomPreview.automatic, scan: scan, grant: grant)
			}
		}
	}

	private func resultSheetDismissed() {
		reviewState.invalidate()
	}

	private func clearZoomPreview() {
		showZoomPreview = false
		zoomPreview.clear()
	}

	private func invalidateReviewState() {
		reviewState.invalidate()
		pendingExclusion = nil
		showExclusionConfirmation = false
		clearZoomPreview()
		resultPresentation = nil
	}

	private func dropEditsForChangedPages() {
		let revisions = Self.pageRevisions(scan)
		masks = ScanIdentityReviewState.retaining(masks, previous: pageImageRevisions, current: revisions.image)
		turns = ScanIdentityReviewState.retaining(turns, previous: pageImageRevisions, current: revisions.image)
		excludedAutomatic = ScanIdentityReviewState.retaining(excludedAutomatic, previous: pageContentRevisions, current: revisions.content)
		pageImageRevisions = revisions.image
		pageContentRevisions = revisions.content
	}

	private func revokeForSourceAccessChange() {
		accessNeedsReauthorization = true
		grant = nil
		invalidateReviewState()
		guard scenePhase == .active, scan.scanCategory == sourceCategory, scan.deletedAt == nil, !scan.isDeleted else { return }
		Task { await authorize() }
	}

	private func handleSourceContextChange(_ notification: Notification) {
		let changedKeys = [NSInsertedObjectsKey, NSUpdatedObjectsKey, NSDeletedObjectsKey, NSRefreshedObjectsKey, NSInvalidatedObjectsKey]
		let changedObjects = changedKeys.flatMap { notification.userInfo?[$0] as? Set<NSManagedObject> ?? [] }
		guard !changedObjects.isEmpty else { return }
		let touchesScan = changedObjects.contains { $0.objectID == scan.objectID }
		let touchesPage = changedObjects.contains { object in
			if observedSourceObjectIDs.contains(object.objectID) { return object.objectID != scan.objectID }
			if let page = object as? ScanCapture { return page.parent?.objectID == scan.objectID }
			if let row = object as? ScanRecognizedItem { return row.parent?.parent?.objectID == scan.objectID }
			return false
		}
		guard touchesScan || touchesPage else { return }
		if grant != nil, selectedReferences() == nil { return }
		for page in scan.capturesArray {
			observedSourceObjectIDs.insert(page.objectID)
			observedSourceObjectIDs.formUnion(page.recognizedItemsArray.map(\.objectID))
		}
		if touchesScan && !hasCurrentAccess { revokeForSourceAccessChange() }
		if touchesPage {
			dropEditsForChangedPages()
			invalidateReviewState()
		}
	}

	@ViewBuilder
	private func pageEditor(_ page: ScanCapture, id: UUID, grant: ScanAccessGrant) -> some View {
		let fresh = page.ocrRevision == page.imageRevision
		let items = page.currentOCRItems
		let uniqueIDs = ScanRedactionPlan.uniqueItemIDs(items.compactMap(\.id))
		let candidates = items.filter(\.requiresNumberMask)
		let candidateBoxes = candidates.compactMap { item -> (UUID?, CGRect)? in
			let rect = CGRect(x: item.boxX, y: item.boxY, width: item.boxWidth, height: item.boxHeight)
			guard let padded = ScanImageFX.numberMaskRect(for: rect) else { return nil }
			return (item.id, padded)
		}
		let visibleAutomaticBoxes = ScanIdentityMaskGeometry.visibleAutomaticBoxes(candidateBoxes, excluding: uniqueIDs.intersection(excludedAutomatic[id] ?? []))
		let rotation = Int16(((Int(page.rotationQuarterTurns) + Int(turns[id] ?? 0)) % 4 + 4) % 4)
		VStack(alignment: .leading, spacing: 10) {
			HStack {
				Text(L10n.t("第 \(page.pageNumber) 页", "Page \(page.pageNumber)"))
				Spacer()
				if let preview = previewImage(for: page, extraTurns: turns[id] ?? 0) {
					Button(L10n.t("放大核对", "Zoom to review")) { zoomPreview = ScanIdentityZoomState(image: preview, rotation: rotation, masks: masks[id] ?? [], automatic: visibleAutomaticBoxes); showZoomPreview = true }
						.accessibilityIdentifier("identity.zoom.\(Int(page.order) + 1)")
				}
				Button(L10n.t("↻ 旋转", "↻ Rotate")) { turns[id] = Int16(((Int(turns[id] ?? 0) + 1) % 4)) }
					.accessibilityIdentifier("identity.rotate.\(Int(page.order) + 1)")
			}
			if let data = page.imageData, let image = ScanIdentityMaskGeometry.orientedImage(data, quarterTurns: rotation) {
				ScanIdentityMaskCanvas(image: image, rotation: rotation, masks: Binding(get: { masks[id] ?? [] }, set: { masks[id] = $0 }), automatic: visibleAutomaticBoxes)
					.frame(height: 300)
					.accessibilityIdentifier("identity.maskCanvas.\(Int(page.order) + 1)")
			} else { Text(L10n.t("页面图像无法读取。", "Page image is unavailable." )).foregroundColor(ScanTheme.gold) }
			if !fresh { Text(L10n.t("此页 OCR 与当前图像不匹配；需添加手动遮挡并核对。", "OCR is stale. Add a manual mask and review this page." )).font(.system(size: 13)).foregroundColor(ScanTheme.gold) }
			ForEach(candidates, id: \.objectID) { item in
				HStack {
					Text(item.effectiveText ?? L10n.t("已隐藏的号码", "Hidden number")).font(.system(size: 13, design: .monospaced)).lineLimit(1)
					Spacer()
					if let itemID = item.id, uniqueIDs.contains(itemID) {
						Button(excludedAutomatic[id, default: []].contains(itemID) ? L10n.t("已移除", "Excluded") : L10n.t("移除此自动遮挡", "Exclude mask")) {
							pendingExclusion = (id, itemID); showExclusionConfirmation = true
						}.disabled(excludedAutomatic[id, default: []].contains(itemID))
					} else {
						Text(L10n.t("无法单独移除遮挡", "This mask can’t be removed individually."))
							.font(.footnote).foregroundColor(ScanTheme.muted)
					}
				}
			}
			ForEach(Array((masks[id] ?? []).enumerated()), id: \.offset) { index, _ in
				Button(L10n.t("移除手动遮挡 \(index + 1)", "Remove manual mask \(index + 1)")) { masks[id]?.remove(at: index) }
					.accessibilityIdentifier("identity.removeMask.\(Int(page.order) + 1).\(index + 1)")
			}
		}
		.padding(10).background(ScanTheme.well, in: RoundedRectangle(cornerRadius: 12))
	}

	private func previewImage(for page: ScanCapture, extraTurns: Int16) -> UIImage? {
		guard let data = page.imageData else { return nil }
		let rotation = Int16(((Int(page.rotationQuarterTurns) + Int(extraTurns)) % 4 + 4) % 4)
		return ScanIdentityMaskGeometry.orientedImage(data, quarterTurns: rotation)
	}

	private func authorize() async {
		guard scenePhase == .active, !isAuthorizing, scan.scanCategory == sourceCategory, scan.deletedAt == nil, !scan.isDeleted else { return }
		isAuthorizing = true
		defer { isAuthorizing = false }
		do {
			let authorized = try await access.authorize(scans: [scan], reason: L10n.t("制作证件用途副本", "Prepare an identity copy"))
			try access.validate(authorized, scans: [scan])
			guard !ScanAccessSession.shouldRevokeAccess(phase: scenePhase, ignoringSceneLock: ScanAuth.shouldIgnoreSceneLock), scan.scanCategory == sourceCategory, scan.deletedAt == nil, !scan.isDeleted else { return }
			guard selectedReferences() != nil else { return }
			grant = authorized
			accessNeedsReauthorization = false
			status = nil
		}
		catch { status = L10n.t("无法验证访问权限。", "Could not verify scan access.") }
	}

	private func selectedReferences() -> [ScanPageReference]? {
		guard let active = try? ScanExportRequest.validatedReferences(for: scan, selection: seed?.pages),
		      selected.isSubset(of: Set(active.map(\.pageID))) else {
			invalidateReviewState()
			grant = nil
			status = ScanExportError.invalidPageIdentity.localizedDescription
			return nil
		}
		return active.filter { selected.contains($0.pageID) }
	}

	private func confirmAndPrepare() {
		guard readyToConfirm, identityMode.allowsFormatSelection || kind == .pdf else { status = L10n.t("请完成用途确认、逐页核对和页面选择。", "Complete purpose, page review, and selection first."); return }
		guard let references = selectedReferences() else { return }
		let plans = references.map { reference in
			let id = reference.pageID
			return ScanRedactionPlan(pageID: id, manualRects: masks[id] ?? [], excludedAutomaticItemIDs: excludedAutomatic[id] ?? [])
		}
		var options = ScanExportOptions(quality: quality, filter: filter, paper: paper, searchable: searchable, watermark: watermark, redactDigits: true)
		options.watermark = watermark
		let safeTitle = copyTitle.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !safeTitle.isEmpty else { status = L10n.t("请输入副本名称。", "Enter a copy title."); return }
		var request = ScanExportRequest(pages: references, kind: kind, options: options, targetBytes: targetBytes, redactions: plans, displayName: safeTitle)
		request.identityLayout = layout; request.additionalQuarterTurns = turns.filter { selected.contains($0.key) }
		request.manualReviewRevisions = reviewState.manualReviewRevisions
		if let onConfirmedRequest {
			onConfirmedRequest(ScanIdentityConfirmedRequest(request: request, pageRevisions: request.manualReviewRevisions))
			dismiss()
			return
		}
		resultPresentation = ResultPresentation(id: UUID(), request: request)
	}

	private func selectIdentityTarget(_ choice: String) {
		targetChoice = choice
		if choice == "custom" {
			_ = targetWorkflow.editCustomTarget(targetWorkflow.customTargetText)
			targetBytes = nil
			return
		}
		targetWorkflow.restoreCustomTarget("")
		switch choice {
		case "2": targetBytes = 2_000_000
		case "5": targetBytes = 5_000_000
		case "10": targetBytes = 10_000_000
		default: targetBytes = nil
		}
	}

	private func applyIdentityTarget() {
		guard targetChoice == "custom" else { return }
		do {
			targetBytes = try targetWorkflow.applyCustomTarget()
			status = nil
		} catch {
			targetBytes = nil
			status = L10n.t("请输入有限且大于 0 的 MB 数值。", "Enter a finite MB value greater than 0.")
		}
	}

	private func layoutButton(_ value: ScanIdentityLayout, title: String) -> some View {
		Button(title) { layout = value }
			.foregroundColor(layout == value ? ScanTheme.onCta : ScanTheme.ink)
			.padding(.horizontal, 12).frame(minHeight: 40)
			.background(layout == value ? ScanTheme.cta : ScanTheme.well, in: Capsule())
			.accessibilityIdentifier(value == .pages ? "identity.layout.pages" : "identity.layout.frontBack")
	}

	private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
		VStack(alignment: .leading, spacing: 10) { Text(title).font(.system(size: 13, weight: .semibold)).foregroundColor(ScanTheme.muted); content() }
			.padding(16).frame(maxWidth: .infinity, alignment: .leading).background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16)).overlay(RoundedRectangle(cornerRadius: 16).stroke(ScanTheme.line, lineWidth: 1))
	}

	private func picker<Value: Hashable>(title: String, values: [(Value, String)], selection: Binding<Value>) -> some View {
		VStack(alignment: .leading, spacing: 7) {
			Text(title).font(.system(size: 13, weight: .medium)).foregroundColor(ScanTheme.muted)
			ScrollView(.horizontal, showsIndicators: false) { HStack { ForEach(values.indices, id: \.self) { index in
				let item = values[index]
				Button(item.1) { selection.wrappedValue = item.0 }.padding(.horizontal, 12).frame(minHeight: 36).background(selection.wrappedValue == item.0 ? ScanTheme.cta : ScanTheme.well, in: Capsule()).foregroundColor(selection.wrappedValue == item.0 ? ScanTheme.onCta : ScanTheme.ink)
			} } }
		}
	}

	private func close() { onDone?(); dismiss() }
}

private struct ScanIdentityZoomPreview: View {
	@Environment(\.dismiss) private var dismiss
	@Environment(\.scenePhase) private var scenePhase
	@ObservedObject private var access = ScanAccessSession.shared
	let image: UIImage
	let rotation: Int16
	let masks: [CGRect]
	let automatic: [CGRect]
	let scan: Scan
	let grant: ScanAccessGrant
	@State private var magnification: CGFloat = 1

	var body: some View {
		Group {
		if isAuthorized {
		NavigationView {
			GeometryReader { proxy in
				let ratio = image.size.width / image.size.height
				let width = min(proxy.size.width, proxy.size.height * ratio) * magnification
				let height = width / ratio
				ScrollView([.horizontal, .vertical]) {
					ZStack(alignment: .topLeading) {
						Image(uiImage: image).resizable().frame(width: width, height: height)
						ForEach(Array(masks.enumerated()), id: \.offset) { _, rect in previewRect(rect, size: CGSize(width: width, height: height), automatic: false) }
						ForEach(Array(automatic.enumerated()), id: \.offset) { _, rect in previewRect(rect, size: CGSize(width: width, height: height), automatic: true) }
					}
					.frame(width: width, height: height)
				}
				.gesture(MagnificationGesture().onChanged { magnification = min(3, max(1, $0)) })
				.background(Color.white)
			}
			.navigationTitle(L10n.t("放大核对遮挡", "Zoomed mask review"))
			.navigationBarTitleDisplayMode(.inline)
			.toolbar { ToolbarItem(placement: .confirmationAction) { Button(L10n.t("完成", "Done")) { dismiss() } } }
		}
		} else { Color.clear.onAppear { dismiss() } }
		}
		.onChange(of: access.generation) { _ in dismiss() }
		.onChange(of: scenePhase) { phase in if phase != .active { dismiss() } }
	}

	private var isAuthorized: Bool { scenePhase == .active && (try? access.validate(grant, scans: [scan])) != nil }

	private func previewRect(_ source: CGRect, size: CGSize, automatic: Bool) -> some View {
		let rect = ScanPageGeometry.rotated(source, clockwiseQuarterTurns: rotation)
		return Rectangle().fill((automatic ? Color.red : Color.black).opacity(automatic ? 0.18 : 0.72))
			.overlay(Rectangle().stroke(automatic ? .red : .white, style: StrokeStyle(lineWidth: 2, dash: automatic ? [5, 3] : [])))
			.frame(width: rect.width * size.width, height: rect.height * size.height)
			.position(x: rect.midX * size.width, y: (1 - rect.midY) * size.height)
	}
}

struct ScanIdentityReviewState {
	private(set) var watermarkConfirmed = false
	private(set) var manualReviewRevisions: [UUID: Int64] = [:]

	mutating func confirmPurpose() { watermarkConfirmed = true }
	mutating func recordReviewedPages(_ revisions: [(UUID, Int64)]) {
		guard Set(revisions.map { $0.0 }).count == revisions.count else { invalidate(); return }
		manualReviewRevisions = Dictionary(uniqueKeysWithValues: revisions)
	}
	mutating func invalidate() { watermarkConfirmed = false; manualReviewRevisions = [:] }

	static func retaining<Value, Revision: Equatable>(_ edits: [UUID: Value], previous: [UUID: Revision], current: [UUID: Revision]) -> [UUID: Value] {
		edits.filter { entry in
			guard let before = previous[entry.key] else { return false }
			return current[entry.key] == before
		}
	}
}

struct ScanIdentityZoomState {
	var image: UIImage?
	var rotation: Int16 = 0
	var masks: [CGRect] = []
	var automatic: [CGRect] = []

	mutating func clear() { image = nil; rotation = 0; masks = []; automatic = [] }
}

enum ScanIdentityMaskGeometry {
	static func orientedImage(_ data: Data, quarterTurns: Int16) -> UIImage? {
		guard let decoded = UIImage(data: data), let cgImage = decoded.cgImage else { return nil }
		let turns = ((Int(quarterTurns) % 4) + 4) % 4
		let orientation: UIImage.Orientation = [.up, .right, .down, .left][turns]
		return UIImage(cgImage: cgImage, scale: 1, orientation: orientation)
	}

	static func fittedSize(imageSize: CGSize, in bounds: CGSize) -> CGSize {
		guard imageSize.width > 0, imageSize.height > 0 else { return .zero }
		let ratio = imageSize.width / imageSize.height
		let width = min(bounds.width, bounds.height * ratio)
		return CGSize(width: width, height: width / ratio)
	}

	static func visibleAutomaticBoxes(_ candidates: [(UUID?, CGRect)], excluding ids: Set<UUID>) -> [CGRect] {
		guard !ids.isEmpty else { return candidates.map(\.1) }
		let excluded = ids.intersection(ScanRedactionPlan.uniqueItemIDs(candidates.compactMap(\.0)))
		return candidates.compactMap { id, rect in
			if let id, excluded.contains(id) { return nil }
			return rect
		}
	}

	static func resizeBottomRight(sourceRect: CGRect, translation: CGSize, canvasSize: CGSize, quarterTurns: Int16) -> CGRect {
		let turns = ((Int(quarterTurns) % 4) + 4) % 4
		let original = ScanPageGeometry.rotated(sourceRect, clockwiseQuarterTurns: quarterTurns)
		guard canvasSize.width > 0, canvasSize.height > 0 else { return sourceRect }
		let width = min(1 - original.minX, max(0.005, original.width + translation.width / canvasSize.width))
		let height = min(original.maxY, max(0.005, original.height + translation.height / canvasSize.height))
		let resized = CGRect(x: original.minX, y: original.maxY - height, width: width, height: height)
		return ScanPageGeometry.rotated(resized, clockwiseQuarterTurns: Int16((4 - turns) % 4))
	}

	static func move(sourceRect: CGRect, translation: CGSize, canvasSize: CGSize, quarterTurns: Int16) -> CGRect {
		let original = ScanPageGeometry.rotated(sourceRect, clockwiseQuarterTurns: quarterTurns)
		guard canvasSize.width > 0, canvasSize.height > 0 else { return sourceRect }
		let x = min(1 - original.width, max(0, original.minX + translation.width / canvasSize.width))
		let y = min(1 - original.height, max(0, original.minY - translation.height / canvasSize.height))
		let moved = CGRect(x: x, y: y, width: original.width, height: original.height)
		let turns = ((Int(quarterTurns) % 4) + 4) % 4
		return ScanPageGeometry.rotated(moved, clockwiseQuarterTurns: Int16((4 - turns) % 4))
	}
}

private struct ScanIdentityMaskCanvas: View {
	let image: UIImage
	let rotation: Int16
	@Binding var masks: [CGRect]
	let automatic: [CGRect]
	@State private var dragStart: CGPoint?
	@State private var dragCurrent: CGPoint?
	@State private var movementStarts: [Int: CGRect] = [:]
	@State private var resizeStarts: [Int: CGRect] = [:]

	var body: some View {
		GeometryReader { proxy in
			let size = fittedSize(in: proxy.size)
			let origin = CGPoint(x: (proxy.size.width - size.width) / 2, y: (proxy.size.height - size.height) / 2)
			ZStack(alignment: .topLeading) {
				Image(uiImage: image).resizable().frame(width: size.width, height: size.height).position(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
				Rectangle().fill(Color.clear).contentShape(Rectangle()).frame(width: size.width, height: size.height).position(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
					.gesture(DragGesture(minimumDistance: 4, coordinateSpace: .named("identityCanvas")).onChanged { value in
						if dragStart == nil { dragStart = value.startLocation }; dragCurrent = value.location
					}.onEnded { value in
						let start = dragStart ?? value.startLocation
						let rect = sourceRect(unitRect(from: start, to: value.location, origin: origin, size: size))
						if rect.width > 0.015 && rect.height > 0.008 { masks.append(rect) }
						dragStart = nil; dragCurrent = nil
					})
				ForEach(Array(masks.enumerated()), id: \.offset) { index, rect in
					maskShape(rect, origin: origin, size: size, automatic: false)
						.gesture(DragGesture().onChanged { value in
							let start = movementStarts[index] ?? rect
							movementStarts[index] = start
							masks[index] = ScanIdentityMaskGeometry.move(sourceRect: start, translation: value.translation, canvasSize: size, quarterTurns: rotation)
						}.onEnded { _ in movementStarts.removeValue(forKey: index) })
					Circle().fill(.white).frame(width: 14, height: 14).overlay(Circle().stroke(.black, lineWidth: 2))
						.position(x: origin.x + displayRect(rect).maxX * size.width, y: origin.y + (1 - displayRect(rect).minY) * size.height)
						.gesture(DragGesture().onChanged { value in
							let start = resizeStarts[index] ?? rect
							resizeStarts[index] = start
							masks[index] = ScanIdentityMaskGeometry.resizeBottomRight(sourceRect: start, translation: value.translation, canvasSize: size, quarterTurns: rotation)
						}.onEnded { _ in resizeStarts.removeValue(forKey: index) })
				}
				ForEach(Array(automatic.enumerated()), id: \.offset) { _, rect in maskShape(rect, origin: origin, size: size, automatic: true) }
				if let dragStart, let dragCurrent {
					let rect = unitRect(from: dragStart, to: dragCurrent, origin: origin, size: size)
					maskShape(sourceRect(rect), origin: origin, size: size, automatic: false)
				}
			}
			.coordinateSpace(name: "identityCanvas")
			.background(Color.white).clipped()
		}
	}

	private func fittedSize(in bounds: CGSize) -> CGSize {
		ScanIdentityMaskGeometry.fittedSize(imageSize: image.size, in: bounds)
	}

	private func unitRect(from first: CGPoint, to second: CGPoint, origin: CGPoint, size: CGSize) -> CGRect {
		let x1 = min(1, max(0, (first.x - origin.x) / size.width)); let x2 = min(1, max(0, (second.x - origin.x) / size.width))
		let y1 = min(1, max(0, 1 - (first.y - origin.y) / size.height)); let y2 = min(1, max(0, 1 - (second.y - origin.y) / size.height))
		return CGRect(x: min(x1, x2), y: min(y1, y2), width: abs(x2 - x1), height: abs(y2 - y1))
	}

	private func displayRect(_ source: CGRect) -> CGRect { ScanPageGeometry.rotated(source, clockwiseQuarterTurns: rotation) }
	private func sourceRect(_ display: CGRect) -> CGRect { ScanPageGeometry.rotated(display, clockwiseQuarterTurns: Int16((4 - Int(rotation % 4)) % 4)) }

	private func maskShape(_ source: CGRect, origin: CGPoint, size: CGSize, automatic: Bool) -> some View {
		let rect = displayRect(source)
		let color: Color = automatic ? .red : .black
		return Rectangle().fill(color.opacity(automatic ? 0.18 : 0.72)).overlay(Rectangle().stroke(automatic ? .red : .white, style: StrokeStyle(lineWidth: 2, dash: automatic ? [5, 3] : [])))
			.frame(width: rect.width * size.width, height: rect.height * size.height)
			.position(x: origin.x + rect.midX * size.width, y: origin.y + (1 - rect.midY) * size.height)
	}
}
