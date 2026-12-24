//
//  ScanWorkspace.swift
//  云鑫全能扫描
//

import AVFoundation
import CoreData
import SwiftUI
import UniformTypeIdentifiers
import VisionKit

struct ScanTitleDraft {
	private(set) var pendingValue: String?

	func displayedTitle(savedTitle: String?) -> String {
		pendingValue ?? savedTitle ?? ""
	}

	mutating func edit(_ title: String, savedTitle: String?) -> Bool {
		guard title != displayedTitle(savedTitle: savedTitle) else { return false }
		pendingValue = title
		return true
	}

	mutating func didSave() { pendingValue = nil }
}

extension ScanUserError {
	static func actionFailed(_ error: Error) -> ScanUserError {
		.cameraFailed((error as? LocalizedError)?.errorDescription ?? "")
	}
}

struct ScanDetailView: View {
	@Environment(\.managedObjectContext) private var viewContext
	@Environment(\.presentationMode) private var presentationMode
	@ObservedObject var scan: Scan
	let initialMatch: ScanSearchMatch?
	@ObservedObject private var ocr = OcrQueue.shared
	@ObservedObject private var accessSession = ScanAccessSession.shared
	@EnvironmentObject private var editorPresentation: ScanEditorPresentation
	@ObservedObject private var appState = AppState.shared
	
	@State private var titleDraft = ScanTitleDraft()
	@State private var showExport = false
	@State private var showQuickShare = false
	@State private var openingPendingOCRPageTools = false
	@State private var identityExportLayout: ScanIdentityLayout?
	@State private var pendingDelete: ScanTrashRequest?
	@State private var trashAction: ScanTrashRequest?
	@State private var showUnlockProtectionConfirmation = false
	@State private var revealed = false
	@State private var accessGrant: ScanAccessGrant?
	@State private var isAuthorizing = false
	@State private var isVisible = false
	@State private var watermarkDraft = ""

	init(scan: Scan, initialMatch: ScanSearchMatch? = nil) {
		_scan = ObservedObject(wrappedValue: scan)
		self.initialMatch = initialMatch
	}

	private var currentInitialMatch: ScanSearchMatch? {
		initialMatch?.current(in: scan)
	}

	var hasCurrentAccess: Bool {
		guard editorPresentation.isForegroundActive, revealed, let accessGrant else { return false }
		do {
			try accessSession.validate(accessGrant, scans: [scan])
			return true
		} catch {
			return false
		}
	}
	
