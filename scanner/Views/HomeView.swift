//
//  HomeView.swift
//  云鑫全能扫描
//

import CoreData
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

private struct ScanBulkArchiveRequest: Identifiable {
	let id = UUID()
	let scans: [Scan]
	let grant: ScanAccessGrant
}

extension ScanBulkFolderChange {
	static func resolve(selectedFolderID: NSManagedObjectID?, removesFolder: Bool, folders: some Sequence<ScanFolder>) throws -> Self {
		if removesFolder { return .assign(nil) }
		guard let selectedFolderID else { return .unchanged }
		guard let folder = folders.first(where: { $0.objectID == selectedFolderID && !$0.isDeleted }) else {
			throw ScanFolderDeletionError.invalidFolder
		}
		return .assign(folder)
	}
}

extension ScanTaskCheckpoint {
	func ocrRecoveryScan(in scans: some Collection<Scan>) -> Scan? {
		guard OcrQueue.hasValidReferences(self), let destinationScanID else { return nil }
		let matches = scans.lazy.filter { $0.id == destinationScanID && !$0.isDeleted && $0.deletedAt == nil }.prefix(2)
		guard matches.count == 1, let scan = matches.first, !scan.capturesArray.isEmpty else { return nil }
		if requiresFreshOCRConfirmation == true, ScanOCRRecoveryIntent(scan: scan, checkpoint: self) == nil { return nil }
		return scan
	}
}

struct ScanOCRDiscardRequest {
	let task: ScanTaskCheckpoint
	let scanObjectID: NSManagedObjectID?

	@MainActor
	func discard(in scans: some Collection<Scan>, store: ScanTaskStore, queue: OcrQueue) throws {
		let scan = task.ocrRecoveryScan(in: scans)
		guard scan?.objectID == scanObjectID, scan.map({ !queue.isRunning($0) }) ?? true else { throw ScanTaskError.invalidCheckpoint }
		try store.discardPendingOCR(task)
	}
}

extension ScanRecoverySelectionState {
	func recoverFile(_ url: URL, for selection: ScanRecoverySelection, store: ScanTaskStore) throws -> Bool {
		guard !Task.isCancelled, active == selection, !ScanTaskStore.isLive(selection.taskID) else { return false }
		switch selection.target {
		case .source(let sourceID): try store.replaceMissingSource(sourceID, in: selection.taskID, withFile: url)
		case .selection(let index): try store.stageRecoveredFile(url, for: selection.taskID, selectionIndex: index)
		}
		return true
	}
}

struct HomeView: View {
	@Environment(\.managedObjectContext) private var viewContext
	@Environment(\.scenePhase) private var scenePhase
	@ObservedObject private var appState = AppState.shared
	@ObservedObject private var accessSession = ScanAccessSession.shared
	
	@FetchRequest(
		librarySort: [NSSortDescriptor(keyPath: \Scan.timestamp, ascending: false)],
		predicate: NSPredicate(format: "deletedAt == nil"),
		animation: .default)
	private var scans: FetchedResults<Scan>
	
	@State private var searchText = ""
	@State private var searchMatches: (query: String, ids: Set<NSManagedObjectID>)?
	@State private var searchRevision = 0
	@State private var openedScan: (id: UUID, scan: Scan, match: ScanSearchMatch?)?
	@State private var isScanOpen = false
	@State private var showingSettings = false
	@State private var filter: LibraryFilter = .all
	@State private var showLiveText = false
	@State private var photoItems: [PhotosPickerItem] = []
	@State private var showPhotoPicker = false
	@State private var showFileImporter = false
	@State private var pendingDelete: ScanTrashRequest?
	@State private var trashAction: ScanTrashRequest?
	@State private var undoRequest: ScanTrashRequest?
	@State private var isImporting = false
	@State private var showingLibraryTools = false
	@State private var selectedFolderID: UUID?
	@State private var selectedTags: [String] = []
	@State private var startDate: Date?
	@State private var endDate: Date?
	@State private var accessGrants: [UUID: ScanAccessGrant] = [:]
	@State private var isBulkSelecting = false
	@State private var bulkSelectedIDs = Set<UUID>()
	@State private var bulkArchiveRequest: ScanBulkArchiveRequest?
	@State private var bulkArchiveMessage: String?
	@State private var packageImportState = ScanPackageImportState()
	@State private var photoPickerOperation: ScanPackageImportOperation?
	@State private var packagePhotoPickerPresented = false
	@State private var filePickerOperation: ScanPackageImportOperation?
	@State private var packageImportMessage: String?
	@State private var taskStore = ScanTaskStore()
	@State private var importTaskHandle: Task<Void, Never>?
	@State private var pendingImportTasks: [ScanTaskCheckpoint] = []
	@State private var pendingRefreshID = UUID()
	@State private var sourceCheckRevision = UUID()
	@State private var checkedSources: (key: [UUID], missing: [ScanImportSource])?
	@State private var quarantinedTaskIDs: Set<UUID> = []
	@State private var quarantineToDiscard: Set<UUID>?
	@State private var selectedPendingImportTaskID: UUID?
	@State private var ocrTaskToDiscard: ScanOCRDiscardRequest?
	@State private var exportTaskToDiscard: ScanTaskCheckpoint?
	@State private var importTaskToDiscard: ScanTaskCheckpoint?
	@State private var importProgressHandled = 0
	@State private var importProgressTotal: Int?
	@State private var importProgressLabel = ""
	@State private var recoverySelection = ScanRecoverySelectionState()
	@State private var partialImportTask: ScanTaskCheckpoint?
	private var isPackageImportBusy: Bool { isImporting || packageImportState.active != nil }
	private var pendingImportChoices: [ScanTaskCheckpoint] { pendingImportTasks.filter { $0.kind == .importFiles && !ScanTaskStore.isLive($0.id) } }
	
	enum LibraryFilter: String, CaseIterable, Identifiable {
		case all, fave, receipt, note, textbook, office, identity
		var id: String { rawValue }
		var title: String {
			switch self {
			case .all: return L10n.t("全部", "All")
			case .fave: return L10n.t("收藏", "Favorites")
			case .receipt: return ScanCategory.receipt.title
			case .note: return ScanCategory.note.title
			case .textbook: return ScanCategory.textbook.title
			case .office: return ScanCategory.office.title
			case .identity: return ScanCategory.identity.title
			}
		}
	}
	
	private var visibleScans: [Scan] {
		let category: ScanCategory? = {
			switch filter {
			case .all, .fave: return nil
			case .receipt: return .receipt
			case .note: return .note
			case .textbook: return .textbook
			case .office: return .office
			case .identity: return .identity
			}
		}()
		let libraryFilter = ScanLibraryFilter(query: searchText, category: category, startDate: startDate, endDate: endDate, folderID: selectedFolderID, tags: selectedTags, textMatches: currentSearchMatches)
		return ScanLibraryTools.sorted(scans.filter {
			(filter != .fave || $0.fave)
				&& libraryFilter.matches($0, canReadProtectedMetadata: ScanLibraryTools.canReadProtectedMetadata($0, access: accessSession, grant: $0.id.flatMap { accessGrants[$0] }))
		})
	}

	private var currentSearchMatches: Set<NSManagedObjectID> {
		guard let searchMatches, searchText.contains(searchMatches.query) || searchMatches.query.contains(searchText) else { return [] }
		return searchMatches.ids
	}

	private var isSearchPending: Bool {
		!searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && searchMatches?.query != searchText
	}

	private var emptyResultText: String {
		if searchText.isEmpty { return L10n.t("这一类还没有扫描件", "Nothing in this filter yet") }
		if isSearchPending { return L10n.t("正在搜索「\(searchText)」…", "Searching for “\(searchText)”…") }
		return L10n.t("没有找到「\(searchText)」", "No results for “\(searchText)”")
	}

	private var hasLibraryFilter: Bool {
		filter != .all || !searchText.isEmpty || selectedFolderID != nil || !selectedTags.isEmpty || startDate != nil || endDate != nil
	}

	private var selectedVisibleScans: [Scan] {
		visibleScans.filter { scan in
			guard let id = scan.id else { return false }
			return bulkSelectedIDs.contains(id)
		}
	}
	