	var body: some View {
		ZStack {
			if !hasCurrentAccess {
				VStack(spacing: 14) {
					ProgressView()
					Text(L10n.t("正在验证…", "Authenticating…"))
						.font(.system(size: 15))
						.foregroundColor(ScanTheme.muted)
				}
				.frame(maxWidth: .infinity, maxHeight: .infinity)
				.background(ScanTheme.canvas.ignoresSafeArea())
			} else {
				detailScroll
			}
		}
		.background {
			NavigationLink(destination: ScanPageEditorView(
				scan: scan,
				initialMatch: hasCurrentAccess ? currentInitialMatch : nil
			), isActive: $openingPendingOCRPageTools) { EmptyView() }
		}
		.navigationBarTitleDisplayMode(.inline)
		.navigationTitle(L10n.t("扫描件", "Scan"))
		.toolbar {
			ToolbarItem(placement: .navigationBarLeading) {
				if isPresentedAsRoot {
					Button {
						close()
					} label: {
						HStack(spacing: 4) {
							Image(systemName: "chevron.left")
							Text(L10n.t("扫描件", "Scans"))
						}
						.frame(minHeight: 44)
					}
					.accessibilityLabel(L10n.t("返回扫描件列表", "Back to scans"))
				}
			}
			ToolbarItemGroup(placement: .navigationBarTrailing) {
				if hasCurrentAccess {
					detailToolbar
				}
			}
		}
		.sheet(isPresented: $showExport, onDismiss: {
			identityExportLayout = nil
			if pendingExportForScan != nil { appState.pendingExportTask = nil }
		}) {
			if scan.scanCategory == .identity || identityExportLayout != nil {
				ScanIdentityExportView(scan: scan, layout: identityExportLayout ?? .pages) {
					showExport = false
					identityExportLayout = nil
				}
			} else {
				let resumed = pendingExportForScan
				let pages = resumed?.orderedPageReferences ?? scan.capturesArray.compactMap { capture in
					guard let scanID = scan.id, let pageID = capture.id else { return nil }
					return ScanPageReference(scanID: scanID, pageID: pageID)
				}
				let request = resumed?.preset?.makeRequest(pages: pages, displayName: scan.title ?? L10n.t("扫描件", "Scan"))
					?? ScanExportRequest(pages: pages, kind: .pdf, options: ScanExportOptions(), targetBytes: nil, redactions: [], displayName: scan.title ?? L10n.t("扫描件", "Scan"))
				ScanExportSheet(request: request, resumedTask: resumed)
			}
		}
		.sheet(isPresented: $showQuickShare) {
			ScanExportSheet(request: quickShareRequest, quickShare: true)
		}
		.alert(
			L10n.t("移到最近删除？", "Move to Recently Deleted?"),
			isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
			presenting: pendingDelete
		) { request in
			Button(L10n.t("取消", "Cancel"), role: .cancel) {}
			Button(L10n.t("删除", "Delete"), role: .destructive) {
				guard hasCurrentAccess, trashAction == nil else { return }
				trashAction = request
			}
		} message: { _ in
			Text(L10n.t("30 天内可在设置里找回。", "You can restore it from Settings within 30 days."))
		}
		.task(id: trashAction?.id) { [trashAction] in
			guard let trashAction, self.trashAction?.id == trashAction.id else { return }
			defer {
				if self.trashAction?.id == trashAction.id { self.trashAction = nil }
			}
			guard let accessGrant, await accessSession.performTrash(trashAction, using: accessGrant, in: viewContext) else { return }
			close()
		}
		.confirmationDialog(L10n.t("移除这份扫描件的锁定保护？", "Remove persistent protection from this scan?"), isPresented: $showUnlockProtectionConfirmation, titleVisibility: .visible) {
			Button(L10n.t("验证并取消保护", "Authenticate and remove protection"), role: .destructive) { removePersistentProtection() }
			Button(L10n.t("取消", "Cancel"), role: .cancel) {}
		} message: {
			Text(L10n.t("需要再次验证。完成后这份扫描件将不再要求单独解锁。", "Authentication is required. Afterward, this scan will no longer require a separate unlock."))
		}
		.onAppear {
			isVisible = true
			revealIfAllowed()
			resumePendingExportIfNeeded()
			openPendingOCRPageToolsIfNeeded()
		}
		.onDisappear {
			isVisible = false
			saveTitle()
			if !openingPendingOCRPageTools, let intent = appState.pendingOCRRecovery(for: scan) {
				appState.discardOCRRecovery(intent)
			}
		}
		.task(id: editorPresentation.applicationPhase) {
			guard !Task.isCancelled, let phase = editorPresentation.applicationPhase else { return }
			let shouldRelock = Self.shouldRelock(phase: phase, isLocked: scan.locked, ignoringSceneLock: ScanAuth.shouldIgnoreSceneLock)
			if phase == .background || shouldRelock {
				accessGrant = nil
				revealed = false
				showExport = false
				pendingDelete = nil
				if shouldRelock { ScanAuth.markLocked() }
			} else if Self.shouldAuthorizeOnForeground(phase: phase, hasCurrentAccess: hasCurrentAccess) {
				revealIfAllowed()
			}
		}
		.onChange(of: accessSession.generation) { _ in
			guard !hasCurrentAccess else { return }
			accessGrant = nil
			revealed = false
			if editorPresentation.isForegroundActive { revealIfAllowed() }
		}
		.onChange(of: editorPresentation.item?.id) { id in
			if id == nil && editorPresentation.isForegroundActive { revealIfAllowed() }
		}
		.onReceive(NotificationCenter.default.publisher(for: .scanOcrDidFinish)) { note in
			guard let id = note.object as? NSManagedObjectID, id == scan.objectID else { return }
			if let phase = editorPresentation.applicationPhase,
			   Self.shouldPresentReceipt(scan: scan, revealed: revealed, phase: phase) {
				openReceiptEditor()
			}
		}
	}

	private var pendingExportForScan: ScanTaskCheckpoint? {
		guard let scanID = scan.id, let task = appState.pendingExportTask,
			task.kind == .export, task.destinationScanID == scanID else { return nil }
		return task
	}

	private func resumePendingExportIfNeeded() {
		guard hasCurrentAccess, pendingExportForScan != nil else { return }
		guard scan.scanCategory != .identity else {
			appState.pendingExportTask = nil
			return
		}
		showExport = true
	}

	private func openPendingOCRPageToolsIfNeeded() {
		guard hasCurrentAccess, !openingPendingOCRPageTools,
			  appState.pendingOCRRecovery(for: scan) != nil else { return }
		openingPendingOCRPageTools = true
	}

	static func shouldRelock(phase: ScenePhase, isLocked: Bool, ignoringSceneLock: Bool) -> Bool {
		phase != .active && isLocked && !ignoringSceneLock
	}

	static func shouldAuthorizeOnForeground(phase: ScenePhase, hasCurrentAccess: Bool) -> Bool {
		phase == .active && !hasCurrentAccess
	}

	static func shouldPresentReceipt(scan: Scan, revealed: Bool, phase: ScenePhase) -> Bool {
		phase == .active && (!scan.locked || revealed)
			&& scan.scanCategory == .receipt && scan.receiptConfirmedAt == nil
			&& (scan.merchant != nil || scan.amountText != nil)
	}
	
	var detailScroll: some View {
		ScrollViewReader { proxy in
		ScrollView {
			VStack(alignment: .leading, spacing: 18) {
				titleBlock
				if ocr.isRunning(scan) {
					ocrBanner
				}
				categoryRow
				pagesRow
				textBlock
				if scan.scanCategory == .receipt {
					receiptCard
				}
				if scan.scanCategory == .identity {
					identityCard
				}
				hintCard
			}
			.padding(20)
			.padding(.bottom, 40)
		}
		.background(ScanTheme.canvas.ignoresSafeArea())
		.onAppear {
			guard let itemID = currentInitialMatch?.itemID else { return }
			DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { proxy.scrollTo(itemID, anchor: .center) }
		}
		}
	}
	
	@ViewBuilder
	var detailToolbar: some View {
		Button {
			guard hasCurrentAccess else { return }
			scan.fave.toggle()
			ScanSave.context(viewContext)
		} label: {
			Image(systemName: scan.fave ? "star.fill" : "star")
				.frame(minWidth: 44, minHeight: 44)
		}
		.accessibilityLabel(scan.fave ? L10n.t("取消收藏", "Remove from favorites") : L10n.t("收藏", "Add to favorites"))
		
		if scan.locked {
			Menu {
				Button(L10n.t("立即重新锁定", "Relock now"), systemImage: "lock.fill") { relockNow() }
				Button(role: .destructive) { showUnlockProtectionConfirmation = true } label: {
					Label(L10n.t("取消锁定保护…", "Remove persistent protection…"), systemImage: "lock.open")
				}
			} label: { Image(systemName: "lock.fill").frame(minWidth: 44, minHeight: 44) }
			.accessibilityLabel(L10n.t("锁定操作", "Protection actions"))
		} else {
			Button { toggleLock() } label: { Image(systemName: "lock.open").frame(minWidth: 44, minHeight: 44) }
			.accessibilityLabel(L10n.t("锁定这份扫描件", "Protect this scan"))
		}

		Button {
			guard hasCurrentAccess else { return }
			showExport = true
		} label: {
			Image(systemName: "square.and.arrow.up")
				.frame(minWidth: 44, minHeight: 44)
		}
		.accessibilityLabel(L10n.t("导出", "Export"))
		.accessibilityHint(L10n.t("打开导出选项", "Opens export options"))
		.accessibilityIdentifier("library.export.open")

		Button(role: .destructive) {
			guard hasCurrentAccess else { return }
			pendingDelete = ScanTrashRequest(.moveToTrash, scan: scan)
		} label: {
			Image(systemName: "trash")
				.frame(minWidth: 44, minHeight: 44)
		}
		.accessibilityLabel(L10n.t("删除", "Delete"))
		.disabled(trashAction != nil)
	}

	private var quickShareRequest: ScanExportRequest {
		let pages = scan.capturesArray.compactMap { capture -> ScanPageReference? in
			guard let scanID = scan.id, let pageID = capture.id else { return nil }
			return ScanPageReference(scanID: scanID, pageID: pageID)
		}
		return ScanExportRequest(
			pages: pages,
			kind: .pdf,
			options: ScanExportOptions(),
			targetBytes: nil,
			redactions: [],
			displayName: scan.title ?? L10n.t("扫描件", "Scan")
		)
	}
	
	var redactionNotice: String {
		if scan.canRedactSensitiveNumbers {
			return L10n.t("导出时会遮住识别到的证件号。请在导出后自行核对一遍。", "The ID number we detected will be covered on export. Please double-check the result.")
		}
		if ocr.isRunning(scan) {
			return L10n.t("正在识别，识别完才能判断能否遮住号码。", "Still recognizing — we’ll know if the number can be covered once it finishes.")
		}
		return L10n.t("没有识别到成串的证件号，导出时不会自动遮挡。请自行确认是否需要处理。", "No long ID number was detected, so nothing will be covered automatically. Please check before sharing.")
	}
	
	func revealIfAllowed() {
		guard isVisible, editorPresentation.isForegroundActive, !isAuthorizing,
			  !hasCurrentAccess, editorPresentation.item == nil else { return }
		isAuthorizing = true
		let requestGeneration = accessSession.generation
		let recoveryIntent = appState.pendingOCRRecovery(for: scan)
		Task {
			defer {
				isAuthorizing = false
				if requestGeneration != accessSession.generation, editorPresentation.isForegroundActive { revealIfAllowed() }
			}
			do {
				let grant = try await accessSession.authorize(scans: [scan], reason: L10n.t("解锁这份扫描件", "Unlock this scan"))
				guard isVisible else { return }
				try accessSession.validate(grant, scans: [scan])
				accessGrant = grant
				revealed = true
				ensureIdentityWatermark()
				resumePendingExportIfNeeded()
				openPendingOCRPageToolsIfNeeded()
			} catch {
				if let recoveryIntent { appState.discardOCRRecovery(recoveryIntent) }
				accessGrant = nil
				revealed = false
				guard isVisible, requestGeneration == accessSession.generation, editorPresentation.isForegroundActive else { return }
				if scan.locked {
					AppState.shared.presentError(ScanAuth.unlockFailure)
					close()
				}
			}
		}
	}
	