	var body: some View {
		let presentedPhotoOperation = photoPickerOperation
		let presentedFileOperation = filePickerOperation
		let presentedRecoverySelection = recoverySelection.active
		ZStack {
			ScanTheme.canvas.ignoresSafeArea()
			
			if scans.isEmpty {
				emptyLibrary
			} else {
				scanLibrary
			}
			
			VStack {
				Spacer()
				if let undoRequest {
					HStack {
						Text(L10n.t("已移到最近删除", "Moved to Recently Deleted"))
							.font(.system(size: 14, weight: .medium))
							.foregroundColor(ScanTheme.ink)
						Spacer()
						Button(L10n.t("撤销", "Undo")) {
							trashAction = undoRequest
						}
						.disabled(trashAction != nil)
						.font(.system(size: 14, weight: .semibold))
						.foregroundColor(ScanTheme.ink)
					}
					.padding(.horizontal, 16)
					.frame(minHeight: 48)
					.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
					.overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
					.padding(.horizontal, 20)
					.padding(.bottom, 8)
				}
				bottomBar
					.padding(.horizontal, 20)
					.padding(.bottom, 12)
					.disabled(isPackageImportBusy)
			}
			
			if isImporting {
				VStack(spacing: 12) {
					if let total = importProgressTotal, total > 0 {
						ProgressView(value: Double(importProgressHandled), total: Double(total))
					} else {
						ProgressView()
					}
				Text(importProgressLabel.isEmpty ? L10n.t("正在导入…", "Importing…") : importProgressLabel)
						.font(.system(size: 15, weight: .medium))
						.foregroundColor(ScanTheme.ink)
						.accessibilityIdentifier("library.task.progress")
						Button(L10n.t("取消", "Cancel"), role: .cancel) {
							importTaskHandle?.cancel()
						}
						.font(.system(size: 14, weight: .semibold))
						.foregroundColor(ScanTheme.muted)
						.accessibilityIdentifier("library.task.cancel")
				}
				.padding(24)
				.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
				.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
			}
		}
		.toolbar {
			ToolbarItem(placement: .navigationBarTrailing) {
				NavigationLink {
					ScanPackagesView(
						importMessage: $packageImportMessage,
						packagePhotoPickerPresented: $packagePhotoPickerPresented,
						isImportBusy: isPackageImportBusy,
						onPickPhotos: beginPackagePhotos,
						onPackagePhotosSelected: { items in
							guard let presentedPhotoOperation else { return }
							importPhotos(items, packageOperation: presentedPhotoOperation)
						},
						onPackagePhotosCancelled: {
							if !isImporting, let operation = presentedPhotoOperation { _ = finishPackageImport(operation) }
						},
						onPickFiles: beginPackageFiles,
						onStartCamera: beginPackageCamera
					)
				} label: {
					Image(systemName: "folder.badge.plus")
						.font(.system(size: 17, weight: .medium))
						.foregroundColor(ScanTheme.ink)
						.frame(minWidth: 44, minHeight: 44)
				}
				.accessibilityLabel(L10n.t("办事材料包", "Document packages"))
			}
			ToolbarItem(placement: .navigationBarTrailing) {
				Button { showingSettings = true } label: {
					Image(systemName: "gearshape")
						.font(.system(size: 17, weight: .medium))
						.foregroundColor(ScanTheme.ink)
						.frame(minWidth: 44, minHeight: 44)
				}
				.accessibilityLabel(L10n.t("设置", "Settings"))
				.accessibilityIdentifier("settings.open")
			}
		}
		.sheet(isPresented: $showingSettings) { SettingsView() }
		.sheet(isPresented: $showLiveText) { LiveTextScanView() }
		.sheet(isPresented: $showingLibraryTools) {
			ScanLibraryToolsView(selectedFolderID: $selectedFolderID, selectedTags: $selectedTags, startDate: $startDate, endDate: $endDate, accessGrants: $accessGrants)
		}
		.sheet(item: $bulkArchiveRequest) { request in
			ScanBulkArchiveSheet(scans: request.scans) { folderChange, tag in
					try ScanLibraryTools.applyBulkArchive(to: request.scans, folderChange: folderChange, addingTag: tag, access: accessSession, grant: request.grant, in: viewContext)
					finishBulkSelection()
			}
		}
		.alert(L10n.t("批量归档未完成", "Batch organize was not completed"), isPresented: Binding(get: { bulkArchiveMessage != nil }, set: { if !$0 { bulkArchiveMessage = nil } })) {
			Button(L10n.t("好", "OK")) { bulkArchiveMessage = nil }
		} message: { Text(bulkArchiveMessage ?? "") }
		.photosPicker(isPresented: $showPhotoPicker, selection: $photoItems, maxSelectionCount: presentedRecoverySelection == nil ? 20 : 1, matching: .images)
		.fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.pdf, .image], allowsMultipleSelection: presentedRecoverySelection == nil) { [presentedFileOperation, presentedRecoverySelection] result in
			if let recovery = presentedRecoverySelection {
				handleRecoveryFile(result, selection: recovery)
			} else { importFiles(result, packageOperation: presentedFileOperation) }
		}
		.onChange(of: showFileImporter) { [presentedFileOperation, presentedRecoverySelection] showing in
			guard !showing, !isImporting else { return }
			if let recovery = presentedRecoverySelection { clearRecoverySelection(recovery.id) }
			if let operation = presentedFileOperation { _ = finishPackageImport(operation) }
		}
		.onChange(of: photoItems) { [presentedRecoverySelection] items in
			if !items.isEmpty, let recovery = presentedRecoverySelection {
				if recoverySelection.accept(recovery.id) { handleRecoveryPhoto(items, selection: recovery) }
			} else { importPhotos(items) }
		}
		.onChange(of: showPhotoPicker) { [presentedRecoverySelection] showing in
			if !showing, let recovery = presentedRecoverySelection {
				recoverySelection.dismiss(recovery.id, selectionAvailable: !photoItems.isEmpty)
			}
		}
		.confirmationDialog(
			L10n.t("移到最近删除？", "Move to Recently Deleted?"),
			isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
			titleVisibility: .visible,
			presenting: pendingDelete
		) { request in
			Button(L10n.t("删除", "Delete"), role: .destructive) {
				trashAction = request
				pendingDelete = nil
			}
			Button(L10n.t("取消", "Cancel"), role: .cancel) {
				pendingDelete = nil
			}
		} message: { _ in
			Text(L10n.t("30 天内可在设置里找回。", "You can restore it from Settings within 30 days."))
		}
		.confirmationDialog(
			L10n.t("结束未完成的来源获取？", "Finish with acquired sources only?"),
			isPresented: Binding(get: { partialImportTask != nil }, set: { if !$0 { partialImportTask = nil } }),
			titleVisibility: .visible
		) {
			Button(L10n.t("确认并导入已获取来源", "Confirm and import acquired sources"), role: .destructive) {
				guard let task = partialImportTask else { return }
				partialImportTask = nil
				do {
					try taskStore.finishWithAvailableSources(task.id)
					startImportTask(task.id, packageOperation: nil)
				} catch { appState.presentError(.taskRecoveryFailed(error.localizedDescription)) }
			}.accessibilityIdentifier("library.task.partialFinish.confirm")
			Button(L10n.t("取消", "Cancel"), role: .cancel) { partialImportTask = nil }
				.accessibilityIdentifier("library.task.partialFinish.cancel")
		} message: {
			if let task = partialImportTask {
				let missing = (task.missingSelectionIndices ?? []).map { String($0 + 1) }.joined(separator: ", ")
				Text(L10n.t("未获取来源 \(missing) 将排除；其余按原顺序导入。取消保留任务。", "Exclude missing source(s) \(missing); import the rest in order. Cancel keeps the task."))
			}
		}
		.ios16toolbarBackground(ScanTheme.canvas)
		.ignoresSafeArea(edges: .bottom)
		.onChange(of: undoRequest?.id) { id in
			guard let id else { return }
			DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
				if undoRequest?.id == id {
					undoRequest = nil
				}
			}
		}
		.task(id: trashAction?.id) { [trashAction] in
			guard let trashAction, self.trashAction?.id == trashAction.id else { return }
			defer {
				if self.trashAction?.id == trashAction.id { self.trashAction = nil }
			}
			guard await accessSession.performTrash(trashAction, in: viewContext) else { return }
			if trashAction.action == .moveToTrash {
				undoRequest = ScanTrashRequest(.restore, scan: trashAction.scan)
			} else if undoRequest?.id == trashAction.id {
				undoRequest = nil
			}
		}
		.onChange(of: scenePhase) { phase in
			if phase == .background {
				importTaskHandle?.cancel()
				if !showPhotoPicker, !showFileImporter { recoverySelection.cancel() }
			}
		}
		.task {
			do { try ScanPhotoImportTemporaryStorage.prepare() }
			catch { appState.presentError(.taskRecoveryFailed(error.localizedDescription)) }
			await refreshPendingImports()
		}
		.onReceive(NotificationCenter.default.publisher(for: .scanTaskDidChange).receive(on: DispatchQueue.main)) { _ in
			Task { await refreshPendingImports() }
		}
		.onReceive(NotificationCenter.default.publisher(for: .scanTaskDidQuarantineCorruptCheckpoint).receive(on: DispatchQueue.main)) { notification in
			if notification.object as? URL == taskStore.rootURL { Task { await refreshPendingImports() } }
		}
		.onChange(of: accessSession.generation) { _ in
			accessGrants.removeAll()
			selectedTags = ScanLibraryTools.tagFilter(selectedTags, retainingTagsOf: Array(scans))
		}
	}
	
	var emptyLibrary: some View {
		ScrollView {
			VStack(spacing: 16) {
				pendingImportRecoveryCard
				otherTaskRecoveryCards
				VStack(spacing: 0) {
					Spacer(minLength: 20)
					ZStack {
						RoundedRectangle(cornerRadius: 28, style: .continuous).fill(ScanTheme.card)
						Image(systemName: "doc.viewfinder")
							.font(.system(size: 44, weight: .regular)).foregroundColor(ScanTheme.gold)
					}
					.frame(width: 108, height: 108).padding(.bottom, 28)
					Text(L10n.t("还没有扫描件", "No scans yet"))
						.font(.system(size: 28, weight: .semibold, design: .rounded)).foregroundColor(ScanTheme.ink).padding(.bottom, 10)
						.accessibilityIdentifier("library.empty.title")
					Text(L10n.t(
						"点右下角「扫描」拍纸质文件，点左下角「+」从相册、文件导入，或识字扫码。文件在本机，可用你的 iCloud 同步。",
						"Tap Scan to capture paper, or + to import from Photos and Files or scan live text. Items stay on this device and can sync with your iCloud."
					))
					.font(.system(size: 16)).foregroundColor(ScanTheme.muted).multilineTextAlignment(.center).lineSpacing(4).padding(.horizontal, 36)
					Spacer(minLength: 20)
				}
			}
		}
		.padding(.horizontal, 20)
		.padding(.vertical, 12)
	}

	@ViewBuilder
	private var otherTaskRecoveryCards: some View {
		VStack(spacing: 12) {
			ScanSyncWarningCard()
			if !quarantinedTaskIDs.isEmpty {
				VStack(alignment: .leading, spacing: 10) {
					Text(L10n.t("有损坏任务已隔离。可以清理它们的暂存文件来释放空间。", "Damaged tasks were quarantined. Clear their staged files to free up space."))
						.font(.system(size: 14))
						.foregroundColor(ScanTheme.ink)
						.frame(maxWidth: .infinity, alignment: .leading)
						.accessibilityIdentifier("library.task.quarantine.notice")
					Button(L10n.t("清理暂存…", "Clear staged files…"), role: .destructive) {
						quarantineToDiscard = quarantinedTaskIDs
					}
					.buttonStyle(.bordered)
					.accessibilityIdentifier("library.task.quarantine.discard")
				}
				.padding(16)
				.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
				.confirmationDialog(
					L10n.t("清理隔离任务的暂存文件？", "Clear quarantined task files?"),
					isPresented: Binding(get: { quarantineToDiscard != nil }, set: { if !$0 { quarantineToDiscard = nil } }),
					titleVisibility: .visible, presenting: quarantineToDiscard
				) { ids in
					Button(L10n.t("清理暂存", "Clear staged files"), role: .destructive) {
						discardQuarantinedTasks(ids)
					}
					.accessibilityIdentifier("library.task.quarantine.discard.confirm")
					Button(L10n.t("取消", "Cancel"), role: .cancel) { quarantineToDiscard = nil }
						.accessibilityIdentifier("library.task.quarantine.discard.cancel")
				} message: { _ in
					Text(L10n.t("此操作会永久删除隔离任务的暂存文件，包括只存于任务中的未入库扫描页。", "This permanently deletes quarantined files, including captured pages that were staged but never saved to the library."))
				}
			}
			if !isImporting {
				ForEach(pendingImportTasks.filter { $0.kind == .ocr && $0.state != .running && !ScanTaskStore.isLive($0.id) }, id: \.id) { task in
					let scan = task.ocrRecoveryScan(in: scans)
					if scan.map({ !OcrQueue.shared.isRunning($0) }) ?? true {
						ocrRecoveryCard(task, scan: scan)
					}
				}
			}
			if !isImporting, let pendingExport = pendingImportTasks.first(where: { $0.kind == .export && $0.state != .running }) {
				let scan = pendingExport.destinationScanID.flatMap { id in scans.first(where: { $0.id == id }) }
				let recoveryProblem = exportRecoveryProblem(pendingExport, scan: scan)
				VStack(alignment: .leading, spacing: 10) {
					Text(recoveryProblem == nil
						? L10n.t("有待继续的普通导出", "An ordinary export is waiting to continue")
						: L10n.t("普通导出无法继续", "Ordinary export cannot continue"))
						.font(.system(size: 15, weight: .semibold))
					Text(recoveryProblem ?? L10n.t("已保留导出参数，继续时需要重新验证访问和隐私确认。", "Export settings were saved. Access and privacy confirmations will be checked again when you continue."))
						.font(.system(size: 13)).foregroundColor(ScanTheme.muted)
					HStack(spacing: 8) {
						if let scan, recoveryProblem == nil {
							Button(L10n.t("继续导出", "Continue export")) {
								if let problem = exportRecoveryProblem(pendingExport, scan: scan) {
									appState.presentError(.taskRecoveryFailed(problem))
									return
								}
								appState.pendingExportTask = pendingExport
								appState.openScan = scan
							}
							.buttonStyle(.borderedProminent).tint(ScanTheme.cta)
							.accessibilityIdentifier("library.task.export.resume")
						}
						Button(L10n.t("放弃导出…", "Discard export…"), role: .destructive) {
							exportTaskToDiscard = pendingExport
						}
						.buttonStyle(.bordered)
						.accessibilityIdentifier("library.task.export.discard")
					}
				}
				.padding(16).frame(maxWidth: .infinity, alignment: .leading)
				.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
				.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
				.confirmationDialog(
					L10n.t("放弃这次导出任务？", "Discard this export task?"),
					isPresented: Binding(get: { exportTaskToDiscard != nil }, set: { if !$0 { exportTaskToDiscard = nil } }),
					titleVisibility: .visible, presenting: exportTaskToDiscard
				) { task in
					Button(L10n.t("放弃导出", "Discard export"), role: .destructive) { discardExport(task) }
						.accessibilityIdentifier("library.task.export.discard.confirm")
					Button(L10n.t("取消", "Cancel"), role: .cancel) { exportTaskToDiscard = nil }
				} message: { _ in
					Text(L10n.t("只清除本次保留的导出参数，原扫描件会保留。", "This clears the saved export settings. The original scan stays in the library."))
				}
			}
		}
		.confirmationDialog(
			L10n.t("放弃这次文字识别？", "Discard this recognition task?"),
			isPresented: Binding(get: { ocrTaskToDiscard != nil }, set: { if !$0 { ocrTaskToDiscard = nil } }),
			titleVisibility: .visible, presenting: ocrTaskToDiscard
		) { request in
			Button(L10n.t("放弃识别", "Discard recognition"), role: .destructive) { discardOCR(request) }
				.accessibilityIdentifier("library.task.ocr.discard.confirm")
			Button(L10n.t("取消", "Cancel"), role: .cancel) { ocrTaskToDiscard = nil }
				.accessibilityIdentifier("library.task.ocr.discard.cancel")
		} message: { _ in
			Text(L10n.t("只清除这次识别的进度，扫描件和已保存的文字都会保留。", "This clears only the task progress. The scan and saved text are kept."))
		}
	}

	private func ocrRecoveryCard(_ task: ScanTaskCheckpoint, scan: Scan?) -> some View {
		VStack(alignment: .leading, spacing: 10) {
			if let scan {
				Text(task.requiresFreshOCRConfirmation == true ? L10n.t("重新识别需要再次确认", "Re-recognition needs fresh confirmation") : L10n.t("有待继续的文字识别", "Text recognition is waiting to continue"))
					.font(.system(size: 15, weight: .semibold))
				Text(scan.libraryTitle)
					.font(.system(size: 14, weight: .medium)).foregroundColor(ScanTheme.ink).lineLimit(1)
				Text(L10n.t("将重新验证访问；若页面含手工修订，需在页面整理里再次确认覆盖。", "Access will be rechecked; replacing manual OCR edits requires confirmation again in page tools."))
					.font(.system(size: 13)).foregroundColor(ScanTheme.muted)
				Text(L10n.t("已完成 \(task.completedPageIDs.count)/\(task.orderedPageReferences.count) 页", "Completed \(task.completedPageIDs.count)/\(task.orderedPageReferences.count) pages"))
					.font(.system(size: 13)).foregroundColor(ScanTheme.muted).accessibilityIdentifier("library.task.ocr.status")
				Button(task.requiresFreshOCRConfirmation == true ? L10n.t("打开后重新确认", "Open and confirm again") : L10n.t("继续识别", "Continue recognition")) {
					if task.requiresFreshOCRConfirmation == true {
						guard !ScanTaskStore.isLive(task.id), !OcrQueue.shared.isRunning(scan),
							let intent = ScanOCRRecoveryIntent(scan: scan, checkpoint: task),
							(try? ScanPageIdentityValidation.activeReferences(for: scan).contains(intent.reference)) == true else {
							appState.presentError(.taskRecoveryFailed(ScanTaskError.invalidCheckpoint.localizedDescription))
							return
						}
						appState.openOCRRecovery(intent, scan: scan)
					} else { Task { await resumeOCR(task, scan: scan) } }
				}
				.buttonStyle(.borderedProminent).tint(ScanTheme.cta)
				.accessibilityIdentifier("library.task.ocr.resume")
			} else {
				Text(L10n.t("原扫描件、页面或识别进度暂不可用。请稍后再试。", "The scan, page or recognition progress is unavailable. Try again later."))
					.font(.system(size: 14)).foregroundColor(ScanTheme.ink)
					.accessibilityIdentifier("library.task.ocr.unavailable")
			}
			if task.sources.isEmpty {
				Button(L10n.t("放弃识别…", "Discard recognition…"), role: .destructive) {
					ocrTaskToDiscard = ScanOCRDiscardRequest(task: task, scanObjectID: scan?.objectID)
				}
				.buttonStyle(.bordered)
				.accessibilityIdentifier("library.task.ocr.discard")
			}
		}
		.padding(16).frame(maxWidth: .infinity, alignment: .leading)
		.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
	}

	@ViewBuilder
	private var pendingImportRecoveryCard: some View {
		let choices = pendingImportChoices
		if !isImporting, !choices.isEmpty {
			let selectedIndex = choices.firstIndex(where: { $0.id == selectedPendingImportTaskID }) ?? 0
			let pending = choices[selectedIndex]
			let checkKey = [pending.id, sourceCheckRevision]
			let checked = checkedSources?.key == checkKey
			let missingSources = checked ? checkedSources?.missing ?? [] : []
			let missingIndices = pending.missingSelectionIndices ?? []
			let destinationExists = pending.destinationScanID.map { id in scans.lazy.filter { $0.id == id }.prefix(2).count == 1 } ?? false
			let canContinueFromHome = pending.canContinueImportFromHome(destinationExists: destinationExists)
			let canReconcile = destinationExists && !pending.canContinueImportFromHome(destinationExists: false)
			let needsSources = !missingIndices.isEmpty || (!missingSources.isEmpty && !canReconcile)
			VStack(alignment: .leading, spacing: 12) {
				Text(L10n.t("有未完成的导入", "An import is waiting to continue"))
					.font(.system(size: 15, weight: .semibold)).foregroundColor(ScanTheme.ink)
				if choices.count > 1 {
					HStack {
						Button(L10n.t("上一个", "Previous")) {
							recoverySelection.cancel()
							selectedPendingImportTaskID = choices[max(0, selectedIndex - 1)].id
						}.disabled(selectedIndex == 0)
							.accessibilityIdentifier("library.task.previous")
						Spacer(minLength: 12)
						Text(L10n.t("导入 \(selectedIndex + 1) / \(choices.count)", "Import \(selectedIndex + 1) of \(choices.count)"))
							.accessibilityIdentifier("library.task.counter")
						Spacer(minLength: 12)
						Button(L10n.t("下一个", "Next")) {
							recoverySelection.cancel()
							selectedPendingImportTaskID = choices[min(choices.count - 1, selectedIndex + 1)].id
						}.disabled(selectedIndex + 1 >= choices.count)
							.accessibilityIdentifier("library.task.next")
					}
				}
				if checked {
					Text(L10n.t("已保存 \(pending.orderedPageReferences.count) 页；有 \(missingSources.count + missingIndices.count) 个来源需要重新选择；继续前会重新验证访问权限。", "\(L10n.count(pending.orderedPageReferences.count, "page")) saved; \(missingSources.count + missingIndices.count) sources need to be selected again; access will be checked before continuing."))
						.font(.system(size: 13)).multilineTextAlignment(.leading).foregroundColor(ScanTheme.muted)
						.accessibilityIdentifier("library.task.status")
				} else {
					Text(L10n.t("正在检查暂存来源…", "Checking staged sources…"))
						.font(.system(size: 13)).foregroundColor(ScanTheme.muted)
				}
				if pending.firstPageCommitInFlight {
					Text(destinationExists
						? L10n.t("首张页面可能已保存。继续将先核对本机资料库，再恢复后续来源；已保存页面不会重复添加，目标不存在时也不会自动重建。", "The first page may already be saved. Continue to reconcile the local library before resuming sources; saved pages will not be duplicated, and a missing destination will not be recreated.")
						: L10n.t("首张页面可能已保存，但目标扫描件已不存在。此任务不会重建它；请核对资料库后，从原始来源新建导入。", "The first page may have been saved, but the destination scan no longer exists. This task will not recreate it; verify the library before importing from the source again."))
						.font(.system(size: 13, weight: .medium)).foregroundColor(ScanTheme.gold)
				}
				let targetMissing = !canContinueFromHome
				if targetMissing && !pending.firstPageCommitInFlight {
					Text(pending.requiresExistingDestination
						? L10n.t("追加目标已不存在，任务不会恢复或重建它。需要时请从原始来源新建一次导入。", "The append target no longer exists; this task will not restore or recreate it. Start a new import from the original source if needed.")
						: L10n.t("目标扫描件已不存在，任务不会恢复或重建已删除页面。请核对资料库后，从原始来源新建导入。", "The destination scan no longer exists; it will not be restored or recreated. Verify the library before importing again."))
						.font(.system(size: 13, weight: .medium)).foregroundColor(ScanTheme.gold)
						.accessibilityIdentifier("library.task.unavailable")
				}
				ForEach(missingSources, id: \.id) { source in
					HStack(spacing: 10) {
						Text(L10n.t("来源 \(source.selectionIndex + 1)", "Source \(source.selectionIndex + 1)"))
						Button(L10n.t("重新选择文件", "Choose file again")) { beginReselectFile(source, task: pending) }
						if [".jpg", ".jpeg", ".png", ".heic"].contains(where: { source.relativePath.lowercased().hasSuffix($0) }) {
							Button(L10n.t("重新选择照片", "Choose photo again")) { beginReselectPhoto(source, task: pending) }
						}
					}
					.font(.system(size: 12))
				}
				ForEach(missingIndices, id: \.self) { index in
					HStack(spacing: 10) {
						Text(L10n.t("未获取来源 \(index + 1)", "Source \(index + 1) was not acquired"))
						if pending.acquisitionKind == "photos" {
							Button(L10n.t("重新选照片", "Choose photo")) { beginMissingSourcePhoto(index, task: pending) }
						} else if pending.acquisitionKind == "files" {
							Button(L10n.t("重新选文件", "Choose file")) { beginMissingSourceFile(index, task: pending) }
						} else {
							Button(L10n.t("补拍此页", "Recapture this page")) { beginMissingSourceCamera(index, task: pending) }
						}
					}
					.font(.system(size: 12))
				}
				if canContinueFromHome {
					if needsSources {
						Text(L10n.t("请先补齐上方缺失的来源，再继续导入。", "Provide the missing sources above before continuing the import."))
							.font(.system(size: 13)).foregroundColor(ScanTheme.muted)
							.accessibilityIdentifier("library.task.needsSources")
					} else if !missingSources.isEmpty && !pending.firstPageCommitInFlight {
						Text(L10n.t("继续时会先核对已保存的页面。尚未保存的页面仍需补齐来源。", "Continue to check saved pages. Unsaved pages still need their sources."))
							.font(.system(size: 13)).foregroundColor(ScanTheme.muted)
					}
					Button(L10n.t("继续导入", "Continue import")) { resumeImport(pending) }
						.buttonStyle(.borderedProminent).tint(ScanTheme.cta)
						.disabled(!checked || needsSources)
						.accessibilityIdentifier("library.task.resume")
				}
				if checked, missingSources.isEmpty, !pending.firstPageCommitInFlight, !targetMissing, !missingIndices.isEmpty, !pending.sources.isEmpty {
					Button(L10n.t("仅导入已获取来源并结束任务…", "Import acquired sources only and end task…")) { partialImportTask = pending }
						.font(.system(size: 13, weight: .medium)).accessibilityIdentifier("library.task.partialFinish")
				}
				Button(L10n.t("放弃导入…", "Discard import…"), role: .destructive) { importTaskToDiscard = pending }
					.buttonStyle(.bordered)
					.accessibilityIdentifier("library.task.discard")
					.confirmationDialog(
						L10n.t("放弃这次导入任务？", "Discard this import task?"),
						isPresented: Binding(get: { importTaskToDiscard != nil }, set: { if !$0 { importTaskToDiscard = nil } }),
						titleVisibility: .visible, presenting: importTaskToDiscard
					) { task in
						Button(L10n.t("放弃导入", "Discard import"), role: .destructive) { discardImport(task) }
							.accessibilityIdentifier("library.task.discard.confirm")
						Button(L10n.t("取消", "Cancel"), role: .cancel) { importTaskToDiscard = nil }
							.accessibilityIdentifier("library.task.discard.cancel")
					} message: { _ in
						Text(L10n.t("已保存到资料库的页面会保留。还留在这个任务里、没入库的来源会被永久删除，包括只存在这个任务里的拍摄页面，删除后无法恢复。", "Pages already saved to the library are kept. Sources still staged in this task are permanently deleted, including captured pages that exist only in this task. This can’t be undone."))
					}
			}
			.padding(16).frame(maxWidth: .infinity, alignment: .leading)
			.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
			.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
			.task(id: checkKey) {
				let store = taskStore
				let check = Task.detached(priority: .utility) { store.missingSources(in: pending) }
				let missing = await withTaskCancellationHandler(operation: { await check.value }, onCancel: { check.cancel() })
				guard !Task.isCancelled else { return }
				checkedSources = (checkKey, missing)
			}
		}
	}
	
	var scanLibrary: some View {
		let displayedScans = visibleScans
		return ScrollView {
			VStack(alignment: .leading, spacing: 16) {
				searchField.padding(.top, 8)
				filterRow
				pendingImportRecoveryCard
				otherTaskRecoveryCards
				NavigationLink(destination: ScanReceiptsView()) {
					HStack(spacing: 10) {
						Image(systemName: "receipt")
						Text(L10n.t("收据台账与报销", "Receipts and reimbursement"))
						Spacer()
						Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
					}
					.font(.system(size: 15, weight: .semibold)).foregroundColor(ScanTheme.ink)
					.padding(14).background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
					.overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
				}
				.buttonStyle(.plain)
				.accessibilityIdentifier("library.receipts")
				Button { showingLibraryTools = true } label: {
					Label(L10n.t("资料夹、标签与日期", "Folders, tags & dates"), systemImage: "line.3.horizontal.decrease.circle")
						.font(.system(size: 14, weight: .semibold))
						.foregroundColor(ScanTheme.ink)
				}
					.frame(minHeight: 40)
					.accessibilityIdentifier("library.tools.open")
				if isBulkSelecting {
					HStack(spacing: 12) {
						Text(L10n.t("已选择 \(selectedVisibleScans.count) 份", "\(selectedVisibleScans.count) selected"))
							.font(.system(size: 14, weight: .semibold))
						Spacer()
						Button(L10n.t("取消", "Cancel")) { finishBulkSelection() }
							.accessibilityIdentifier("library.bulk.cancel")
						Button(L10n.t("归档", "Organize")) { beginBulkArchive() }
							.buttonStyle(.borderedProminent)
							.tint(ScanTheme.cta)
							.disabled(selectedVisibleScans.isEmpty)
							.accessibilityIdentifier("library.bulk.archive")
					}
					.padding(12)
					.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
					.overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
				} else {
					Button { isBulkSelecting = true } label: {
						Label(L10n.t("批量整理", "Batch organize"), systemImage: "checklist")
							.font(.system(size: 14, weight: .semibold))
							.foregroundColor(ScanTheme.ink)
					}
					.frame(minHeight: 40)
					.accessibilityIdentifier("library.bulk.begin")
				}
				if displayedScans.isEmpty {
					VStack(spacing: 14) {
						Text(emptyResultText)
							.font(.system(size: 16))
							.foregroundColor(ScanTheme.muted)
						if hasLibraryFilter {
							Button {
								filter = .all
								searchText = ""
								selectedFolderID = nil
								selectedTags = []
								startDate = nil
								endDate = nil
							} label: {
								Text(L10n.t("查看全部", "Show all"))
									.font(.system(size: 15, weight: .semibold))
									.foregroundColor(ScanTheme.ink)
									.padding(.horizontal, 16)
									.frame(minHeight: 44)
									.background(ScanTheme.well, in: Capsule())
							}
							.buttonStyle(SettingsPressStyle())
						}
					}
					.frame(maxWidth: .infinity)
					.padding(.top, 48)
				} else {
					LazyVStack(alignment: .leading, spacing: 16) {
						ForEach(displayedScans, id: \.objectID) { scan in
							if isBulkSelecting {
								Button { toggleBulkSelection(scan) } label: {
									HStack(spacing: 12) {
										Image(systemName: scan.id.map { bulkSelectedIDs.contains($0) } == true ? "checkmark.circle.fill" : "circle")
											.foregroundColor(ScanTheme.cta)
										ScanRowCard(scan: scan, searchText: searchText)
									}
								}
								.buttonStyle(.plain)
								.accessibilityIdentifier("library.bulk.select.\(scan.id?.uuidString.lowercased() ?? "missing")")
							} else {
								Button {
									openedScan = (id: UUID(), scan: scan, match: scan.searchMatches(searchText).first)
									isScanOpen = true
								} label: {
									ScanRowCard(scan: scan, searchText: searchText)
								}
								.buttonStyle(.plain)
								.accessibilityIdentifier("library.scan.\(scan.id?.uuidString.lowercased() ?? "missing")")
								.contextMenu {
								Button {
									toggle(\.fave, of: scan)
								} label: {
									Label(scan.fave ? L10n.t("取消收藏", "Unfavorite") : L10n.t("收藏", "Favorite"), systemImage: scan.fave ? "star.slash" : "star")
								}
								Button {
									toggle(\.pinned, of: scan)
								} label: {
									Label(scan.pinned ? L10n.t("取消置顶", "Unpin") : L10n.t("置顶", "Pin"), systemImage: scan.pinned ? "pin.slash" : "pin")
								}
								Button(role: .destructive) {
									pendingDelete = ScanTrashRequest(.moveToTrash, scan: scan)
								} label: {
									Label(L10n.t("删除", "Delete"), systemImage: "trash")
								}
								.disabled(trashAction != nil)
								}
							}
						}
					}
				}
				Spacer().frame(height: 120)
			}
			.padding(.horizontal, 20)
		}
		.ios16scrollContentBackground()
		.iOSScrollDismissesKeyboard()
		.background {
			NavigationLink(isActive: $isScanOpen) {
				if let openedScan {
					ScanDetailView(scan: openedScan.scan, initialMatch: openedScan.match).id(openedScan.id)
				}
			} label: { EmptyView() }
		}
		.task(id: "\(searchRevision)\n\(searchText)") { await refreshSearchMatches() }
		.onReceive(NotificationCenter.default.publisher(for: .NSManagedObjectContextObjectsDidChange, object: viewContext)) { _ in noteLibraryChange() }
		.onReceive(NotificationCenter.default.publisher(for: .NSManagedObjectContextDidSave, object: viewContext)) { _ in noteLibraryChange() }
	}

	@MainActor
	private func refreshSearchMatches() async {
		let query = searchText
		guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
			  let coordinator = viewContext.persistentStoreCoordinator else {
			searchMatches = nil
			return
		}
		do {
			try await Task.sleep(nanoseconds: 250_000_000)
			let ids = try await ScanLibraryTools.textMatches(for: query, coordinator: coordinator)
			try Task.checkCancellation()
			searchMatches = (query: query, ids: ids)
		} catch is CancellationError {
		} catch {
			searchMatches = (query: query, ids: [])
		}
	}

	private func noteLibraryChange() {
		if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { searchRevision &+= 1 }
	}

	private func toggle(_ flag: ReferenceWritableKeyPath<Scan, Bool>, of scan: Scan) {
		Task {
			do {
				try await accessSession.toggle(flag, of: scan, reason: L10n.t("验证后修改这份扫描件的收藏或置顶", "Authenticate to change this scan’s favorite or pin"))
			} catch {
				appState.presentError(.cameraFailed(error.localizedDescription))
			}
		}
	}

	private func toggleBulkSelection(_ scan: Scan) {
		guard let id = scan.id else { return }
		if bulkSelectedIDs.contains(id) { bulkSelectedIDs.remove(id) }
		else { bulkSelectedIDs.insert(id) }
	}

	private func finishBulkSelection() {
		isBulkSelecting = false
		bulkSelectedIDs.removeAll()
		bulkArchiveRequest = nil
	}

	private func beginBulkArchive() {
		let selected = selectedVisibleScans
		guard !selected.isEmpty else { return }
		let selectedIDs = Set(selected.compactMap(\.id))
		Task {
			do {
				let grant = try await accessSession.authorize(scans: selected, reason: L10n.t("批量整理扫描件", "Batch organize scans"))
				guard Set(selectedVisibleScans.compactMap(\.id)) == selectedIDs else { throw ScanAccessError.denied }
				bulkArchiveRequest = ScanBulkArchiveRequest(scans: selected, grant: grant)
			} catch {
				bulkArchiveMessage = L10n.t("验证未完成或所选扫描件已变化，未更改资料夹和标签。", "Authentication was not completed or selected scans changed. Folders and tags were not changed.")
			}
		}
	}
	
	var filterRow: some View {
		ScrollView(.horizontal, showsIndicators: false) {
			HStack(spacing: 8) {
				ForEach(LibraryFilter.allCases) { item in
					Button { filter = item } label: {
						Text(item.title)
							.font(.system(size: 14, weight: .semibold))
							.foregroundColor(filter == item ? ScanTheme.onCta : ScanTheme.ink)
							.padding(.horizontal, 12)
							.frame(minHeight: 36)
							.background(filter == item ? ScanTheme.cta : ScanTheme.well, in: Capsule())
							.contentShape(Capsule())
							.frame(minHeight: 44)
					}
					.buttonStyle(SettingsPressStyle())
					.accessibilityAddTraits(filter == item ? [.isSelected] : [])
				}
			}
		}
	}
	
	var searchField: some View {
		HStack(spacing: 10) {
			Image(systemName: "magnifyingglass").foregroundColor(ScanTheme.muted)
			TextField(L10n.t("搜索标题或识别文字", "Search titles or text"), text: $searchText)
				.foregroundColor(ScanTheme.ink)
				.accessibilityIdentifier("library.search")
		}
		.padding(.horizontal, 14)
		.frame(minHeight: 44)
		.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
	}
	
	var bottomBar: some View {
		HStack(spacing: 10) {
			Menu {
				ForEach(ScanCategory.allCases) { category in
					Button { startScan(category: category) } label: {
						Label(category.scanActionTitle, systemImage: category.systemImage)
					}
				}
				Divider()
				Button { pickPhotos() } label: { Label(L10n.t("从相册导入", "Import photos"), systemImage: "photo.on.rectangle") }
					.accessibilityIdentifier("library.import.photos")
				Button { beginNormalFileImport() } label: { Label(L10n.t("从文件导入", "Import files"), systemImage: "folder") }
					.accessibilityIdentifier("library.import.files")
				Button { showLiveText = true } label: { Label(L10n.t("识字 / 扫码", "Live text"), systemImage: "text.viewfinder") }
				Divider()
				Button { showingLibraryTools = true } label: { Label(L10n.t("资料夹与标签", "Folders & tags"), systemImage: "folder.badge.gearshape") }
			} label: {
				Image(systemName: "plus")
					.font(.system(size: 18, weight: .semibold))
					.foregroundColor(ScanTheme.ink)
					.frame(width: 56, height: 56)
					.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
					.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
			}
			.accessibilityLabel(L10n.t("更多扫描方式", "More ways to scan"))
			.accessibilityHint(L10n.t("扫描收据、证件，或从相册、文件导入，也可识字扫码", "Scan receipts or IDs, import from Photos or Files, or scan live text"))
			.accessibilityIdentifier("library.quickActions")
			
			Button { startScan() } label: {
				HStack(spacing: 10) {
					Image(systemName: "doc.viewfinder").font(.system(size: 20, weight: .semibold))
					Text(L10n.t("扫描", "Scan")).font(.system(size: 18, weight: .semibold))
				}
				.foregroundColor(ScanTheme.onCta)
				.frame(maxWidth: .infinity)
				.frame(height: 56)
				.background(ScanTheme.cta, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
			}
			.accessibilityLabel(L10n.t("开始扫描", "Start Scan"))
			.accessibilityIdentifier("library.scan.start")
		}
	}
	
	func startScan(category: ScanCategory = .office) {
		recoverySelection.cancel()
		appState.pendingCategory = category
		withAnimation(.easeInOut) {
			appState.viewState = .Page
		}
	}

	private func beginPackagePhotos(for item: ScanPackageItem, category: ScanCategory) {
		guard !isPackageImportBusy,
			let operation = packageImportState.begin(targetItemID: item.objectID, category: category, kind: .photos) else { return }
		recoverySelection.cancel()
		packageImportMessage = nil
		photoPickerOperation = operation
		packagePhotoPickerPresented = true
	}

	private func beginPackageFiles(for item: ScanPackageItem, category: ScanCategory) {
		guard !isPackageImportBusy, let operation = packageImportState.begin(targetItemID: item.objectID, category: category, kind: .files) else { return }
		recoverySelection.cancel()
		packageImportMessage = nil
		filePickerOperation = operation
		showFileImporter = true
	}

	private func beginPackageCamera(for item: ScanPackageItem, category: ScanCategory) {
		guard !isPackageImportBusy, let operation = packageImportState.begin(targetItemID: item.objectID, category: category, kind: .camera) else { return }
		recoverySelection.cancel()
		packageImportMessage = nil
		let accepted = CameraScanViewModel.shared.present(.create(category, packageOperation: operation, onSaved: { _ in
			_ = self.finishPackageImport(operation)
		}, onCancelled: {
			_ = self.finishPackageImport(operation)
		}))
		if !accepted {
			_ = finishPackageImport(operation)
			packageImportMessage = L10n.t("相机当前正忙，请稍后再试。", "The camera is busy. Try again shortly.")
		}
	}

	@discardableResult
	private func finishPackageImport(_ operation: ScanPackageImportOperation) -> Bool {
		guard packageImportState.finish(operation.id) != nil else { return false }
		if photoPickerOperation?.id == operation.id { photoPickerOperation = nil }
		if filePickerOperation?.id == operation.id { filePickerOperation = nil }
		return true
	}

	func pickPhotos() {
		recoverySelection.cancel()
		if let previous = photoPickerOperation { _ = finishPackageImport(previous) }
		photoPickerOperation = nil
		photoItems = []
		showPhotoPicker = true
	}

	private func beginNormalFileImport() {
		recoverySelection.cancel()
		filePickerOperation = nil
		showFileImporter = true
	}
	
	func importPhotos(_ items: [PhotosPickerItem], packageOperation: ScanPackageImportOperation? = nil) {
		guard !isImporting, !items.isEmpty else { return }
		if let packageOperation, !packageImportState.accepts(packageOperation.id) { return }
		guard items.count <= 100 else {
			let error = ScanTaskError.tooManySources
			packageImportMessage = error.localizedDescription
			appState.presentError(.taskRecoveryFailed(error.localizedDescription))
			if let packageOperation { _ = finishPackageImport(packageOperation) }
			return
		}
		photoItems = []
		let category = packageOperation?.category ?? .office
		let packageItemID = packageOperation.flatMap { packageItemUUID(for: $0) }
		if let packageOperation, packageItemID == nil {
			_ = finishPackageImport(packageOperation)
			packageImportMessage = L10n.t("目标清单条目已不存在，未开始导入；请重新选择目标。", "The checklist item no longer exists. Import did not start; choose a target again.")
			return
		}
		let checkpoint: ScanTaskCheckpoint
		do {
			checkpoint = try taskStore.createImport(category: category, operationID: packageOperation?.id, packageItemID: packageItemID, requestedSourceCount: items.count)
		} catch {
			if let packageOperation { _ = finishPackageImport(packageOperation) }
			packageImportMessage = error.localizedDescription
			appState.presentError(.taskRecoveryFailed(error.localizedDescription))
			return
		}
		do { try taskStore.update(checkpoint.id) { $0.acquisitionKind = "photos" } }
		catch {
			if let packageOperation { _ = finishPackageImport(packageOperation) }
			packageImportMessage = L10n.t("来源记录失败；已保留导入检查点，可稍后恢复。", "Could not record the source type. The import checkpoint was kept for recovery.")
			Task { await refreshPendingImports() }
			appState.presentError(.importFailed)
			return
		}
		isImporting = true
		importProgressTotal = nil
		importProgressHandled = 0
		let store = taskStore
		importTaskHandle = Task {
			var acquired = 0
			var missing = 0
			var storageLimitMessage: String?
			for (index, item) in items.enumerated() {
				guard !Task.isCancelled else { missing += items.count - index; break }
				importProgressLabel = L10n.t("正在保留照片来源（\(index + 1)/\(items.count)）", "Saving photo source (\(index + 1)/\(items.count))")
				do {
					guard let transferred = try await item.loadTransferable(type: ScanPhotoImportFile.self) else { missing += 1; continue }
					defer { try? transferred.cleanup() }
					guard !Task.isCancelled else { missing += items.count - index; break }
					_ = try await Task.detached(priority: .utility) {
						try store.stageFile(transferred.fileURL, for: checkpoint.id, selectionIndex: index)
					}.value
					acquired += 1
				} catch let error as ScanTaskError where error.isStorageLimit {
					missing += 1
					storageLimitMessage = storageLimitMessage ?? error.localizedDescription
					if error.stopsAcquisitionAfterLimitFailure { missing += items.count - index - 1; break }
				} catch {
					missing += 1
				}
			}
			do { _ = try store.finishAcquisition(checkpoint.id) }
			catch {
				await finishFailedImport(packageOperation: packageOperation, error: error)
				return
			}
			if Task.isCancelled {
				await finishPausedImport(checkpoint.id, savedPages: 0, packageOperation: packageOperation, missingSources: missing)
				return
			}
			if let storageLimitMessage {
				await finishPausedImport(checkpoint.id, savedPages: 0, packageOperation: packageOperation, missingSources: missing, reason: storageLimitMessage)
				appState.presentError(.taskRecoveryFailed(storageLimitMessage))
				return
			}
			guard acquired > 0 else {
				try? store.update(checkpoint.id) { $0.state = .paused }
				await finishPausedImport(checkpoint.id, savedPages: 0, packageOperation: packageOperation, missingSources: missing)
				return
			}
			await executeImportTask(checkpoint.id, packageOperation: packageOperation)
		}
	}
	
	func importFiles(_ result: Result<[URL], Error>, packageOperation: ScanPackageImportOperation? = nil) {
		guard !isImporting else { return }
		if let packageOperation, !packageImportState.accepts(packageOperation.id) { return }
		switch result {
		case .failure(let error):
			// 用户点「取消」也会走到这里，不该报错吓人。
			if let packageOperation { _ = finishPackageImport(packageOperation) }
			guard (error as NSError).code != NSUserCancelledError else { return }
			packageImportMessage = L10n.t("导入失败，材料包未更改。", "Import failed; the package was not changed.")
			appState.presentError(.importFailed)
		case .success(let urls):
			guard !urls.isEmpty else { if let packageOperation { _ = finishPackageImport(packageOperation) }; return }
			guard urls.count <= 100 else {
				let error = ScanTaskError.tooManySources
				packageImportMessage = error.localizedDescription
				appState.presentError(.taskRecoveryFailed(error.localizedDescription))
				if let packageOperation { _ = finishPackageImport(packageOperation) }
				return
			}
			let category = packageOperation?.category ?? .office
			let packageItemID = packageOperation.flatMap { packageItemUUID(for: $0) }
			if let packageOperation, packageItemID == nil {
				_ = finishPackageImport(packageOperation)
				packageImportMessage = L10n.t("目标清单条目已不存在，未开始导入；请重新选择目标。", "The checklist item no longer exists. Import did not start; choose a target again.")
				return
			}
			let checkpoint: ScanTaskCheckpoint
			do {
				checkpoint = try taskStore.createImport(category: category, operationID: packageOperation?.id, packageItemID: packageItemID, requestedSourceCount: urls.count)
			} catch {
				if let packageOperation { _ = finishPackageImport(packageOperation) }
				packageImportMessage = error.localizedDescription
				appState.presentError(.taskRecoveryFailed(error.localizedDescription))
				return
			}
			do { try taskStore.update(checkpoint.id) { $0.acquisitionKind = "files" } }
			catch {
				if let packageOperation { _ = finishPackageImport(packageOperation) }
				packageImportMessage = L10n.t("来源记录失败；已保留导入检查点，可稍后恢复。", "Could not record the source type. The import checkpoint was kept for recovery.")
				Task { await refreshPendingImports() }
				appState.presentError(.importFailed)
				return
			}
			isImporting = true
			importProgressTotal = nil
			importProgressHandled = 0
			let store = taskStore
			importTaskHandle = Task {
				var copied = 0
				var failed = 0
				var storageLimitMessage: String?
				for (index, url) in urls.enumerated() {
					guard !Task.isCancelled else { failed += urls.count - index; break }
					importProgressLabel = L10n.t("正在保留文件来源（\(index + 1)/\(urls.count)）", "Saving file source (\(index + 1)/\(urls.count))")
					let accessed = url.startAccessingSecurityScopedResource()
					defer { if accessed { url.stopAccessingSecurityScopedResource() } }
					do {
						_ = try await Task.detached(priority: .utility) {
							try store.stageFile(url, for: checkpoint.id, selectionIndex: index)
						}.value
						copied += 1
					} catch let error as ScanTaskError where error.isStorageLimit {
						failed += 1
						storageLimitMessage = storageLimitMessage ?? error.localizedDescription
						if error.stopsAcquisitionAfterLimitFailure { failed += urls.count - index - 1; break }
					} catch {
						failed += 1
					}
				}
				do { _ = try store.finishAcquisition(checkpoint.id) }
				catch {
					await finishFailedImport(packageOperation: packageOperation, error: error)
					return
				}
				if Task.isCancelled {
					await finishPausedImport(checkpoint.id, savedPages: 0, packageOperation: packageOperation, missingSources: failed)
					return
				}
				if let storageLimitMessage {
					await finishPausedImport(checkpoint.id, savedPages: 0, packageOperation: packageOperation, missingSources: failed, reason: storageLimitMessage)
					appState.presentError(.taskRecoveryFailed(storageLimitMessage))
					return
				}
				guard copied > 0 else {
					await finishPausedImport(checkpoint.id, savedPages: 0, packageOperation: packageOperation, missingSources: failed)
					return
				}
				await executeImportTask(checkpoint.id, packageOperation: packageOperation)
			}
		}
	}

	private func packageItemUUID(for operation: ScanPackageImportOperation) -> UUID? {
		(try? viewContext.existingObject(with: operation.targetItemID) as? ScanPackageItem)?.id
	}

	private func resumeImport(_ checkpoint: ScanTaskCheckpoint) {
		guard !isImporting else { return }
		startImportTask(checkpoint.id, packageOperation: nil)
	}

	private func resumeOCR(_ checkpoint: ScanTaskCheckpoint, scan: Scan) async {
		do {
			let grant = try await accessSession.authorize(scans: [scan], reason: L10n.t("继续识别扫描件文字", "Continue recognizing scan text"))
			guard !OcrQueue.shared.isRunning(scan) else {
				await refreshPendingImports()
				return
			}
			if !OcrQueue.shared.continueRecognition(checkpoint, for: scan, access: accessSession, grant: grant) {
				await refreshPendingImports()
			}
		} catch { appState.presentError(.taskRecoveryFailed(error.localizedDescription)) }
	}

	private func beginReselectFile(_ source: ScanImportSource, task: ScanTaskCheckpoint) {
		_ = recoverySelection.begin(taskID: task.id, target: .source(source.id))
		filePickerOperation = nil
		showFileImporter = true
	}

	private func beginReselectPhoto(_ source: ScanImportSource, task: ScanTaskCheckpoint) {
		_ = recoverySelection.begin(taskID: task.id, target: .source(source.id))
		photoPickerOperation = nil
		photoItems = []
		showPhotoPicker = true
	}

	private func beginMissingSourceFile(_ index: Int, task: ScanTaskCheckpoint) {
		_ = recoverySelection.begin(taskID: task.id, target: .selection(index))
		filePickerOperation = nil
		showFileImporter = true
	}

	private func beginMissingSourcePhoto(_ index: Int, task: ScanTaskCheckpoint) {
		_ = recoverySelection.begin(taskID: task.id, target: .selection(index))
		photoPickerOperation = nil
		photoItems = []
		showPhotoPicker = true
	}

	private func beginMissingSourceCamera(_ index: Int, task: ScanTaskCheckpoint) {
		recoverySelection.cancel()
		if !CameraScanViewModel.shared.present(.resumeImport(taskID: task.id, selectionIndex: index)) {
			appState.presentError(.cameraBusy)
		}
	}

	private func handleRecoveryFile(_ result: Result<[URL], Error>, selection: ScanRecoverySelection) {
		guard recoverySelection.accepts(selection.id) else { return }
		defer { clearRecoverySelection(selection.id) }
		guard case .success(let urls) = result, let url = urls.first else { return }
		let accessed = url.startAccessingSecurityScopedResource()
		defer { if accessed { url.stopAccessingSecurityScopedResource() } }
		do {
			guard try recoverySelection.recoverFile(url, for: selection, store: taskStore) else { return }
			Task { await refreshPendingImports() }
		} catch {
			appState.presentError(.taskRecoveryFailed(error.localizedDescription))
		}
	}

	private func handleRecoveryPhoto(_ items: [PhotosPickerItem], selection: ScanRecoverySelection) {
		guard recoverySelection.accepts(selection.id), let item = items.first else { clearRecoverySelection(selection.id); return }
		photoItems = []
		Task {
			defer { clearRecoverySelection(selection.id) }
			do {
				guard let transferred = try await item.loadTransferable(type: ScanPhotoImportFile.self) else { throw ScanTaskError.missingSource }
				defer { try? transferred.cleanup() }
				guard try recoverySelection.recoverFile(transferred.fileURL, for: selection, store: taskStore) else { return }
				await refreshPendingImports()
			} catch {
				guard !Task.isCancelled, recoverySelection.accepts(selection.id) else { return }
				appState.presentError(.taskRecoveryFailed(error.localizedDescription))
			}
		}
	}

	private func clearRecoverySelection(_ id: UUID) {
		_ = recoverySelection.finish(id)
	}

	private func startImportTask(_ id: UUID, packageOperation: ScanPackageImportOperation?) {
		guard !isImporting else { return }
		recoverySelection.cancel()
		isImporting = true
		importProgressHandled = 0
		importProgressTotal = nil
		importProgressLabel = L10n.t("正在准备导入…", "Preparing to import…")
		importTaskHandle = Task { await executeImportTask(id, packageOperation: packageOperation) }
	}

	private func executeImportTask(_ id: UUID, packageOperation: ScanPackageImportOperation?) async {
		do {
			let result = try await ScanImport.runTask(id: id, store: taskStore, context: viewContext, access: accessSession) { handled, total, saved in
				self.importProgressHandled = handled
				self.importProgressTotal = total
				if let total {
					self.importProgressLabel = L10n.t("已保存 \(saved) 页 · 已处理 \(handled)/\(total)", "Saved \(L10n.count(saved, "page")) · Processed \(handled)/\(total)")
				} else {
					self.importProgressLabel = L10n.t("已保存 \(saved) 页", "Saved \(L10n.count(saved, "page"))")
				}
			}
			isImporting = false
			importTaskHandle = nil
			let scan = try CameraScanViewModel.recognizeImport(result, in: viewContext, access: accessSession, queue: .shared)
			if let packageOperation {
				guard finishPackageImport(packageOperation) else { return }
			}
			let missing = result.droppedPages + result.droppedSources + result.skippedOverLimit + result.missingAcquisitionCount
			if result.packageAssociationSucceeded == false {
				var message = L10n.t("扫描件已保存，但清单关联失败；来源和检查点已保留，可稍后继续。", "The scan was saved, but linking failed. Sources and the checkpoint were kept so you can resume later.")
				if missing > 0 { message += " " + ScanUserError.partialImport(missing).message }
				if packageOperation == nil { appState.presentError(.taskRecoveryFailed(message)) }
				else { packageImportMessage = message }
			} else {
				if packageOperation == nil, result.packageAssociationSucceeded == nil { appState.openScan = scan }
				if missing > 0 { appState.presentError(.partialImport(missing)) }
			}
			await refreshPendingImports()
		} catch is CancellationError {
			try? taskStore.update(id) { $0.state = .paused }
			let count = (try? taskStore.checkpoint(id: id).orderedPageReferences.count) ?? 0
			await finishPausedImport(id, savedPages: count, packageOperation: packageOperation, missingSources: 0)
		} catch ScanTaskError.acquisitionIncomplete {
			try? taskStore.update(id) { $0.state = .paused }
			let checkpoint = try? taskStore.checkpoint(id: id)
			let count = checkpoint?.orderedPageReferences.count ?? 0
			let missing = checkpoint?.missingSelectionIndices?.count ?? 0
			await finishPausedImport(id, savedPages: count, packageOperation: packageOperation, missingSources: missing)
		} catch {
			try? taskStore.update(id) { $0.state = .failed }
			await finishFailedImport(packageOperation: packageOperation, error: error)
		}
	}

	private func finishPausedImport(_ id: UUID, savedPages: Int, packageOperation: ScanPackageImportOperation?, missingSources: Int, reason: String? = nil) async {
		isImporting = false
		importTaskHandle = nil
		if let packageOperation { _ = finishPackageImport(packageOperation) }
		let paused = L10n.t("导入已暂停，已保存 \(savedPages) 页；可稍后继续。\(missingSources > 0 ? "另有 \(missingSources) 个来源需重新选择。" : "")", "Import paused with \(L10n.count(savedPages, "saved page")). You can continue later.\(missingSources > 0 ? " \(missingSources) sources need to be selected again." : "")")
		packageImportMessage = [paused, reason].compactMap { $0 }.joined(separator: " ")
		await refreshPendingImports()
	}

	private func finishFailedImport(packageOperation: ScanPackageImportOperation?, error: Error) async {
		isImporting = false
		importTaskHandle = nil
		if let packageOperation { _ = finishPackageImport(packageOperation) }
		if let taskError = error as? ScanTaskError {
			packageImportMessage = taskError.localizedDescription
			appState.presentError(.taskRecoveryFailed(taskError.localizedDescription))
		} else {
			packageImportMessage = L10n.t("导入失败，已保存内容仍保留；可稍后重试。", "Import failed. Saved pages were kept; you can retry later.")
			appState.presentError(.importFailed)
		}
		await refreshPendingImports()
	}

	private func exportRecoveryProblem(_ task: ScanTaskCheckpoint, scan: Scan?) -> String? {
		guard let scan, !scan.isDeleted, scan.deletedAt == nil else {
			return L10n.t("原扫描件暂不可用，可以放弃本次导出任务。", "The original scan is unavailable. You can discard this export task.")
		}
		guard scan.scanCategory != .identity else {
			return L10n.t("原扫描件已改为证件，请从扫描件详情发起证件导出。", "The scan is now an identity document. Start a new identity export from its details.")
		}
		let revisions = Dictionary(scan.capturesArray.compactMap { page in page.id.map { ($0, page.contentRevision) } }, uniquingKeysWith: { first, _ in first })
		guard (try? taskStore.validateExportResume(task, liveContentRevisions: revisions)) != nil else {
			return L10n.t("原扫描页已变化或缺失，请从扫描件详情重新导出。", "An original page changed or is missing. Start a new export from the scan details.")
		}
		return nil
	}

	private func discardImport(_ task: ScanTaskCheckpoint) {
		importTaskToDiscard = nil
		guard !isImporting, !ScanTaskStore.isLive(task.id) else { return }
		do {
			try taskStore.remove(id: task.id)
			if recoverySelection.active?.taskID == task.id { recoverySelection.cancel() }
			if partialImportTask?.id == task.id { partialImportTask = nil }
			pendingImportTasks.removeAll { $0.id == task.id }
		} catch {
			appState.presentError(.taskRecoveryFailed(L10n.t("没能放弃导入任务，请稍后重试。", "The import task could not be discarded. Try again later.")))
		}
	}

	private func discardOCR(_ request: ScanOCRDiscardRequest) {
		ocrTaskToDiscard = nil
		do {
			guard !isImporting else { throw ScanTaskError.invalidCheckpoint }
			try request.discard(in: scans, store: taskStore, queue: .shared)
			pendingRefreshID = UUID()
			pendingImportTasks.removeAll { $0.id == request.task.id }
		} catch ScanTaskError.pendingImportOCR {
			appState.presentError(.taskRecoveryFailed(ScanTaskError.pendingImportOCR.localizedDescription))
		} catch {
			appState.presentError(.taskRecoveryFailed(L10n.t("识别任务已变化或暂时无法清除，请稍后再试。", "The recognition task changed or couldn’t be cleared. Try again later.")))
			Task { await refreshPendingImports() }
		}
	}

	private func discardExport(_ task: ScanTaskCheckpoint) {
		exportTaskToDiscard = nil
		do {
			try taskStore.remove(id: task.id)
			if appState.pendingExportTask?.id == task.id { appState.pendingExportTask = nil }
			pendingImportTasks.removeAll { $0.id == task.id }
		} catch {
			appState.presentError(.taskRecoveryFailed(L10n.t("没能放弃导出任务，请稍后重试。", "The export task could not be discarded. Try again later.")))
		}
	}

	private func refreshPendingImports() async {
		let request = UUID()
		pendingRefreshID = request
		let store = taskStore
		let (pending, quarantined) = await Task.detached(priority: .utility) {
			(Result { try store.loadPending() }, (try? store.quarantinedTaskIDs()) ?? [])
		}.value
		guard pendingRefreshID == request else { return }
		quarantinedTaskIDs = quarantined
		do {
			pendingImportTasks = try pending.get()
			sourceCheckRevision = request
			if !pendingImportTasks.contains(where: { $0.kind == .importFiles && $0.id == selectedPendingImportTaskID }) {
				selectedPendingImportTaskID = pendingImportChoices.first?.id
			}
		}
		catch {
			pendingImportTasks = []
			selectedPendingImportTaskID = nil
			appState.presentError(.taskRecoveryFailed(error.localizedDescription))
		}
	}

	private func discardQuarantinedTasks(_ ids: Set<UUID>) {
		do { try taskStore.discardQuarantinedTasks(ids) }
		catch { appState.presentError(.taskRecoveryFailed(error.localizedDescription)) }
		Task { await refreshPendingImports() }
	}
}

private struct ScanBulkArchiveSheet: View {
	@Environment(\.dismiss) private var dismiss
	@FetchRequest(librarySort: [NSSortDescriptor(key: "pinned", ascending: false), NSSortDescriptor(key: "createdAt", ascending: true), NSSortDescriptor(key: "id", ascending: true)]) private var folders: FetchedResults<ScanFolder>
	let scans: [Scan]
	let apply: (ScanBulkFolderChange, String?) throws -> Void
	@State private var removesFolder = false
	@State private var selectedFolderID: NSManagedObjectID?
	@State private var tag = ""
	@State private var message: String?

	private var hasChange: Bool {
		removesFolder || selectedFolderID != nil || !tag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
	}

	private var optionalTag: String? {
		let value = tag.trimmingCharacters(in: .whitespacesAndNewlines)
		return value.isEmpty ? nil : value
	}

	var body: some View {
		NavigationView {
			Form {
				Section(L10n.t("已选择", "Selected")) {
					Text(L10n.t("将整理 \(scans.count) 份当前筛选结果中的扫描件。", "This will organize \(L10n.count(scans.count, "scan")) in the current results."))
				}
				Section(L10n.t("资料夹", "Folder")) {
					Text(L10n.t("未选择时会保留原资料夹。", "Without a selection, each scan keeps its current folder."))
						.font(.caption).foregroundColor(ScanTheme.muted)
					Toggle(L10n.t("移出资料夹", "Remove from folder"), isOn: $removesFolder)
						.onChange(of: removesFolder) { if $0 { selectedFolderID = nil } }
					ForEach(folders, id: \.objectID) { folder in
						Button {
							selectedFolderID = folder.objectID
							removesFolder = false
						} label: {
							HStack {
								Text(folder.name ?? L10n.t("未命名", "Untitled"))
								Spacer()
								if selectedFolderID == folder.objectID { Image(systemName: "checkmark") }
							}
						}
						.accessibilityIdentifier("library.bulk.folder.\(folder.id?.uuidString.lowercased() ?? "missing")")
					}
				}
				Section(L10n.t("添加标签", "Add tag")) {
					TextField(L10n.t("逗号分隔标签", "Comma-separated tags"), text: $tag)
						.textInputAutocapitalization(.never)
						.accessibilityIdentifier("library.bulk.tag")
					Text(L10n.t("会保留已有标签。", "Existing tags are kept."))
						.font(.caption).foregroundColor(ScanTheme.muted)
				}
			}
			.navigationTitle(L10n.t("批量整理", "Batch organize"))
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .cancellationAction) {
					Button(L10n.t("取消", "Cancel")) { dismiss() }
				}
				ToolbarItem(placement: .confirmationAction) {
					Button(L10n.t("应用", "Apply")) {
						do {
							let change = try ScanBulkFolderChange.resolve(selectedFolderID: selectedFolderID, removesFolder: removesFolder, folders: folders)
							try apply(change, optionalTag)
							dismiss()
						} catch {
							message = L10n.t("扫描件、资料夹或验证状态已变化，未保存任何更改。", "Scans, folder, or access changed. No changes were saved.")
						}
					}
					.disabled(!hasChange)
					.accessibilityIdentifier("library.bulk.apply")
				}
			}
		}
		.alert(L10n.t("批量整理未完成", "Batch organize was not completed"), isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
			Button(L10n.t("好", "OK")) { message = nil }
		} message: { Text(message ?? "") }
	}
}