	var titleBlock: some View {
		VStack(alignment: .leading, spacing: 8) {
			TextField(L10n.t("标题", "Title"), text: Binding(
				get: { titleDraft.displayedTitle(savedTitle: scan.title) },
				set: editTitle
			))
				.font(.system(size: 26, weight: .semibold, design: .rounded))
				.foregroundColor(ScanTheme.ink)
				.onSubmit { saveTitle() }
			HStack(spacing: 8) {
				if scan.fave {
					Image(systemName: "star.fill").foregroundColor(ScanTheme.gold)
				}
				Text(L10n.t("\(scan.capturesArray.count) 页", L10n.count(scan.capturesArray.count, "page")))
					.accessibilityIdentifier("scan.pageCount")
				if let timestamp = scan.timestamp {
					Text(ScanDateFormat.label(timestamp))
				}
			}
			.font(.system(size: 14))
			.foregroundColor(ScanTheme.muted)
			if scan.scanCategory != .identity && !scan.locked {
				Button {
					guard hasCurrentAccess else { return }
					showQuickShare = true
				} label: {
					Label(L10n.t("快速分享 PDF", "Quick share PDF"), systemImage: "paperplane")
						.frame(maxWidth: .infinity, minHeight: 44)
				}
				.buttonStyle(SettingsPressStyle())
				.accessibilityHint(L10n.t("按标准设置生成 PDF 并打开系统分享", "Prepares a standard PDF and opens the system share sheet"))
				.accessibilityIdentifier("library.export.quickShare")
			}
		}
	}
	