/// 列表卡片必须以 @ObservedObject 观察这份扫描件本身。
/// 之前是普通函数返回视图，改完标题回到列表时不会重画，还显示旧名字。
struct ScanRowCard: View {
	@ObservedObject var scan: Scan
	@ObservedObject private var settings = SettingsStore.shared
	var searchText: String
	
	var body: some View {
		VStack(alignment: .leading, spacing: 12) {
			thumbnails
			HStack(alignment: .firstTextBaseline, spacing: 8) {
				if scan.locked {
					Image(systemName: "lock.fill").foregroundColor(ScanTheme.muted).font(.system(size: 13))
				}
				if scan.fave {
					Image(systemName: "star.fill").foregroundColor(ScanTheme.gold).font(.system(size: 13))
				}
				if scan.pinned {
					Image(systemName: "pin.fill").foregroundColor(ScanTheme.gold).font(.system(size: 13))
				}
				Text(scan.libraryTitle)
					.font(.system(size: 17, weight: .semibold))
					.foregroundColor(ScanTheme.ink)
					.lineLimit(1)
				Spacer(minLength: 8)
				Text(L10n.t("\(scan.capturesArray.count) 页", L10n.count(scan.capturesArray.count, "page")))
					.accessibilityIdentifier("scan.pageCount")
					.font(.system(size: 13, weight: .medium))
					.foregroundColor(ScanTheme.muted)
			}
			HStack(spacing: 8) {
				Text(scan.scanCategory.title)
				if let timestamp = scan.timestamp {
					Text(ScanDateFormat.label(timestamp))
				}
			}
			.font(.system(size: 13))
			.foregroundColor(ScanTheme.muted)
			
			if let hit = scan.searchHit(for: searchText) {
				Text(hit)
					.font(.system(size: 13))
					.foregroundColor(ScanTheme.ink)
					.lineLimit(2)
			}
		}
		.padding(14)
		.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
	}
	
	@ViewBuilder
	var thumbnails: some View {
		if scan.locked {
			HStack(spacing: 8) {
				ZStack {
					ScanCardThumb(image: nil)
					Image(systemName: "lock.fill")
						.font(.system(size: 16, weight: .semibold))
						.foregroundColor(ScanTheme.muted)
				}
				.accessibilityLabel(L10n.t("已锁定，预览已隐藏", "Locked, preview hidden"))
				Spacer(minLength: 0)
			}
		} else {
			let pages = scan.capturesArray
			let extras = max(0, pages.count - 3)
			HStack(spacing: 8) {
				ForEach(Array(pages.prefix(3)), id: \.objectID) { capture in
					ScanCardThumb(image: capture.thumbnail)
				}
				if extras > 0 {
					ZStack {
						ScanCardThumb(image: nil)
						Text("+\(extras)").font(.system(size: 15, weight: .semibold)).foregroundColor(ScanTheme.ink)
					}
				}
				Spacer(minLength: 0)
			}
		}
	}
}

struct ScanCardThumb: View {
	var image: UIImage?
	var highlightRect: CGRect?
	var highlightTurns: Int16 = 0
	
	var body: some View {
		GeometryReader { geometry in
			ZStack(alignment: .topLeading) {
				RoundedRectangle(cornerRadius: 8, style: .continuous).fill(ScanTheme.canvas)
				if let image {
					Image(uiImage: image).resizable().scaledToFill()
						.frame(width: geometry.size.width, height: geometry.size.height)
						.clipped()
				} else {
					Image(systemName: "doc").font(.system(size: 16)).foregroundColor(ScanTheme.muted)
						.frame(maxWidth: .infinity, maxHeight: .infinity)
				}
				if let highlightRect, let cgImage = image?.cgImage {
					let rect = ScanPageGeometry.aspectFillRect(
						highlightRect,
						sourceSize: CGSize(width: cgImage.width, height: cgImage.height),
						clockwiseQuarterTurns: highlightTurns,
						containerSize: geometry.size
					)
					RoundedRectangle(cornerRadius: 2)
						.fill(ScanTheme.gold.opacity(0.48))
						.frame(width: rect.width, height: rect.height)
						.position(x: rect.midX, y: rect.midY)
				}
			}
		}
		.frame(width: 64, height: 84)
		.clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
	}
}