	var ocrBanner: some View {
		VStack(alignment: .leading, spacing: 8) {
			Text(L10n.t("正在识别文字…", "Recognizing text…"))
				.font(.system(size: 15, weight: .semibold))
				.foregroundColor(ScanTheme.ink)
			ProgressView(value: ocr.fraction(for: scan))
				.tint(ScanTheme.gold)
			if let progress = ocr.pageProgress[scan.objectID] {
				Text(L10n.t("已处理 \(progress.processed)/\(progress.total) 页，成功保存 \(progress.committed) 页", "Processed \(progress.processed)/\(progress.total) pages; \(progress.committed) saved"))
					.font(.system(size: 13)).foregroundColor(ScanTheme.muted).accessibilityIdentifier("ocr.progress.count")
				Button(L10n.t("暂停识别", "Pause recognition"), role: .cancel) { ocr.cancel(scanID: scan.objectID) }
					.font(.system(size: 14, weight: .semibold)).accessibilityIdentifier("ocr.progress.cancel")
			}
		}
		.padding(14)
		.frame(maxWidth: .infinity, alignment: .leading)
		.background(ScanTheme.well, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
	}
	
	var categoryRow: some View {
		ScrollView(.horizontal, showsIndicators: false) {
			HStack(spacing: 8) {
				ForEach(ScanCategory.allCases) { category in
					Button {
						guard hasCurrentAccess else { return }
						scan.scanCategory = category
						if category == .identity {
							ensureIdentityWatermark()
						}
						ScanSave.context(viewContext)
					} label: {
						Text(category.title)
							.font(.system(size: 14, weight: .semibold))
							.foregroundColor(scan.scanCategory == category ? ScanTheme.onCta : ScanTheme.ink)
							.padding(.horizontal, 12)
							.frame(minHeight: 36)
							.background(scan.scanCategory == category ? ScanTheme.cta : ScanTheme.well, in: Capsule())
							.contentShape(Capsule())
							.frame(minHeight: 44)
					}
					.buttonStyle(SettingsPressStyle())
					.accessibilityAddTraits(scan.scanCategory == category ? [.isSelected] : [])
				}
			}
		}
	}
	
	var pagesRow: some View {
		VStack(alignment: .leading, spacing: 10) {
			HStack {
				Text(L10n.t("页面", "Pages"))
					.font(.system(size: 13, weight: .semibold))
					.foregroundColor(ScanTheme.muted)
				Spacer(minLength: 8)
				Button { openingPendingOCRPageTools = true } label: {
					Label(L10n.t("整理页面与 OCR", "Organize pages and OCR"), systemImage: "rectangle.split.2x1")
						.font(.system(size: 12, weight: .semibold))
						.foregroundColor(ScanTheme.ink)
						.padding(.horizontal, 10)
						.frame(minHeight: 44)
						.background(ScanTheme.card, in: Capsule())
						.overlay(Capsule().stroke(ScanTheme.line, lineWidth: 1))
				}
				.disabled(!hasCurrentAccess)
				.accessibilityLabel(L10n.t("整理页面与 OCR", "Organize pages and OCR"))
				.accessibilityIdentifier("pages.edit")
			}
			ScrollView(.horizontal, showsIndicators: false) {
				HStack(spacing: 12) {
					ForEach(Array(scan.capturesArray.enumerated()), id: \.element.objectID) { index, capture in
						pageCard(capture, number: index + 1)
					}
					Button {
						guard hasCurrentAccess else { return }
						if let accessGrant { CameraScanViewModel.shared.present(.append(scan, accessGrant)) }
					} label: {
						VStack(spacing: 8) {
							Image(systemName: "plus")
								.font(.system(size: 20, weight: .semibold))
							Text(L10n.t("加页", "Add page"))
								.font(.system(size: 13, weight: .semibold))
						}
						.foregroundColor(ScanTheme.ink)
						.frame(width: 108, height: 148)
						.background(ScanTheme.well, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
					}
					.buttonStyle(SettingsPressStyle())
					.accessibilityLabel(L10n.t("给这份扫描件加页", "Add a page to this scan"))
				}
			}
		}
	}
	
	func pageCard(_ capture: ScanCapture, number: Int) -> some View {
		VStack(spacing: 8) {
			if let accessGrant, hasCurrentAccess {
				NavigationLink(destination: QuickLookView(scanCapture: capture, grant: accessGrant)) {
					ScanCardThumb(
						image: capture.thumbnail,
						highlightRect: currentInitialMatch?.page.pageID == capture.id ? currentInitialMatch?.rect : nil,
						highlightTurns: capture.rotationQuarterTurns
					)
						.frame(width: 108, height: 140)
				}
					.accessibilityLabel(L10n.t("打开第 \(number) 页，可签名和涂改", "Open page \(number) to sign or mark up"))
					.accessibilityIdentifier(currentInitialMatch?.page.pageID == capture.id ? "library.match.page.\(Int(capture.order) + 1)" : "library.page.\(Int(capture.order) + 1)")
					.accessibilityValue(currentInitialMatch?.page.pageID == capture.id ? currentInitialMatch?.snippet ?? "" : "")
			} else {
				ScanCardThumb(image: nil)
					.frame(width: 108, height: 140)
			}
			
			Menu {
			Button {
					guard hasCurrentAccess else { return }
					if let accessGrant { CameraScanViewModel.shared.present(.replace(capture, accessGrant)) }
				} label: {
					Label(L10n.t("重扫这一页", "Rescan page"), systemImage: "camera.rotate")
				}
				Button {
					guard hasCurrentAccess else { return }
					move(capture, by: -1)
				} label: {
					Label(L10n.t("前移", "Move earlier"), systemImage: "arrow.left")
				}
				Button {
					guard hasCurrentAccess else { return }
					move(capture, by: 1)
				} label: {
					Label(L10n.t("后移", "Move later"), systemImage: "arrow.right")
				}
				Button(role: .destructive) {
					guard hasCurrentAccess, let accessGrant else { return }
					do { try ScanPageEdits(access: accessSession).trash(capture, grant: accessGrant) }
					catch { AppState.shared.presentError(.actionFailed(error)) }
				} label: {
					Label(L10n.t("删除此页", "Delete page"), systemImage: "trash")
				}
				.disabled(scan.capturesArray.count <= 1)
			} label: {
				HStack(spacing: 4) {
					Text(L10n.t("第 \(number) 页", "Page \(number)"))
					Image(systemName: "ellipsis")
				}
				.font(.system(size: 13, weight: .medium))
				.foregroundColor(ScanTheme.muted)
				.frame(minHeight: 44)
			}
			.accessibilityLabel(L10n.t("第 \(number) 页的更多操作", "More actions for page \(number)"))
		}
	}
	
	var textBlock: some View {
		VStack(alignment: .leading, spacing: 10) {
			HStack {
				Text(L10n.t("识别文字", "Recognized text"))
					.font(.system(size: 13, weight: .semibold))
					.foregroundColor(ScanTheme.muted)
				Spacer()
				if scan.totalRecognizedItems == 0 || scan.capturesArray.contains(where: { $0.ocrRevision != $0.imageRevision }), !ocr.isRunning(scan) {
					Button(L10n.t("开始识别", "Recognize")) {
						guard hasCurrentAccess else { return }
						OcrQueue.shared.enqueue(scan, access: accessSession, grant: accessGrant)
					}
					.font(.system(size: 14, weight: .semibold))
					.foregroundColor(ScanTheme.ink)
					.padding(.horizontal, 12)
					.frame(minHeight: 36)
					.background(ScanTheme.well, in: Capsule())
					.accessibilityIdentifier("ocr.start")
				}
			}
			if !ocr.isRunning(scan), let progress = ocr.pageProgress[scan.objectID], progress.total > 0 {
				Text(L10n.t("最近处理 \(progress.processed)/\(progress.total) 页；成功保存 \(progress.committed)/\(progress.total) 页", "Last run processed \(progress.processed)/\(progress.total) pages; saved \(progress.committed)/\(progress.total) pages"))
					.font(.system(size: 13)).foregroundColor(ScanTheme.muted).accessibilityIdentifier("ocr.progress.completed")
			}
			if scan.totalRecognizedItems == 0 {
				Text(L10n.t("还没有文字。识别完成后可以搜索和复制。", "No text yet. After recognition you can search and copy."))
					.font(.system(size: 15))
					.foregroundColor(ScanTheme.muted)
			} else {
				ForEach(Array(scan.capturesArray.enumerated()), id: \.element.objectID) { index, capture in
					if !capture.currentOCRItems.isEmpty {
						Text(L10n.t("第 \(index + 1) 页", "Page \(index + 1)"))
							.font(.system(size: 13, weight: .semibold))
							.foregroundColor(ScanTheme.gold)
						ForEach(capture.currentOCRItems, id: \.objectID) { item in
							if let itemID = item.id, let text = item.effectiveText {
								Text(text)
									.font(.system(size: 16))
									.foregroundColor(ScanTheme.ink)
									.lineSpacing(4)
									.padding(.vertical, 2)
									.background(itemID == currentInitialMatch?.itemID ? ScanTheme.gold.opacity(0.28) : .clear, in: RoundedRectangle(cornerRadius: 4))
									.id(itemID)
									.textSelection(.enabled)
							}
						}
					}
				}
			}
		}
		.padding(16)
		.frame(maxWidth: .infinity, alignment: .leading)
		.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
	}
	
	var receiptCard: some View {
		VStack(alignment: .leading, spacing: 10) {
			Text(L10n.t("收据信息", "Receipt"))
				.font(.system(size: 13, weight: .semibold))
				.foregroundColor(ScanTheme.muted)
			if let merchant = scan.merchant, !merchant.isEmpty {
				Text(merchant).font(.system(size: 17, weight: .semibold)).foregroundColor(ScanTheme.ink)
			}
			HStack {
				if let amount = scan.amountText { Text(amount) }
				if let date = scan.receiptDate { Text(date, style: .date) }
			}
			.foregroundColor(ScanTheme.muted)
			Button(L10n.t("用这些信息命名", "Use this as the title")) {
				guard hasCurrentAccess else { return }
				editTitle(ReceiptParser.suggestedTitle(for: scan))
			}
			.font(.system(size: 15, weight: .semibold))
			.foregroundColor(ScanTheme.ink)
			Button(L10n.t("编辑收据信息", "Edit receipt details"), action: openReceiptEditor)
			.font(.system(size: 15, weight: .semibold))
			.foregroundColor(ScanTheme.ink)
		}
		.padding(16)
		.frame(maxWidth: .infinity, alignment: .leading)
		.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
	}

	private func openReceiptEditor() {
		guard hasCurrentAccess, let accessGrant else { return }
		editorPresentation.openReceipt(scan, grant: accessGrant)
	}
	
	var identityCard: some View {
		VStack(alignment: .leading, spacing: 12) {
			Text(L10n.t("证件", "ID document"))
				.font(.system(size: 13, weight: .semibold))
				.foregroundColor(ScanTheme.muted)
			TextField(L10n.t("水印，例如：仅用于办理××", "Watermark, e.g. For visa only"), text: $watermarkDraft)
				.padding(12)
				.background(ScanTheme.well, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
				.onChange(of: watermarkDraft) { value in
					guard hasCurrentAccess else { return }
					scan.watermarkText = value
					ScanSave.context(viewContext)
				}
			if scan.capturesArray.count >= 2 {
				Button {
					composeIdentity()
				} label: {
					Text(L10n.t("正反面合成一页", "Combine front and back"))
						.font(.system(size: 16, weight: .semibold))
						.foregroundColor(ScanTheme.onCta)
						.frame(maxWidth: .infinity)
						.frame(minHeight: 48)
						.background(ScanTheme.cta, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
				}
				.buttonStyle(SettingsPressStyle())
			} else {
				Text(L10n.t("先加第二页（反面），再合成。", "Add the back page first, then combine."))
					.font(.system(size: 15))
					.foregroundColor(ScanTheme.muted)
			}
			
			Label {
				Text(redactionNotice)
			} icon: {
				Image(systemName: scan.canRedactSensitiveNumbers ? "checkmark.shield" : "exclamationmark.triangle")
			}
			.font(.system(size: 14))
			.foregroundColor(scan.canRedactSensitiveNumbers ? ScanTheme.muted : ScanTheme.gold)
			.fixedSize(horizontal: false, vertical: true)
		}
		.padding(16)
		.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
	}
	
	var hintCard: some View {
		VStack(alignment: .leading, spacing: 6) {
			Text(L10n.t("点开某一页，就能用系统标注签名、划线和涂黑。", "Open a page to sign, underline, or redact with system Markup."))
			Text(L10n.t(
				"分类只用来整理和筛选。其中「收据」会尝试自动命名，「证件」可以合成正反面并遮挡号码。",
				"Categories are for filing and filtering. Receipts get an auto-suggested name, and IDs can be combined front-and-back with the number covered."
			))
		}
		.font(.system(size: 14))
		.foregroundColor(ScanTheme.muted)
		.fixedSize(horizontal: false, vertical: true)
	}
	
	private func editTitle(_ title: String) {
		guard hasCurrentAccess, titleDraft.edit(title, savedTitle: scan.title) else { return }
		saveTitle()
	}

	func saveTitle() {
		guard hasCurrentAccess, let title = titleDraft.pendingValue else { return }
		if scan.title != title {
			scan.title = title
			scan.lastUpdate = Date()
		}
		if ScanSave.context(viewContext) { titleDraft.didSave() }
	}
	
	func toggleLock() {
		guard hasCurrentAccess else { return }
		guard ScanAuth.isAvailable else { AppState.shared.presentError(.biometryUnavailable); return }
		guard let grant = accessGrant else { return }
		do {
			try ScanPersistentProtection.enable(from: scan, grant: grant, access: accessSession, context: viewContext) {
				finishRelockAfterSuccess()
			}
		} catch ScanAccessError.denied {
			accessGrant = nil
			revealed = false
			close()
		} catch {
			AppState.shared.presentError(.saveFailed)
		}
	}

	func relockNow() {
		guard hasCurrentAccess else { return }
		finishRelockAfterSuccess()
	}

	private func finishRelockAfterSuccess() {
		accessSession.invalidate()
		accessGrant = nil
		revealed = false
		watermarkDraft = ""
		showExport = false
		pendingDelete = nil
		showUnlockProtectionConfirmation = false
		identityExportLayout = nil
		openingPendingOCRPageTools = false
		close()
	}

	func removePersistentProtection() {
		guard hasCurrentAccess else { return }
		Task {
			do {
				let grant = try await accessSession.authorize(scans: [scan], reason: L10n.t("取消这份扫描件的锁定保护", "Remove protection from this scan"))
				try ScanPersistentProtection.remove(from: scan, grant: grant, access: accessSession, context: viewContext)
				accessSession.invalidate()
				accessGrant = nil
				revealed = false
				close()
			} catch {
				appState.presentError(.actionFailed(error))
			}
		}
	}
	
	func move(_ capture: ScanCapture, by delta: Int) {
		guard hasCurrentAccess, let accessGrant else { return }
		guard let pages = ScanDetailPageOrdering.moved(scan.capturesArray, page: capture, by: delta) else { return }
		do { try ScanPageEdits(access: accessSession).reorder(pages, in: scan, grant: accessGrant) }
		catch { appState.presentError(.actionFailed(error)) }
	}
	
	func reindex() {
		guard hasCurrentAccess else { return }
		for (order, page) in scan.capturesArray.enumerated() {
			page.order = Int32(order)
		}
		scan.lastUpdate = Date()
	}
	
	func ensureIdentityWatermark() {
		guard hasCurrentAccess else { return }
		let fallback = L10n.t("仅用于办理业务", "For this application only")
		if scan.scanCategory == .identity, (scan.watermarkText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
			scan.watermarkText = fallback
			ScanSave.context(viewContext)
		}
		watermarkDraft = scan.watermarkText ?? fallback
	}
	
		func composeIdentity() {
		guard hasCurrentAccess else { return }
		identityExportLayout = .frontBack
		showExport = true
	}
	
	var isPresentedAsRoot: Bool {
		AppState.shared.openScan?.objectID == scan.objectID
	}
	
	func close() {
		isVisible = false
		if pendingExportForScan != nil { appState.pendingExportTask = nil }
		if AppState.shared.openScan?.objectID == scan.objectID {
			AppState.shared.openScan = nil
		}
		presentationMode.wrappedValue.dismiss()
	}
}

struct LiveTextScanView: View {
	@Environment(\.dismiss) private var dismiss
	@State private var copied = false
	@State private var cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
	
	var body: some View {
		NavigationView {
			ZStack {
				if !DataScannerViewController.isSupported {
					Text(L10n.t("这台设备不能实时识字。", "Live text isn’t available on this device."))
						.foregroundColor(ScanTheme.muted)
						.padding()
				} else if cameraStatus == .denied || cameraStatus == .restricted {
					VStack(spacing: 14) {
						Text(L10n.t("需要相机权限才能识字扫码。", "Camera access is needed for live text."))
							.foregroundColor(ScanTheme.muted)
							.multilineTextAlignment(.center)
						Button(L10n.t("去设置", "Settings")) { ScanAuth.openSettings() }
							.font(.system(size: 16, weight: .semibold))
							.foregroundColor(ScanTheme.onCta)
							.frame(minHeight: 48)
							.padding(.horizontal, 24)
							.background(ScanTheme.cta, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
					}
					.padding()
				} else if DataScannerViewController.isAvailable {
					LiveTextScannerRepresentable { text in
						UIPasteboard.general.string = text
						copied = true
					}
					.ignoresSafeArea()
				} else {
					Text(L10n.t("相机正被占用，请稍后再试。", "The camera is busy. Try again in a moment."))
						.foregroundColor(ScanTheme.muted)
						.padding()
				}
				if DataScannerViewController.isSupported, cameraStatus != .denied, cameraStatus != .restricted {
					VStack {
						Spacer()
						Text(copied ? L10n.t("已复制", "Copied") : L10n.t("对准文字或二维码，点一下即可复制。", "Point at text or a QR code, then tap to copy."))
							.font(.system(size: 15, weight: .medium))
							.foregroundColor(ScanTheme.ink)
							.padding(14)
							.background(ScanTheme.card, in: Capsule())
							.padding(.bottom, 24)
					}
				}
			}
			.navigationTitle(L10n.t("识字 / 扫码", "Live text"))
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .cancellationAction) {
					Button(L10n.t("完成", "Done")) { dismiss() }
				}
			}
			.onAppear {
				if cameraStatus == .notDetermined {
					AVCaptureDevice.requestAccess(for: .video) { _ in
						DispatchQueue.main.async {
							cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
						}
					}
				}
			}
		}
	}
}

struct LiveTextScannerRepresentable: UIViewControllerRepresentable {
	var onText: (String) -> Void
	
	func makeCoordinator() -> Coordinator { Coordinator(onText: onText) }
	
	func makeUIViewController(context: Context) -> DataScannerViewController {
		let controller = DataScannerViewController(
			recognizedDataTypes: [.text(), .barcode()],
			qualityLevel: .accurate,
			recognizesMultipleItems: true,
			isHighFrameRateTrackingEnabled: false,
			isHighlightingEnabled: true
		)
		controller.delegate = context.coordinator
		try? controller.startScanning()
		return controller
	}
	
	func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {}
	
	final class Coordinator: NSObject, DataScannerViewControllerDelegate {
		let onText: (String) -> Void
		init(onText: @escaping (String) -> Void) { self.onText = onText }
		
		func dataScanner(_ dataScanner: DataScannerViewController, didTapOn item: RecognizedItem) {
			switch item {
			case .text(let text):
				onText(text.transcript)
			case .barcode(let code):
				if let value = code.payloadStringValue {
					onText(value)
				}
			default:
				break
			}
		}
	}
}

struct RecentlyDeletedView: View {
	@Environment(\.managedObjectContext) private var viewContext
	@ObservedObject private var accessSession = ScanAccessSession.shared
	@FetchRequest(
		sortDescriptors: [NSSortDescriptor(keyPath: \Scan.deletedAt, ascending: false)],
		predicate: NSPredicate(format: "deletedAt != nil"),
		animation: .default
	) private var scans: FetchedResults<Scan>
	@State private var pendingPermanentDelete: ScanTrashRequest?
	@State private var trashAction: ScanTrashRequest?
	
	var body: some View {
		List {
			if scans.isEmpty {
				Text(L10n.t("回收站是空的。", "Nothing in Recently Deleted."))
					.foregroundColor(ScanTheme.muted)
			}
			ForEach(scans, id: \.objectID) { scan in
				VStack(alignment: .leading, spacing: 4) {
					Text(scan.title ?? L10n.t("未命名", "Untitled"))
						.font(.system(size: 17, weight: .semibold))
					if let deletedAt = scan.deletedAt {
						Text(L10n.t("删除于 ", "Deleted ") + ScanDateFormat.label(deletedAt))
							.font(.system(size: 13))
							.foregroundColor(ScanTheme.muted)
					}
				}
				.swipeActions(allowsFullSwipe: false) {
					Button(L10n.t("恢复", "Restore")) {
						trashAction = ScanTrashRequest(.restore, scan: scan)
					}
					.tint(.green)
					.disabled(trashAction != nil)
					Button {
						pendingPermanentDelete = ScanTrashRequest(.permanentlyDelete, scan: scan)
					} label: {
						Text(L10n.t("彻底删除", "Delete Now"))
					}
					.tint(.red)
					.disabled(trashAction != nil)
				}
			}
		}
		.navigationTitle(L10n.t("最近删除", "Recently Deleted"))
		.alert(
			L10n.t("彻底删除扫描件？", "Permanently delete this scan?"),
			isPresented: Binding(get: { pendingPermanentDelete != nil }, set: { if !$0 { pendingPermanentDelete = nil } }),
			presenting: pendingPermanentDelete
		) { request in
			Button(L10n.t("取消", "Cancel"), role: .cancel) {}
			Button(L10n.t("彻底删除", "Delete Now"), role: .destructive) {
				trashAction = request
			}
		} message: { _ in
			Text(L10n.t("这份扫描件及其页面将被删除，无法恢复。", "This scan and its pages will be deleted. This cannot be undone."))
		}
		.task(id: trashAction?.id) { [trashAction] in
			guard let trashAction, self.trashAction?.id == trashAction.id else { return }
			defer {
				if self.trashAction?.id == trashAction.id { self.trashAction = nil }
			}
			_ = await accessSession.performTrash(trashAction, in: viewContext)
		}
	}
}

struct ScanErrorAlert: ViewModifier {
	@ObservedObject var appState = AppState.shared
	
	func body(content: Content) -> some View {
		content.alert(item: $appState.userError) { error in
			if case .saveFailed = error {
				return Alert(
					title: Text(error.title),
					message: Text(error.message),
					primaryButton: .default(Text(L10n.t("重试", "Retry"))) {
						_ = ScanSave.context(PersistenceController.shared.container.viewContext)
					},
					secondaryButton: .cancel(Text(L10n.t("稍后", "Later")))
				)
			}
			if error.showsSettings {
				return Alert(
					title: Text(error.title),
					message: Text(error.message),
					primaryButton: .default(Text(L10n.t("去设置", "Settings"))) { ScanAuth.openSettings() },
					secondaryButton: .cancel(Text(L10n.t("取消", "Cancel")))
				)
			}
			return Alert(
				title: Text(error.title),
				message: Text(error.message),
				dismissButton: .default(Text(L10n.t("好的", "OK")))
			)
		}
	}
}
