#if !WIDGET
import CoreData
import CoreTransferable
import CryptoKit
import Darwin
import Foundation
import ImageIO
import PDFKit
import UIKit
import UniformTypeIdentifiers

enum ScanTaskKind: String, Codable { case ocr, importFiles, export }
enum ScanTaskState: String, Codable { case pending, running, paused, failed, completed }

extension Notification.Name {
	static let scanTaskDidChange = Notification.Name("ScanTask.didChange")
	static let scanTaskDidQuarantineCorruptCheckpoint = Notification.Name("ScanTask.didQuarantineCorruptCheckpoint")
}

struct ScanImportSource: Codable, Equatable, Sendable {
	var id: UUID
	var relativePath: String
	var nextPage: Int
	var sha256: String
	var byteCount: Int64
	var selectionIndex: Int
	var pageCount: Int?
	var skippedPages: [Int] = []
}

struct ScanRecoverySelection: Equatable {
	enum Target: Equatable { case source(UUID), selection(Int) }
	let id: UUID
	let taskID: UUID
	let target: Target

	init(taskID: UUID, target: Target) {
		id = UUID()
		self.taskID = taskID
		self.target = target
	}
}

struct ScanRecoverySelectionState {
	private(set) var active: ScanRecoverySelection?
	private var acceptedID: UUID?

	mutating func begin(taskID: UUID, target: ScanRecoverySelection.Target) -> ScanRecoverySelection {
		let selection = ScanRecoverySelection(taskID: taskID, target: target)
		active = selection
		acceptedID = nil
		return selection
	}

	func accepts(_ id: UUID) -> Bool { active?.id == id }

	mutating func accept(_ id: UUID) -> Bool {
		guard accepts(id) else { return false }
		acceptedID = id
		return true
	}

	mutating func dismiss(_ id: UUID, selectionAvailable: Bool) {
		guard accepts(id) else { return }
		if selectionAvailable { acceptedID = id }
		else if acceptedID != id { _ = finish(id) }
	}

	@discardableResult
	mutating func finish(_ id: UUID) -> Bool {
		guard accepts(id) else { return false }
		active = nil
		acceptedID = nil
		return true
	}

	mutating func cancel() { active = nil; acceptedID = nil }
}

struct ScanOCRCommitIntent: Codable, Equatable {
	let pageID: UUID
	let expectedContentRevision: Int32
	let expectedImageRevision: Int32
	let resultDigest: String
	var commitID: UUID? = nil
}

struct ScanTaskCheckpoint: Codable, Equatable {
	var formatVersion = 1
	var id: UUID
	var kind: ScanTaskKind
	var orderedPageReferences: [ScanPageReference] = []
	var completedPageIDs: Set<UUID> = []
	var sources: [ScanImportSource] = []
	var destinationScanID: UUID?
	var requiresExistingDestination = false
	var firstPageCommitInFlight = false
	var preset: ScanExportPreset?
	var state: ScanTaskState = .pending
	var category: String = ScanCategory.office.rawValue
	var operationID: UUID?
	var packageItemID: UUID?
	var requestedSourceCount = 0
	var acquisitionIncomplete = false
	var missingAcquisitionCount = 0
	var missingSelectionIndices: [Int]? = []
	var skippedAcquisitionIndices: [Int]? = []
	var skippedSourceIndices: [Int]? = []
	var acquisitionKind: String?
	var expectedContentRevisions: [UUID: Int32] = [:]
	var expectedImageRevisions: [UUID: Int32]? = [:]
	var pendingOCRCommit: ScanOCRCommitIntent?
	var requiresFreshOCRConfirmation: Bool? = false
	var retryEmptyOCRResults: Bool?
	var limitPerPDF = 40

	func finishedReading(_ source: ScanImportSource) -> Bool {
		if skippedSourceIndices?.contains(source.selectionIndex) == true { return true }
		guard let count = source.pageCount, count > 0 else { return false }
		return source.nextPage == min(count, source.relativePath.lowercased().hasSuffix(".pdf") ? limitPerPDF : 1)
	}

	func canContinueImportFromHome(destinationExists: Bool) -> Bool {
		let committedPageExists = !orderedPageReferences.isEmpty || !completedPageIDs.isEmpty
		let destinationRequiredForRecovery = requiresExistingDestination || firstPageCommitInFlight || committedPageExists
		return !destinationRequiredForRecovery || destinationExists
	}

	init(id: UUID = UUID(), kind: ScanTaskKind, destinationScanID: UUID? = nil, category: ScanCategory = .office, operationID: UUID? = nil, packageItemID: UUID? = nil, requestedSourceCount: Int = 0) {
		self.id = id
		self.kind = kind
		self.destinationScanID = destinationScanID
		self.category = category.rawValue
		self.operationID = operationID
		self.packageItemID = packageItemID
		self.requestedSourceCount = requestedSourceCount
	}
}

struct ScanOCRRecoveryIntent {
	let id = UUID()
	let scanObjectID: NSManagedObjectID
	let pageObjectID: NSManagedObjectID
	let reference: ScanPageReference
	let taskID: UUID
	private let contentRevision: Int32
	private let imageRevision: Int32?
	private let completedPageIDs: Set<UUID>
	private let pendingCommit: ScanOCRCommitIntent?

	init?(scan: Scan, checkpoint: ScanTaskCheckpoint) {
		guard let reference = checkpoint.orderedPageReferences.first, scan.id == reference.scanID,
			  let page = scan.capturesArray.first(where: { $0.id == reference.pageID }),
			  let contentRevision = checkpoint.expectedContentRevisions[reference.pageID] else { return nil }
		self.reference = reference
		scanObjectID = scan.objectID
		pageObjectID = page.objectID
		taskID = checkpoint.id
		self.contentRevision = contentRevision
		imageRevision = checkpoint.expectedImageRevisions?[reference.pageID]
		completedPageIDs = checkpoint.completedPageIDs
		pendingCommit = checkpoint.pendingOCRCommit
		guard matches(checkpoint) else { return nil }
	}

	func matches(_ scan: Scan) -> Bool {
		scan.objectID == scanObjectID && scan.id == reference.scanID && !scan.isDeleted && scan.deletedAt == nil
	}

	func matches(_ page: ScanCapture, of scan: Scan) -> Bool {
		matches(scan) && !page.isDeleted && page.deletedAt == nil && page.parent?.objectID == scanObjectID
			&& page.objectID == pageObjectID && page.id == reference.pageID
	}

	func matches(_ checkpoint: ScanTaskCheckpoint) -> Bool {
		checkpoint.id == taskID && checkpoint.kind == .ocr && checkpoint.destinationScanID == reference.scanID
			&& checkpoint.requiresFreshOCRConfirmation == true && checkpoint.orderedPageReferences == [reference]
			&& checkpoint.state != .running && checkpoint.state != .completed
			&& checkpoint.expectedContentRevisions[reference.pageID] == contentRevision
			&& checkpoint.expectedImageRevisions?[reference.pageID] == imageRevision
			&& checkpoint.completedPageIDs == completedPageIDs && checkpoint.pendingOCRCommit == pendingCommit
	}
}

enum ScanTaskError: LocalizedError {
	case invalidCheckpoint, invalidPath, missingSource, changedSource, unsupportedSource, lockedPDF, sourceTooLarge, tooManySources, taskStorageLimit, rootStorageLimit, insufficientDiskSpace, missingDestination, destinationRecoveryUncertain, editedPage, duplicatePage, notDurableStore, acquisitionIncomplete
	case pendingImportOCR

	var isStorageLimit: Bool {
		switch self {
		case .sourceTooLarge, .tooManySources, .taskStorageLimit, .rootStorageLimit, .insufficientDiskSpace: return true
		default: return false
		}
	}

	var stopsAcquisitionAfterLimitFailure: Bool {
		switch self {
		case .sourceTooLarge: return false
		default: return true
		}
	}

	var errorDescription: String? {
		switch self {
		case .invalidCheckpoint: return L10n.t("任务检查点无效或版本不受支持。", "The task checkpoint is invalid or uses an unsupported version.")
		case .invalidPath: return L10n.t("任务来源路径不在受保护目录内。", "The task source path is outside its protected directory.")
		case .missingSource: return L10n.t("任务来源文件缺失，请重新选择。", "A task source is missing. Select it again to continue.")
		case .changedSource: return L10n.t("任务来源内容已变化，请重新选择相同文件后再继续。", "The task source has changed. Select the same original file to continue.")
		case .unsupportedSource: return L10n.t("无法读取该任务来源。", "This task source could not be read.")
		case .lockedPDF: return L10n.t("这份 PDF 有密码保护，无法导入。请先去掉密码，再重新导入。", "This PDF is password-protected and can’t be imported. Remove the password, then import it again.")
		case .sourceTooLarge: return L10n.t("单个来源不能超过 128 MB，请先压缩或拆分文件。", "Each source must be at most 128 MB. Compress or split the file first.")
		case .tooManySources: return L10n.t("一次最多导入 100 个来源；请分批选择。", "Select at most 100 sources per import.")
		case .taskStorageLimit: return L10n.t("此导入暂存最多 512 MiB；已有来源和扫描页已保留，请分批继续。", "One import can stage at most 512 MiB. Existing sources and saved pages were kept; continue in smaller batches.")
		case .rootStorageLimit: return L10n.t("任务暂存已达 1 GiB。请在首页清理已隔离的暂存文件，或完成待恢复任务。", "Task storage has reached 1 GiB. Clear quarantined files or finish pending tasks from the library.")
		case .insufficientDiskSpace: return L10n.t("可用空间不足，未继续暂存来源；已有来源和扫描页已保留。", "There is not enough free space to stage this source. Existing sources and saved pages were kept.")
		case .missingDestination: return L10n.t("目标扫描件已不存在，未恢复已删除内容。", "The destination scan no longer exists. Deleted content was not restored.")
		case .destinationRecoveryUncertain: return L10n.t("首张页面的保存结果无法确认，任务不会自动重建旧扫描件。请从原始来源新建一次导入。", "The first-page save outcome is uncertain, so this task will not recreate the old scan. Start a new import from the original sources.")
		case .editedPage: return L10n.t("任务中的页面已被编辑或删除，未覆盖现有内容。", "A task page was edited or deleted. Existing content was not overwritten.")
		case .duplicatePage: return L10n.t("发现重复的扫描件或页面标识，已暂停以保护扫描件。", "A duplicate scan or page identifier was found. The task paused to protect the scan.")
		case .notDurableStore: return L10n.t("本机资料库当前无法持久保存。", "The local library cannot currently save changes durably.")
		case .acquisitionIncomplete: return L10n.t("部分来源尚未获取，请重新选择缺少的项目。", "Some sources were not acquired. Select the missing items again to continue.")
		case .pendingImportOCR: return L10n.t("这条识别记录用于核对未完成的导入。请先恢复对应导入，或确认放弃该导入后再清除识别任务。", "An unfinished import needs this recognition record. Resume or discard that import before clearing this task.")
		}
	}
}

struct ScanTaskStorageLimits {
	let maximumSourceCount: Int
	let maximumSourceBytes: Int64
	let maximumTaskBytes: Int64
	let maximumRootBytes: Int64
	let minimumFreeBytes: Int64

	static let standard = ScanTaskStorageLimits(
		maximumSourceCount: 100,
		maximumSourceBytes: 128 * 1024 * 1024,
		maximumTaskBytes: 512 * 1024 * 1024,
		maximumRootBytes: 1024 * 1024 * 1024,
		minimumFreeBytes: 256 * 1024 * 1024
	)

	#if DEBUG
	static let testDefaults = ScanTaskStorageLimits(maximumSourceCount: 100, maximumSourceBytes: 128, maximumTaskBytes: 64 * 1024, maximumRootBytes: 128 * 1024, minimumFreeBytes: 0)
	#endif
}

final class ScanTaskStore: @unchecked Sendable {
	static var defaultRootURL: URL {
		#if DEBUG && targetEnvironment(simulator)
		return rootURL(for: ScannerUITestLaunch.configuration)
		#else
		let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
		return support.appendingPathComponent("ImportTasks", isDirectory: true)
		#endif
	}

	#if DEBUG && targetEnvironment(simulator)
	static func rootURL(for configuration: ScannerUITestLaunch.Configuration) -> URL {
		switch configuration {
		case .standard:
			let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
			return support.appendingPathComponent("ImportTasks", isDirectory: true)
		case .test(let run):
			return run.taskRootURL
		case .invalid:
			return FileManager.default.temporaryDirectory
				.appendingPathComponent("com.yunxin.scanner.invalid-ui-test", isDirectory: true)
				.appendingPathComponent("ImportTasks", isDirectory: true)
		}
	}
	#endif

	let rootURL: URL
	private let fileManager: FileManager
	private let storageLimits: ScanTaskStorageLimits
	// ponytail: one process-wide lock keeps staging and recovery atomic across store instances;
	// use per-root locks only if independent import roots need concurrent writes.
	private static let storageLock = NSRecursiveLock()
	private static let liveLock = NSLock()
	private static let quarantinePrefix = ".corrupt-"
	private var lock: NSRecursiveLock { Self.storageLock }
	private static var liveTaskIDs = Set<UUID>()
	static let maximumSourceBytes = 128 * 1024 * 1024
	#if DEBUG
	var beforeSaveForTesting: (() throws -> Void)?
	#endif

	#if DEBUG
	init(rootURL: URL = ScanTaskStore.defaultRootURL, fileManager: FileManager = .default, testingLimits: ScanTaskStorageLimits? = nil) {
		self.rootURL = rootURL.standardizedFileURL
		self.fileManager = fileManager
		self.storageLimits = testingLimits ?? .standard
	}
	#else
	init(rootURL: URL = ScanTaskStore.defaultRootURL, fileManager: FileManager = .default) {
		self.rootURL = rootURL.standardizedFileURL
		self.fileManager = fileManager
		self.storageLimits = .standard
	}
	#endif

	func createImport(category: ScanCategory = .office, operationID: UUID? = nil, packageItemID: UUID? = nil, existingDestinationID: UUID? = nil, requestedSourceCount: Int, id: UUID = UUID()) throws -> ScanTaskCheckpoint {
		guard requestedSourceCount >= 0 else { throw ScanTaskError.invalidCheckpoint }
		guard requestedSourceCount <= storageLimits.maximumSourceCount else { throw ScanTaskError.tooManySources }
		var task = ScanTaskCheckpoint(id: id, kind: .importFiles, destinationScanID: existingDestinationID ?? UUID(), category: category, operationID: operationID, packageItemID: packageItemID, requestedSourceCount: requestedSourceCount)
		task.requiresExistingDestination = existingDestinationID != nil
		task.missingSelectionIndices = Array(0..<requestedSourceCount)
		task.missingAcquisitionCount = requestedSourceCount
		task.acquisitionIncomplete = requestedSourceCount > 0
		try save(task)
		return task
	}

	func save(_ checkpoint: ScanTaskCheckpoint) throws {
		try lock.withLock {
			let directory = taskDirectory(checkpoint.id)
			let directoryExists = try isOwnedDirectoryPresent(rootURL) && isOwnedDirectoryPresent(directory)
			try validate(checkpoint)
			let data = try JSONEncoder.taskEncoder.encode(checkpoint)
			guard let manifestByteCount = Int64(exactly: data.count) else { throw ScanTaskError.invalidCheckpoint }
			try ensureRoot()
			let usage = try stagingInventory()
			guard try !isOwnedDirectoryPresent(quarantineDirectory(checkpoint.id)) else { throw ScanTaskError.invalidCheckpoint }
			let manifest = directory.appendingPathComponent("manifest.json")
			let previousManifestBytes = try regularFileSizeIfPresent(manifest) ?? 0
			let taskBytes = usage.taskBytes[checkpoint.id] ?? 0
			guard previousManifestBytes <= taskBytes, previousManifestBytes <= usage.totalBytes else { throw ScanTaskError.invalidCheckpoint }
			let taskAfterSave = try Self.adding(taskBytes - previousManifestBytes, manifestByteCount, error: .taskStorageLimit)
			let rootAfterSave = try Self.adding(usage.totalBytes - previousManifestBytes, manifestByteCount, error: .rootStorageLimit)
			// Recovery can pause an existing task even if damaged files put the store over quota.
			// Permit only writes that do not increase storage until usage is back under the limit.
			let growsManifest = manifestByteCount > previousManifestBytes
			guard taskAfterSave <= storageLimits.maximumTaskBytes || !growsManifest else { throw ScanTaskError.taskStorageLimit }
			guard rootAfterSave <= storageLimits.maximumRootBytes || !growsManifest else { throw ScanTaskError.rootStorageLimit }
			if !directoryExists {
				try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
				try? fileManager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: directory.path)
			}
			do {
				#if DEBUG
				try beforeSaveForTesting?()
				#endif
				try data.write(to: manifest, options: .atomic)
			} catch {
				// Remove only an empty directory created by this save. Keep any surviving files.
				if !directoryExists {
					_ = removeEmptyDirectory(directory)
				}
				throw error
			}
		}
	}

	static func setLive(_ ids: Set<UUID>, _ live: Bool) {
		guard !ids.isEmpty else { return }
		storageLock.withLock {
			liveLock.withLock {
				if live { liveTaskIDs.formUnion(ids) } else { liveTaskIDs.subtract(ids) }
			}
		}
		NotificationCenter.default.post(name: .scanTaskDidChange, object: nil)
	}

	static func isLive(_ id: UUID) -> Bool {
		liveLock.withLock { liveTaskIDs.contains(id) }
	}

	func loadPending() throws -> [ScanTaskCheckpoint] {
		try lock.withLock {
			try ensureRoot()
			var result: [ScanTaskCheckpoint] = []
			for var checkpoint in try stagingInventory(includeCheckpoints: true).checkpoints {
				if checkpoint.state == .completed && checkpoint.packageItemID == nil {
					try remove(id: checkpoint.id)
					continue
				}
				// Older builds marked completion before associating the package item.
				// Keep those sources so a resume can finish that last operation.
				if (checkpoint.state == .running && !Self.isLive(checkpoint.id)) || checkpoint.state == .completed {
					checkpoint.state = .paused
					try save(checkpoint)
				}
				if checkpoint.kind == .importFiles { try removeOrphanedSources(in: checkpoint) }
				result.append(checkpoint)
			}
			return result.sorted { $0.id.uuidString < $1.id.uuidString }
		}
	}

	func quarantinedTaskIDs() throws -> Set<UUID> {
		try lock.withLock {
			guard try isOwnedDirectoryPresent(rootURL) else { return [] }
			let children = try childURLs(in: rootURL, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
			let ids = try children.compactMap { directory -> UUID? in
				let name = directory.lastPathComponent
				guard name.hasPrefix(Self.quarantinePrefix) else { return nil }
				let identifier = String(name.dropFirst(Self.quarantinePrefix.count))
				guard let id = UUID(uuidString: identifier), id.uuidString == identifier,
					try isOwnedDirectoryPresent(directory), (try? directoryByteCount(directory)) != nil else { return nil }
				return id
			}
			return Set(ids)
		}
	}

	func discardQuarantinedTasks(_ ids: Set<UUID>) throws {
		try lock.withLock {
			guard try isOwnedDirectoryPresent(rootURL) else { return }
			let directories = try ids.map(quarantineDirectory).filter { try isOwnedDirectoryPresent($0) }
			// Validate every requested directory before deleting any staged data.
			for directory in directories { _ = try directoryByteCount(directory) }
			for directory in directories { try fileManager.removeItem(at: directory) }
		}
	}

	func remove(id: UUID) throws {
		try lock.withLock {
			let directory = taskDirectory(id)
			if try isOwnedDirectoryPresent(rootURL), try isOwnedDirectoryPresent(directory) {
				if try readCheckpoint(in: directory, taskID: id).kind == .ocr {
					try fileManager.removeItem(at: directory.appendingPathComponent("manifest.json"))
					if !removeEmptyDirectory(directory) { try quarantine(directory, taskID: id) }
				} else {
					try fileManager.removeItem(at: directory)
				}
			}
			NotificationCenter.default.post(name: .scanTaskDidChange, object: id)
		}
	}

	private func removeEmptyDirectory(_ directory: URL) -> Bool {
		directory.withUnsafeFileSystemRepresentation { path in path.map { rmdir($0) == 0 } ?? false }
	}

	func checkpoint(id: UUID) throws -> ScanTaskCheckpoint {
		try lock.withLock {
			let directory = taskDirectory(id)
			guard try isOwnedDirectoryPresent(rootURL), try isOwnedDirectoryPresent(directory) else { throw ScanTaskError.invalidCheckpoint }
			return try readCheckpoint(in: directory, taskID: id)
		}
	}

	func discardOCRRecovery(_ intent: ScanOCRRecoveryIntent) throws {
		try lock.withLock {
			let current = try checkpoint(id: intent.taskID)
			guard intent.matches(current) else { throw ScanTaskError.invalidCheckpoint }
			try discardPendingOCR(current)
		}
	}

	func discardPendingOCR(_ expected: ScanTaskCheckpoint) throws {
		try lock.withLock {
			guard expected.kind == .ocr, expected.sources.isEmpty, expected.state != .running, expected.state != .completed,
				!Self.isLive(expected.id), try checkpoint(id: expected.id) == expected,
				try childURLs(in: taskDirectory(expected.id), includingPropertiesForKeys: []).allSatisfy({ $0.lastPathComponent == "manifest.json" }) else { throw ScanTaskError.invalidCheckpoint }
			if let pending = expected.pendingOCRCommit, pending.expectedContentRevision > 0,
				try stagingInventory(includeCheckpoints: true).checkpoints.contains(where: {
					$0.kind == .importFiles && $0.destinationScanID == expected.destinationScanID &&
						$0.expectedContentRevisions[pending.pageID] == pending.expectedContentRevision
				}) { throw ScanTaskError.pendingImportOCR }
			try remove(id: expected.id)
		}
	}

	func reconcileImportBeforeOCR(for page: ScanCapture) throws {
		try recordImportOCR(for: page, previousContentRevision: nil)
	}

	func recordImportOCR(for page: ScanCapture, previousContentRevision: Int32?) throws {
		guard let taskID = page.importTaskID, let sourceID = page.importSourceID, let pageID = page.id,
			let scanID = page.parent?.id, page.parent?.deletedAt == nil, page.deletedAt == nil, !page.isDeleted,
			page.imageRevision == 0, page.ocrRevision == 0, page.rotationQuarterTurns == 0,
			page.contentRevision > 0 else { return }
		let revision = page.contentRevision
		try lock.withLock {
			guard try isOwnedDirectoryPresent(rootURL), try isOwnedDirectoryPresent(taskDirectory(taskID)) else { return }
			var task = try checkpoint(id: taskID)
			let expected = task.expectedContentRevisions[pageID] ?? 0
			guard task.kind == .importFiles, task.destinationScanID == scanID, task.state != .completed,
				task.sources.contains(where: { $0.id == sourceID }), expected == revision - 1, !page.hasManualOCR else { return }
			if let previousContentRevision {
				guard expected == previousContentRevision else { return }
			} else {
				guard try confirmsImportOCR(for: page, expected: expected) else { return }
			}
			task.expectedContentRevisions[pageID] = revision
			try save(task)
		}
	}

	fileprivate func confirmsImportOCR(for page: ScanCapture, expected: Int32) throws -> Bool {
		guard expected < Int32.max, page.contentRevision == expected + 1 else { return false }
		if expected == 0 { return true }
		return try lock.withLock {
			try stagingInventory(includeCheckpoints: true).checkpoints.contains { task in
				guard task.kind == .ocr, task.state != .completed, task.sources.isEmpty, task.destinationScanID == page.parent?.id,
					let pending = task.pendingOCRCommit, pending.pageID == page.id, !task.completedPageIDs.contains(pending.pageID),
					pending.expectedContentRevision == expected else { return false }
				return OcrQueue.matchesCommittedOCR(pending, page: page)
			}
		}
	}

	func validateExportResume(_ checkpoint: ScanTaskCheckpoint, liveContentRevisions: [UUID: Int32]) throws {
		guard checkpoint.kind == .export,
			!checkpoint.orderedPageReferences.isEmpty,
			Set(checkpoint.expectedContentRevisions.keys) == Set(checkpoint.orderedPageReferences.map(\.pageID)) else { throw ScanTaskError.invalidCheckpoint }
		for reference in checkpoint.orderedPageReferences {
			guard let expected = checkpoint.expectedContentRevisions[reference.pageID],
				liveContentRevisions[reference.pageID] == expected else { throw ScanTaskError.editedPage }
		}
	}

	@discardableResult
	func stageData(_ data: Data, for taskID: UUID, selectionIndex: Int, fileExtension: String = "bin", pageCount: Int? = 1) throws -> ScanImportSource {
		guard let byteCount = Int64(exactly: data.count) else { throw ScanTaskError.sourceTooLarge }
		return try stage(for: taskID, selectionIndex: selectionIndex, fileExtension: fileExtension, pageCount: pageCount, expectedByteCount: byteCount, clearingMissingIndex: selectionIndex) { partialURL in
			try Self.writeSourceData(data, to: partialURL)
		}
	}

	@discardableResult
	func stageFile(_ sourceURL: URL, for taskID: UUID, selectionIndex: Int) throws -> ScanImportSource {
		let expectedByteCount = try Self.sourceSize(sourceURL, maximumBytes: storageLimits.maximumSourceBytes)
		return try stage(for: taskID, selectionIndex: selectionIndex, fileExtension: sourceURL.pathExtension.lowercased(), pageCount: nil, expectedByteCount: expectedByteCount, clearingMissingIndex: selectionIndex) { partialURL in
			try Self.copyBoundedSource(sourceURL, to: partialURL)
		}
	}

	func stageImage(_ image: UIImage, for taskID: UUID, selectionIndex: Int) throws -> ScanImportSource {
		guard let data = Self.orientationCorrectPNG(image) else { throw ScanTaskError.unsupportedSource }
		return try stageData(data, for: taskID, selectionIndex: selectionIndex, fileExtension: "png", pageCount: 1)
	}

	@discardableResult
	func stageRecoveredData(_ data: Data, for taskID: UUID, selectionIndex: Int) throws -> ScanImportSource {
		guard let byteCount = Int64(exactly: data.count) else { throw ScanTaskError.sourceTooLarge }
		let source = try stage(for: taskID, selectionIndex: selectionIndex, fileExtension: "bin", pageCount: 1, expectedByteCount: byteCount, clearingMissingIndex: selectionIndex) { partialURL in
			try Self.writeSourceData(data, to: partialURL)
		}
		NotificationCenter.default.post(name: .scanTaskDidChange, object: taskID)
		return source
	}

	func stageRecoveredImage(_ image: UIImage, for taskID: UUID, selectionIndex: Int) throws -> ScanImportSource {
		guard let data = Self.orientationCorrectPNG(image) else { throw ScanTaskError.unsupportedSource }
		return try stageRecoveredData(data, for: taskID, selectionIndex: selectionIndex)
	}

	@discardableResult
	func stageRecoveredFile(_ url: URL, for taskID: UUID, selectionIndex: Int) throws -> ScanImportSource {
		let expectedByteCount = try Self.sourceSize(url, maximumBytes: storageLimits.maximumSourceBytes)
		let source = try stage(for: taskID, selectionIndex: selectionIndex, fileExtension: url.pathExtension.lowercased(), pageCount: nil, expectedByteCount: expectedByteCount, clearingMissingIndex: selectionIndex) { partialURL in
			try Self.copyBoundedSource(url, to: partialURL)
		}
		NotificationCenter.default.post(name: .scanTaskDidChange, object: taskID)
		return source
	}

	func finishWithAvailableSources(_ taskID: UUID) throws {
		try update(taskID) { task in
			let missing = task.missingSelectionIndices ?? []
			guard !missing.isEmpty, !task.sources.isEmpty else { throw ScanTaskError.invalidCheckpoint }
			task.skippedAcquisitionIndices = Array(Set((task.skippedAcquisitionIndices ?? []) + missing)).sorted()
			task.missingSelectionIndices = []
			task.missingAcquisitionCount = task.skippedAcquisitionIndices?.count ?? 0
			task.acquisitionIncomplete = false
			task.state = .paused
		}
		NotificationCenter.default.post(name: .scanTaskDidChange, object: taskID)
	}

	func finishAcquisition(_ taskID: UUID) throws -> ScanTaskCheckpoint {
		try update(taskID) { task in
			let missing = task.missingSelectionIndices ?? []
			task.missingAcquisitionCount = missing.count + (task.skippedAcquisitionIndices ?? []).count
			task.acquisitionIncomplete = !missing.isEmpty
			task.state = missing.isEmpty ? .pending : .paused
		}
		NotificationCenter.default.post(name: .scanTaskDidChange, object: taskID)
		return try checkpoint(id: taskID)
	}

	func missingSources(in checkpoint: ScanTaskCheckpoint) -> [ScanImportSource] {
		checkpoint.sources.filter { source in
			guard !checkpoint.finishedReading(source) else { return false }
			do { _ = try sourceURL(for: source, taskID: checkpoint.id); return false }
			catch { return true }
		}
	}

	func replaceMissingSource(_ sourceID: UUID, in taskID: UUID, withData data: Data) throws {
		guard let byteCount = Int64(exactly: data.count), byteCount <= storageLimits.maximumSourceBytes else { throw ScanTaskError.sourceTooLarge }
		try replaceMissingSource(sourceID, in: taskID, expectedByteCount: byteCount) { url in try Self.writeSourceData(data, to: url) }
	}

	func replaceMissingSource(_ sourceID: UUID, in taskID: UUID, withFile sourceURL: URL) throws {
		let byteCount = try Self.sourceSize(sourceURL, maximumBytes: storageLimits.maximumSourceBytes)
		try replaceMissingSource(sourceID, in: taskID, expectedByteCount: byteCount) { url in try Self.copyBoundedSource(sourceURL, to: url) }
	}

	private func replaceMissingSource(_ sourceID: UUID, in taskID: UUID, expectedByteCount: Int64, write: (URL) throws -> Void) throws {
		try lock.withLock {
			let task = try checkpoint(id: taskID)
			guard task.kind == .importFiles, task.state != .completed, !Self.isLive(taskID),
				let source = task.sources.first(where: { $0.id == sourceID }), !task.finishedReading(source) else { throw ScanTaskError.invalidCheckpoint }
			guard (try? sourceURL(for: source, taskID: taskID)) == nil else { throw ScanTaskError.invalidCheckpoint }
			try requireStagingBudget(taskID: taskID, checkpoint: task, incomingBytes: expectedByteCount, replacingSource: source)
			let finalURL = taskDirectory(taskID).appendingPathComponent(source.relativePath)
			let temporaryURL = taskDirectory(taskID).appendingPathComponent(".\(UUID().uuidString).partial")
			defer { try? fileManager.removeItem(at: temporaryURL) }
			try write(temporaryURL)
			let size = try temporaryURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
			guard try isRegularFileWithoutSymlink(temporaryURL), try Self.sha256(temporaryURL) == source.sha256,
				Int64(size) == source.byteCount else { throw ScanTaskError.changedSource }
			if fileManager.fileExists(atPath: finalURL.path) {
				_ = try fileManager.replaceItemAt(finalURL, withItemAt: temporaryURL)
			} else {
				try fileManager.moveItem(at: temporaryURL, to: finalURL)
			}
		}
	}

	func sourceURL(for source: ScanImportSource, taskID: UUID) throws -> URL {
		try lock.withLock {
			guard isSingleFilename(source.relativePath),
				let checkpoint = try? checkpoint(id: taskID), checkpoint.sources.contains(where: { $0.id == source.id && $0.relativePath == source.relativePath }) else {
				throw ScanTaskError.invalidPath
			}
			return try sourceURLUnchecked(source, taskID: taskID)
		}
	}

	func update(_ id: UUID, _ body: (inout ScanTaskCheckpoint) throws -> Void) throws {
		try lock.withLock {
			var value = try checkpoint(id: id)
			try body(&value)
			try save(value)
		}
	}

	private func stage(for taskID: UUID, selectionIndex: Int, fileExtension: String, pageCount: Int?, expectedByteCount: Int64, clearingMissingIndex: Int? = nil, write: (URL) throws -> Void) throws -> ScanImportSource {
		try lock.withLock {
			guard selectionIndex >= 0, isSafeExtension(fileExtension) else { throw ScanTaskError.invalidCheckpoint }
			var task = try checkpoint(id: taskID)
			guard task.kind == .importFiles, task.state != .completed, task.state != .running,
				task.missingSelectionIndices?.contains(selectionIndex) == true, selectionIndex < task.requestedSourceCount,
				!task.sources.contains(where: { $0.selectionIndex == selectionIndex }),
				!(task.skippedAcquisitionIndices ?? []).contains(selectionIndex) else { throw ScanTaskError.invalidCheckpoint }
			guard task.sources.count < storageLimits.maximumSourceCount else { throw ScanTaskError.tooManySources }
			try requireStagingBudget(taskID: taskID, checkpoint: task, incomingBytes: expectedByteCount, replacingSource: nil)
			let sourceID = UUID()
			let directory = taskDirectory(taskID)
			guard try isOwnedDirectoryPresent(directory) else { throw ScanTaskError.invalidCheckpoint }
			let name = sourceID.uuidString + "." + (fileExtension.isEmpty ? "bin" : fileExtension)
			let finalURL = directory.appendingPathComponent(name)
			let partialURL = directory.appendingPathComponent(".\(sourceID.uuidString).partial")
			defer { try? fileManager.removeItem(at: partialURL) }
			do {
				try write(partialURL)
				guard try isRegularFileWithoutSymlink(partialURL) else { throw ScanTaskError.invalidPath }
				let size = try partialURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
				guard Int64(size) == expectedByteCount else { throw ScanTaskError.changedSource }
				let digest = try Self.sha256(partialURL)
				try fileManager.moveItem(at: partialURL, to: finalURL)
				let source = ScanImportSource(id: sourceID, relativePath: name, nextPage: 0, sha256: digest, byteCount: Int64(size), selectionIndex: selectionIndex, pageCount: pageCount)
				task.sources.append(source)
				task.sources.sort { $0.selectionIndex < $1.selectionIndex }
				let receivedIndex = clearingMissingIndex ?? selectionIndex
				task.missingSelectionIndices = (task.missingSelectionIndices ?? []).filter { $0 != receivedIndex }
				task.missingAcquisitionCount = task.missingSelectionIndices?.count ?? 0
				task.acquisitionIncomplete = !(task.missingSelectionIndices ?? []).isEmpty
				try save(task)
				return source
			} catch {
				try? fileManager.removeItem(at: finalURL)
				throw error
			}
		}
	}

	private func requireStagingBudget(taskID: UUID, checkpoint: ScanTaskCheckpoint, incomingBytes: Int64, replacingSource: ScanImportSource?) throws {
		guard incomingBytes >= 0, incomingBytes <= storageLimits.maximumSourceBytes else { throw ScanTaskError.sourceTooLarge }
		let usage = try stagingInventory()
		var currentTaskBytes = usage.taskBytes[taskID] ?? 0
		var currentRootBytes = usage.totalBytes
		if let replacingSource {
			guard let oldSource = checkpoint.sources.first(where: { $0.id == replacingSource.id }) else { throw ScanTaskError.invalidCheckpoint }
			let oldURL = taskDirectory(taskID).appendingPathComponent(oldSource.relativePath)
			let oldBytes = try regularFileSizeIfPresent(oldURL) ?? 0
			guard oldBytes <= currentTaskBytes, oldBytes <= currentRootBytes else { throw ScanTaskError.invalidCheckpoint }
			currentTaskBytes -= oldBytes
			currentRootBytes -= oldBytes
		}
		let (taskAfterWrite, taskOverflow) = currentTaskBytes.addingReportingOverflow(incomingBytes)
		guard !taskOverflow else { throw ScanTaskError.taskStorageLimit }
		guard taskAfterWrite <= storageLimits.maximumTaskBytes else { throw ScanTaskError.taskStorageLimit }
		let (rootAfterWrite, rootOverflow) = currentRootBytes.addingReportingOverflow(incomingBytes)
		guard !rootOverflow else { throw ScanTaskError.rootStorageLimit }
		guard rootAfterWrite <= storageLimits.maximumRootBytes else { throw ScanTaskError.rootStorageLimit }
		try Self.ensureAvailableSpace(at: rootURL, incomingBytes: incomingBytes, minimumFreeBytes: storageLimits.minimumFreeBytes)
	}

	private func stagingInventory(includeCheckpoints: Bool = false) throws -> (checkpoints: [ScanTaskCheckpoint], taskBytes: [UUID: Int64], totalBytes: Int64) {
		let children = try childURLs(in: rootURL, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
		var checkpoints: [ScanTaskCheckpoint] = []
		var taskBytes: [UUID: Int64] = [:]
		var totalBytes: Int64 = 0
		for directory in children {
			let name = directory.lastPathComponent
			let isQuarantined = name.hasPrefix(Self.quarantinePrefix)
			let identifier = isQuarantined ? String(name.dropFirst(Self.quarantinePrefix.count)) : name
			guard let id = UUID(uuidString: identifier), id.uuidString == identifier else { continue }
			do { guard try isOwnedDirectoryPresent(directory) else { continue } }
			catch ScanTaskError.invalidPath { continue }

			var checkpointError: ScanTaskError?
			var checkpoint: ScanTaskCheckpoint?
			if !isQuarantined {
				do {
					checkpoint = try readCheckpoint(in: directory, taskID: id)
				} catch let error as ScanTaskError where error == .invalidCheckpoint || error == .invalidPath {
					checkpointError = error
				}
			}

			let currentBytes: Int64
			do {
				currentBytes = try directoryByteCount(directory)
			} catch ScanTaskError.invalidPath {
				if isQuarantined { continue }
				do { try quarantine(directory, taskID: id) }
				catch {
					// Report the original checkpoint problem when an unsafe directory cannot be isolated.
					throw checkpointError ?? ScanTaskError.invalidPath
				}
				continue
			}
			if checkpointError != nil {
				try quarantine(directory, taskID: id)
			} else if !isQuarantined {
				taskBytes[id] = currentBytes
				if includeCheckpoints, let checkpoint { checkpoints.append(checkpoint) }
			}
			totalBytes = try Self.adding(totalBytes, currentBytes, error: .rootStorageLimit)
		}
		return (checkpoints, taskBytes, totalBytes)
	}

	private func directoryByteCount(_ directory: URL) throws -> Int64 {
		let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
		var total: Int64 = 0
		for file in try childURLs(in: directory, includingPropertiesForKeys: keys) {
			guard let size = try regularFileSizeIfPresent(file) else { throw ScanTaskError.invalidPath }
			total = try Self.adding(total, size, error: .rootStorageLimit)
		}
		return total
	}

	private func quarantine(_ directory: URL, taskID: UUID) throws {
		// The inventory verified the owned directory and its flat, regular-file entries.
		// Keep the checkpoint and sources together under the same protected root.
		let destination = quarantineDirectory(taskID)
		guard try !isOwnedDirectoryPresent(destination) else { throw ScanTaskError.invalidCheckpoint }
		try fileManager.moveItem(at: directory, to: destination)
		let root = rootURL
		Task { @MainActor in
			NotificationCenter.default.post(name: .scanTaskDidQuarantineCorruptCheckpoint, object: root)
		}
	}

	private func regularFileSizeIfPresent(_ url: URL) throws -> Int64? {
		guard let values = try resourceValuesIfPresent(at: url, forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) else { return nil }
		guard values.isSymbolicLink == false, values.isRegularFile == true, let size = values.fileSize, size >= 0,
			let byteCount = Int64(exactly: size) else { throw ScanTaskError.invalidPath }
		return byteCount
	}

	private static func sourceSize(_ url: URL, maximumBytes: Int64) throws -> Int64 {
		let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
		guard values.isRegularFile == true, let size = values.fileSize, size >= 0,
			let byteCount = Int64(exactly: size) else { throw ScanTaskError.unsupportedSource }
		guard byteCount <= maximumBytes else { throw ScanTaskError.sourceTooLarge }
		return byteCount
	}

	private static func adding(_ lhs: Int64, _ rhs: Int64, error: ScanTaskError) throws -> Int64 {
		let (result, overflow) = lhs.addingReportingOverflow(rhs)
		guard !overflow else { throw error }
		return result
	}

	private func validate(_ checkpoint: ScanTaskCheckpoint) throws {
		let missingIndices = checkpoint.missingSelectionIndices ?? []
		let skippedIndices = checkpoint.skippedAcquisitionIndices ?? []
		let skippedSources = checkpoint.skippedSourceIndices ?? []
		let acquiredIndices = Set(checkpoint.sources.map(\.selectionIndex))
		guard checkpoint.formatVersion == 1, checkpoint.limitPerPDF == 40,
			checkpoint.requestedSourceCount >= 0,
			!(checkpoint.requiresExistingDestination && checkpoint.firstPageCommitInFlight),
			Set(checkpoint.sources.map(\.id)).count == checkpoint.sources.count,
			Set(checkpoint.sources.map(\.selectionIndex)).count == checkpoint.sources.count,
			Set(missingIndices).count == missingIndices.count,
			missingIndices.allSatisfy({ $0 >= 0 && $0 < checkpoint.requestedSourceCount }),
			Set(missingIndices).isDisjoint(with: checkpoint.sources.map(\.selectionIndex)),
			Set(skippedIndices).count == skippedIndices.count,
			skippedIndices.allSatisfy({ $0 >= 0 && $0 < checkpoint.requestedSourceCount }),
			Set(skippedSources).count == skippedSources.count,
			Set(skippedSources).isSubset(of: acquiredIndices),
			Set(skippedIndices).isDisjoint(with: checkpoint.sources.map(\.selectionIndex)),
			Set(skippedIndices).isDisjoint(with: missingIndices),
			Set(missingIndices).union(Set(skippedIndices)).union(acquiredIndices).count == checkpoint.requestedSourceCount else { throw ScanTaskError.invalidCheckpoint }
		guard checkpoint.expectedContentRevisions.values.allSatisfy({ $0 >= 0 }),
			(checkpoint.expectedImageRevisions ?? [:]).values.allSatisfy({ $0 >= 0 }) else { throw ScanTaskError.invalidCheckpoint }
		if let pending = checkpoint.pendingOCRCommit {
			guard checkpoint.kind == .ocr,
				checkpoint.orderedPageReferences.contains(where: { $0.pageID == pending.pageID }),
				checkpoint.expectedContentRevisions[pending.pageID] == pending.expectedContentRevision,
				(checkpoint.expectedImageRevisions ?? [:])[pending.pageID] == pending.expectedImageRevision,
				pending.expectedContentRevision < Int32.max,
				pending.resultDigest.count == 64,
				pending.resultDigest.allSatisfy({ $0.isHexDigit }) else { throw ScanTaskError.invalidCheckpoint }
		}
		for source in checkpoint.sources {
			guard source.nextPage >= 0, source.selectionIndex >= 0, source.byteCount >= 0,
				source.byteCount <= storageLimits.maximumSourceBytes,
				source.pageCount.map({ source.nextPage <= $0 }) ?? true else { throw ScanTaskError.invalidCheckpoint }
			guard isSingleFilename(source.relativePath) else { throw ScanTaskError.invalidPath }
			let path = taskDirectory(checkpoint.id).appendingPathComponent(source.relativePath)
			// Metadata updates must remain possible when a source needs recovery.
			// Validate bytes only at source consumption, not on every page checkpoint.
			if let values = try resourceValuesIfPresent(at: path, forKeys: [.isSymbolicLinkKey, .isRegularFileKey]),
				values.isSymbolicLink != false || values.isRegularFile != true { throw ScanTaskError.invalidPath }
		}
		guard checkpoint.orderedPageReferences.allSatisfy({ $0.scanID == checkpoint.destinationScanID }) else { throw ScanTaskError.invalidCheckpoint }
	}

	private func readCheckpoint(in directory: URL, taskID: UUID) throws -> ScanTaskCheckpoint {
		let manifest = directory.appendingPathComponent("manifest.json")
		guard let size = try regularFileSizeIfPresent(manifest), size <= ScanTaskStorageLimits.standard.maximumTaskBytes else {
			throw ScanTaskError.invalidCheckpoint
		}

		let data = try Data(contentsOf: manifest, options: .mappedIfSafe)
		let checkpoint: ScanTaskCheckpoint
		do { checkpoint = try JSONDecoder().decode(ScanTaskCheckpoint.self, from: data) }
		catch is DecodingError { throw ScanTaskError.invalidCheckpoint }
		guard checkpoint.id == taskID else { throw ScanTaskError.invalidCheckpoint }
		try validate(checkpoint)
		return checkpoint
	}

	private func sourceURLUnchecked(_ source: ScanImportSource, taskID: UUID) throws -> URL {
		guard isSingleFilename(source.relativePath) else { throw ScanTaskError.invalidPath }
		let url = taskDirectory(taskID).appendingPathComponent(source.relativePath)
		guard let size = try regularFileSizeIfPresent(url) else { throw ScanTaskError.missingSource }
		guard size <= Self.maximumSourceBytes else { throw ScanTaskError.sourceTooLarge }
		guard size == source.byteCount, try Self.sha256(url) == source.sha256 else { throw ScanTaskError.changedSource }
		return url
	}

	private func removeOrphanedSources(in checkpoint: ScanTaskCheckpoint) throws {
		let directory = taskDirectory(checkpoint.id)
		let referenced = Set(checkpoint.sources.map(\.relativePath))
		for url in try childURLs(in: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) {
			let name = url.lastPathComponent
			guard name != "manifest.json", !referenced.contains(name) else { continue }
			let stem = url.deletingPathExtension().lastPathComponent
			let isPartial = url.pathExtension == "partial" && stem.first == "." && UUID(uuidString: String(stem.dropFirst())) != nil
			let isStagedSource = UUID(uuidString: stem) != nil && isSafeExtension(url.pathExtension)
			guard isPartial || isStagedSource else { continue }
			guard try isRegularFileWithoutSymlink(url) else { throw ScanTaskError.invalidPath }
			try fileManager.removeItem(at: url)
		}
	}

	private static func writeSourceData(_ data: Data, to url: URL) throws {
		guard data.count <= maximumSourceBytes else { throw ScanTaskError.sourceTooLarge }
		try data.write(to: url, options: .atomic)
	}

	static func copyBoundedSource(_ source: URL, to destination: URL) throws {
		let values = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
		guard values.isRegularFile == true else { throw ScanTaskError.unsupportedSource }
		guard let size = values.fileSize, size >= 0, size <= maximumSourceBytes else { throw ScanTaskError.sourceTooLarge }
		let input = try FileHandle(forReadingFrom: source)
		defer { try? input.close() }
		guard FileManager.default.createFile(atPath: destination.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
		let output = try FileHandle(forWritingTo: destination)
		defer { try? output.close() }
		var copied = 0
		while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty {
			try Task.checkCancellation()
			guard data.count <= maximumSourceBytes - copied else { throw ScanTaskError.sourceTooLarge }
			try output.write(contentsOf: data)
			copied += data.count
		}
	}

	static func ensureAvailableSpace(at root: URL, incomingBytes: Int64, minimumFreeBytes: Int64) throws {
		guard incomingBytes >= 0, minimumFreeBytes >= 0 else { throw ScanTaskError.invalidCheckpoint }
		let (requiredBytes, addOverflow) = incomingBytes.addingReportingOverflow(minimumFreeBytes)
		guard !addOverflow else { throw ScanTaskError.insufficientDiskSpace }
		let available = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
		guard let available, available >= requiredBytes else { throw ScanTaskError.insufficientDiskSpace }
	}

	private func ensureRoot() throws {
		if try !isOwnedDirectoryPresent(rootURL) {
			try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
		}
		guard try isOwnedDirectoryPresent(rootURL) else { throw ScanTaskError.invalidPath }
		var values = URLResourceValues()
		values.isExcludedFromBackup = true
		var mutableRoot = rootURL
		try? mutableRoot.setResourceValues(values)
		try? fileManager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: rootURL.path)
	}

	private func isOwnedDirectoryPresent(_ directory: URL) throws -> Bool {
		guard directory == rootURL || directory.deletingLastPathComponent() == rootURL else { throw ScanTaskError.invalidPath }
		guard let values = try resourceValuesIfPresent(at: directory, forKeys: [.isSymbolicLinkKey, .isDirectoryKey]) else { return false }
		guard values.isSymbolicLink == false, values.isDirectory == true else { throw ScanTaskError.invalidPath }
		return true
	}

	private func taskDirectory(_ id: UUID) -> URL { rootURL.appendingPathComponent(id.uuidString, isDirectory: true) }

	private func quarantineDirectory(_ id: UUID) -> URL { rootURL.appendingPathComponent(Self.quarantinePrefix + id.uuidString, isDirectory: true) }

	private func childURLs(in directory: URL, includingPropertiesForKeys keys: [URLResourceKey]) throws -> [URL] {
		// Enumeration resolves ancestor aliases such as /var; retain the owned parent spelling without resolving child symlinks.
		try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys).map {
			directory.appendingPathComponent($0.lastPathComponent, isDirectory: $0.hasDirectoryPath)
		}
	}

	private func resourceValuesIfPresent(at url: URL, forKeys keys: Set<URLResourceKey>) throws -> URLResourceValues? {
		do { return try url.resourceValues(forKeys: keys) }
		catch {
			let cocoaError = error as NSError
			guard cocoaError.domain == NSCocoaErrorDomain,
				[CocoaError.fileReadNoSuchFile.rawValue, CocoaError.fileNoSuchFile.rawValue].contains(cocoaError.code) else { throw error }
			return nil
		}
	}

	private func isSingleFilename(_ path: String) -> Bool {
		!path.isEmpty && !path.contains("/") && !path.contains("\\") && path != "." && path != ".." && URL(fileURLWithPath: path).lastPathComponent == path
	}

	private func isSafeExtension(_ ext: String) -> Bool {
		ext.isEmpty || (ext.utf8.count <= 12 && ext.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) })
	}

	private func isRegularFileWithoutSymlink(_ url: URL) throws -> Bool {
		var current = rootURL
		for component in url.pathComponents.dropFirst(rootURL.pathComponents.count) {
			current.appendPathComponent(component)
			let values = try current.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
			if values.isSymbolicLink == true { return false }
		}
		return try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
	}

	private static func sha256(_ url: URL) throws -> String {
		let handle = try FileHandle(forReadingFrom: url)
		defer { try? handle.close() }
		var hash = SHA256()
		while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
			try Task.checkCancellation()
			hash.update(data: chunk)
		}
		return hash.finalize().map { String(format: "%02x", $0) }.joined()
	}

	private static func orientationCorrectPNG(_ image: UIImage) -> Data? {
		let pixelSize: CGSize
		if let cg = image.cgImage {
			let swaps = [.left, .leftMirrored, .right, .rightMirrored].contains(image.imageOrientation)
			pixelSize = CGSize(width: swaps ? cg.height : cg.width, height: swaps ? cg.width : cg.height)
		} else {
			pixelSize = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
		}
		guard pixelSize.width.isFinite, pixelSize.height.isFinite, pixelSize.width > 0, pixelSize.height > 0 else { return nil }
		let scale = min(1, 2400 / max(pixelSize.width, pixelSize.height))
		let boundedSize = CGSize(width: max(1, (pixelSize.width * scale).rounded()), height: max(1, (pixelSize.height * scale).rounded()))
		let format = UIGraphicsImageRendererFormat()
		format.scale = 1
		format.opaque = false
		return UIGraphicsImageRenderer(size: boundedSize, format: format).image { _ in
			image.draw(in: CGRect(origin: .zero, size: boundedSize))
		}.pngData()
	}
}

final class ScanPhotoImportFile: Transferable, @unchecked Sendable {
	let fileURL: URL
	private let directoryURL: URL
	private let rootURL: URL

	fileprivate init(fileURL: URL, directoryURL: URL, rootURL: URL) {
		self.fileURL = fileURL
		self.directoryURL = directoryURL
		self.rootURL = rootURL.standardizedFileURL
	}

	static var transferRepresentation: some TransferRepresentation {
		FileRepresentation(importedContentType: .image) { received in
			try ScanPhotoImportTemporaryStorage.importFile(at: received.file)
		}
	}

	func cleanup() throws {
		try ScanPhotoImportTemporaryStorage.remove(directoryURL, root: rootURL)
	}

	deinit { try? cleanup() }
}

enum ScanPhotoImportTemporaryStorage {
	private static let lock = NSRecursiveLock()
	private static var preparedRoots: Set<String> = []

	static var root: URL {
		FileManager.default.temporaryDirectory.appendingPathComponent("YunxinScanner-PhotoImports", isDirectory: true)
	}

	static func prepare(root: URL = root) throws {
		try lock.withLock {
			let manager = FileManager.default
			let standardizedRoot = root.standardizedFileURL
			let key = standardizedRoot.path
			guard !preparedRoots.contains(key) else { return }
			try manager.createDirectory(at: standardizedRoot, withIntermediateDirectories: true)
			guard try isDirectoryWithoutSymlink(standardizedRoot) else { throw ScanTaskError.invalidPath }
			let children = try manager.contentsOfDirectory(at: standardizedRoot, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
			for child in children {
				guard let id = UUID(uuidString: child.lastPathComponent), id.uuidString == child.lastPathComponent else { continue }
				guard try isDirectoryWithoutSymlink(child) else { throw ScanTaskError.invalidPath }
				try manager.removeItem(at: child)
			}
			try? manager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: standardizedRoot.path)
			preparedRoots.insert(key)
		}
	}

	static func importFile(at source: URL, root: URL = root, minimumFreeBytes: Int64? = nil, limits: ScanTaskStorageLimits = .standard) throws -> ScanPhotoImportFile {
		try lock.withLock {
			try prepare(root: root)
			let values = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
			guard values.isRegularFile == true, let fileSize = values.fileSize, fileSize >= 0 else { throw ScanTaskError.unsupportedSource }
			guard Int64(fileSize) <= limits.maximumSourceBytes else { throw ScanTaskError.sourceTooLarge }
			let requiredFreeSpace = minimumFreeBytes ?? limits.minimumFreeBytes
			try ScanTaskStore.ensureAvailableSpace(at: root, incomingBytes: Int64(fileSize), minimumFreeBytes: requiredFreeSpace)

			let manager = FileManager.default
			let id = UUID()
			let directory = root.standardizedFileURL.appendingPathComponent(id.uuidString, isDirectory: true)
			try manager.createDirectory(at: directory, withIntermediateDirectories: false)
			guard try isDirectoryWithoutSymlink(directory) else { throw ScanTaskError.invalidPath }
			try? manager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: directory.path)
			let suffix = safeExtension(source.pathExtension)
			let destination = directory.appendingPathComponent("\(UUID().uuidString).\(suffix)")
			do {
				try ScanTaskStore.copyBoundedSource(source, to: destination)
				try Task.checkCancellation()
				return ScanPhotoImportFile(fileURL: destination, directoryURL: directory, rootURL: root)
			} catch {
				try? manager.removeItem(at: directory)
				throw error
			}
		}
	}

	fileprivate static func remove(_ directory: URL, root: URL = root) throws {
		try lock.withLock {
			let standardizedRoot = root.standardizedFileURL
			let standardizedDirectory = directory.standardizedFileURL
			guard standardizedDirectory.deletingLastPathComponent() == standardizedRoot,
				let id = UUID(uuidString: standardizedDirectory.lastPathComponent), id.uuidString == standardizedDirectory.lastPathComponent else {
				throw ScanTaskError.invalidPath
			}
			let manager = FileManager.default
			guard manager.fileExists(atPath: standardizedDirectory.path) else { return }
			guard try isDirectoryWithoutSymlink(standardizedRoot), try isDirectoryWithoutSymlink(standardizedDirectory) else { throw ScanTaskError.invalidPath }
			try manager.removeItem(at: standardizedDirectory)
		}
	}

	private static func isDirectoryWithoutSymlink(_ url: URL) throws -> Bool {
		let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
		return values.isDirectory == true && values.isSymbolicLink != true
	}

	private static func safeExtension(_ value: String) -> String {
		let extensionValue = value.lowercased()
		guard !extensionValue.isEmpty, extensionValue.utf8.count <= 12,
			extensionValue.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) else { return "img" }
		return extensionValue
	}
}

struct ScanTaskRunResult {
	let scanID: UUID?
	let grant: ScanAccessGrant?
	let requiresExistingDestination: Bool
	let importedPages: Int
	let droppedPages: Int
	let droppedSources: Int
	let skippedOverLimit: Int
	let missingAcquisitionCount: Int
	let packageAssociationSucceeded: Bool?
}

private struct ScanTaskCommittedPage {
	let id: UUID
	let contentRevision: Int32
}

@MainActor
extension ScanImport {
	private static var runningTaskIDs: Set<UUID> = []
	#if DEBUG
	static var beforeCommitForTesting: (() -> Void)?
	#endif

	static func runTask(
		id: UUID,
		store: ScanTaskStore,
		context: NSManagedObjectContext,
		access: ScanAccessSession,
		initialGrant: ScanAccessGrant? = nil,
		progress: @escaping (Int, Int?, Int) -> Void
	) async throws -> ScanTaskRunResult {
		guard !runningTaskIDs.contains(id) else { throw CancellationError() }
		runningTaskIDs.insert(id)
		ScanTaskStore.setLive([id], true)
		defer {
			runningTaskIDs.remove(id)
			ScanTaskStore.setLive([id], false)
		}
		guard PersistenceController.canDurablySave(context) else { throw ScanTaskError.notDurableStore }
		var checkpoint = try store.checkpoint(id: id)
		guard checkpoint.kind == .importFiles,
			let destinationScanID = checkpoint.destinationScanID,
			let category = ScanCategory(rawValue: checkpoint.category) else { throw ScanTaskError.invalidCheckpoint }
		try await access.authorizeLibrary(reason: L10n.t("继续导入扫描件", "Continue importing scans"))
		var targetScan = try findScan(destinationScanID, in: context)
		if targetScan != nil && !checkpoint.requiresExistingDestination && !checkpoint.firstPageCommitInFlight && checkpoint.orderedPageReferences.isEmpty {
			throw ScanTaskError.duplicatePage
		}
		if targetScan == nil && checkpoint.firstPageCommitInFlight { throw ScanTaskError.destinationRecoveryUncertain }
		if targetScan == nil && (checkpoint.requiresExistingDestination || !checkpoint.orderedPageReferences.isEmpty || !checkpoint.completedPageIDs.isEmpty) {
			throw ScanTaskError.missingDestination
		}
		var grant: ScanAccessGrant?
		if let targetScan {
			if let initialGrant {
				try access.validate(initialGrant, scans: [targetScan])
				grant = initialGrant
			} else {
				grant = try await access.authorize(scans: [targetScan], reason: L10n.t("继续导入扫描件", "Continue importing scans"))
			}
		}

		try Task.checkCancellation()
		let verification = try ScanExportService.verificationContext(for: context)
		if let targetScan {
			guard let saved = try findScan(destinationScanID, in: verification), saved.objectID == targetScan.objectID,
				let grant else { throw ScanTaskError.missingDestination }
			try access.validate(grant, scans: [saved])
		}
		try store.update(id) { task in
			guard task.kind == .importFiles, task.destinationScanID == destinationScanID, task.category == checkpoint.category,
				task.requiresExistingDestination == checkpoint.requiresExistingDestination else { throw ScanTaskError.invalidCheckpoint }
			try reconcile(&task, store: store, context: context, destinationScanID: destinationScanID)
			if targetScan != nil {
				try reconcile(&task, store: store, context: verification, destinationScanID: destinationScanID)
			}
			checkpoint = task
		}
		if !(checkpoint.missingSelectionIndices ?? []).isEmpty {
			try store.update(id) { $0.state = .paused }
			throw ScanTaskError.acquisitionIncomplete
		}
		try store.update(id) { $0.state = .running }
		var importedCount = checkpoint.orderedPageReferences.count
		var droppedCount = checkpoint.sources.reduce(0) { $0 + $1.skippedPages.count }
		var skippedOverLimit = 0
		var totalCount = 0
		var droppedSourceIndices = Set(checkpoint.skippedSourceIndices ?? [])
		var lockedSources = 0
		for source in checkpoint.sources {
			if droppedSourceIndices.contains(source.selectionIndex) {
				totalCount += 1
				continue
			}
			if checkpoint.finishedReading(source), let pageCount = source.pageCount {
				totalCount += pageCount
				skippedOverLimit += max(0, pageCount - checkpoint.limitPerPDF)
				continue
			}
			let url = try await checkedSourceURL(source, taskID: checkpoint.id, store: store)
			let pageCount: Int
			do {
				pageCount = try await detachedPageCount(at: url, source: source)
				guard pageCount > 0 else { throw ScanTaskError.unsupportedSource }
			} catch is CancellationError { throw CancellationError() }
			catch {
				if case ScanTaskError.lockedPDF = error { lockedSources += 1 }
				try store.update(id) { task in
					var skipped = Set(task.skippedSourceIndices ?? [])
					skipped.insert(source.selectionIndex)
					task.skippedSourceIndices = skipped.sorted()
				}
				droppedSourceIndices.insert(source.selectionIndex)
				totalCount += 1
				continue
			}
			try store.update(id) { task in
				guard let sourceIndex = task.sources.firstIndex(where: { $0.id == source.id }) else { throw ScanTaskError.invalidCheckpoint }
				task.sources[sourceIndex].pageCount = pageCount
			}
			totalCount += pageCount
			skippedOverLimit += isPDF(url) ? max(0, pageCount - checkpoint.limitPerPDF) : 0
		}
		checkpoint = try store.checkpoint(id: id)
		var handledCount = checkpoint.orderedPageReferences.count + droppedCount + droppedSourceIndices.count + skippedOverLimit
		progress(handledCount, totalCount, importedCount)

		for sourceIndex in checkpoint.sources.indices {
			try Task.checkCancellation()
			checkpoint = try store.checkpoint(id: id)
			let source = checkpoint.sources[sourceIndex]
			if checkpoint.finishedReading(source) { continue }
			let url = try await checkedSourceURL(source, taskID: id, store: store)
			let pageCount = try await detachedPageCount(at: url, source: source)
			let eligibleCount = isPDF(url) ? min(pageCount, checkpoint.limitPerPDF) : min(pageCount, 1)
			guard source.nextPage <= eligibleCount else { throw ScanTaskError.invalidCheckpoint }
			while checkpoint.sources[sourceIndex].nextPage < eligibleCount {
				try Task.checkCancellation()
				let pageIndex = checkpoint.sources[sourceIndex].nextPage
				let decoder = Task.detached(priority: .userInitiated) {
					Self.preparePage(at: pageIndex, sourceURL: url)
				}
				let prepared = await withTaskCancellationHandler(operation: { await decoder.value }, onCancel: { decoder.cancel() })
				try Task.checkCancellation()
				guard let prepared else {
					_ = try await checkedSourceURL(source, taskID: id, store: store)
					try store.update(id) { task in
						guard let current = task.sources.firstIndex(where: { $0.id == source.id }) else { throw ScanTaskError.invalidCheckpoint }
						task.sources[current].skippedPages.append(pageIndex)
						task.sources[current].nextPage = pageIndex + 1
					}
					droppedCount += 1
					handledCount += 1
					progress(handledCount, totalCount, importedCount)
					checkpoint = try store.checkpoint(id: id)
					continue
				}
				if let targetScan {
					guard !targetScan.isDeleted, targetScan.deletedAt == nil else { throw ScanTaskError.missingDestination }
					if let grant { try access.validate(grant, scans: [targetScan]) }
					else { grant = try await access.authorize(scans: [targetScan], reason: L10n.t("继续导入扫描件", "Continue importing scans")) }
				} else {
					try await access.authorizeLibrary(reason: L10n.t("保存导入扫描件", "Save imported scans"))
				}
				#if DEBUG
				beforeCommitForTesting?()
				#endif
				try Task.checkCancellation()
				let pageID = UUID()
				guard let coordinator = context.persistentStoreCoordinator else { throw ScanTaskError.notDurableStore }
				let mayCreateDestinationNow = targetScan == nil && !checkpoint.requiresExistingDestination
					&& !checkpoint.firstPageCommitInFlight && checkpoint.orderedPageReferences.isEmpty
				if mayCreateDestinationNow {
					try store.update(id) { $0.firstPageCommitInFlight = true }
					checkpoint = try store.checkpoint(id: id)
				}
				guard mayCreateDestinationNow || targetScan != nil else { throw ScanTaskError.missingDestination }
				let expectedLocked = targetScan?.locked ?? false
				let savedPage: ScanTaskCommittedPage
				do {
					savedPage = try Self.commitPage(
						coordinator: coordinator,
						mergeInto: context,
						taskID: id,
						sourceID: source.id,
						pageIndex: pageIndex,
						destinationScanID: destinationScanID,
						categoryRawValue: category.rawValue,
						pageID: pageID,
						prepared: prepared,
						expectedObjectID: targetScan?.objectID,
						expectedLocked: expectedLocked
					)
				} catch {
					if mayCreateDestinationNow {
						try store.update(id) { $0.firstPageCommitInFlight = false }
					}
					throw error
				}
				try store.update(id) { task in
					task.orderedPageReferences.append(ScanPageReference(scanID: destinationScanID, pageID: savedPage.id))
					task.completedPageIDs.insert(savedPage.id)
					if task.expectedContentRevisions[savedPage.id] == nil { task.expectedContentRevisions[savedPage.id] = savedPage.contentRevision }
					task.firstPageCommitInFlight = false
					guard let index = task.sources.firstIndex(where: { $0.id == source.id }) else { throw ScanTaskError.invalidCheckpoint }
					task.sources[index].nextPage = pageIndex + 1
				}
				importedCount = checkpoint.orderedPageReferences.count + (checkpoint.orderedPageReferences.contains(where: { $0.pageID == savedPage.id }) ? 0 : 1)
				handledCount += 1
				progress(handledCount, totalCount, importedCount)
				#if DEBUG && targetEnvironment(simulator)
				if importedCount == 1 { try await ScannerUITestHold.untilCancelled(.taskRecovery) }
				#endif
				checkpoint = try store.checkpoint(id: id)
				if targetScan == nil {
					targetScan = try findScan(destinationScanID, in: context)
					guard let targetScan else { throw ScanTaskError.missingDestination }
					grant = try await access.authorize(scans: [targetScan], reason: L10n.t("继续导入扫描件", "Continue importing scans"))
				}
			}
		}
		guard importedCount > 0 else {
			guard lockedSources > 0 else { throw ScanTaskError.unsupportedSource }
			if lockedSources == checkpoint.sources.count, checkpoint.orderedPageReferences.isEmpty, !checkpoint.firstPageCommitInFlight {
				try? store.remove(id: id)
			}
			throw ScanTaskError.lockedPDF
		}
		try Task.checkCancellation()
		guard let scan = try findScan(destinationScanID, in: context), scan.objectID == targetScan?.objectID,
			let grant else { throw ScanTaskError.missingDestination }
		try access.validate(grant, scans: [scan])
		var associationSucceeded: Bool?
		if let packageItemID = checkpoint.packageItemID {
			associationSucceeded = Self.associate(scan: scan, packageItemID: packageItemID, context: context)
		}
		if associationSucceeded == false {
			try store.update(id) { $0.state = .paused }
		} else {
			try store.update(id) { task in
				task.packageItemID = nil
				task.state = .completed
			}
			try store.remove(id: id)
		}
		return ScanTaskRunResult(scanID: destinationScanID, grant: grant, requiresExistingDestination: checkpoint.requiresExistingDestination, importedPages: importedCount, droppedPages: droppedCount, droppedSources: droppedSourceIndices.count, skippedOverLimit: skippedOverLimit, missingAcquisitionCount: checkpoint.missingAcquisitionCount, packageAssociationSucceeded: associationSucceeded)
	}

	nonisolated private static func findScan(_ id: UUID, in context: NSManagedObjectContext) throws -> Scan? {
		let request = NSFetchRequest<Scan>(entityName: "Scan")
		request.predicate = NSPredicate(format: "id == %@", id as NSUUID)
		request.fetchLimit = 1
		guard let scan = try context.fetch(request).first else { return nil }
		guard !scan.isDeleted, scan.deletedAt == nil else { throw ScanTaskError.missingDestination }
		do { _ = try ScanPageIdentityValidation.activeReferences(for: scan) }
		catch ScanPageIdentityError.invalid { throw ScanTaskError.duplicatePage }
		return scan
	}

	nonisolated private static func findImportPage(taskID: UUID, sourceID: UUID, pageIndex: Int, in context: NSManagedObjectContext) throws -> [ScanCapture] {
		let request = NSFetchRequest<ScanCapture>(entityName: "ScanCapture")
		request.predicate = NSPredicate(format: "importTaskID == %@ AND importSourceID == %@ AND importPageIndex == %d", taskID as NSUUID, sourceID as NSUUID, pageIndex)
		return try context.fetch(request)
	}

	nonisolated private static func commitPage(
		coordinator: NSPersistentStoreCoordinator,
		mergeInto context: NSManagedObjectContext,
		taskID: UUID,
		sourceID: UUID,
		pageIndex: Int,
		destinationScanID: UUID,
		categoryRawValue: String,
		pageID: UUID,
		prepared: PreparedPage,
		expectedObjectID: NSManagedObjectID?,
		expectedLocked: Bool
	) throws -> ScanTaskCommittedPage {
		try Task.checkCancellation()
		return try ScanPageTransaction.perform(coordinator: coordinator, mergingInto: [context]) { transaction -> ScanTaskCommittedPage in
			let scan: Scan
			if let found = try findScan(destinationScanID, in: transaction) {
				guard found.objectID == expectedObjectID else { throw ScanTaskError.missingDestination }
				scan = found
			} else {
				guard expectedObjectID == nil else { throw ScanTaskError.missingDestination }
				let created = try ScanPageTransaction.insert(Scan.self, into: transaction)
				created.createDefaults()
				created.id = destinationScanID
				created.scanCategory = ScanCategory(rawValue: categoryRawValue) ?? .office
				scan = created
			}
			guard scan.deletedAt == nil else { throw ScanTaskError.missingDestination }
			guard scan.locked == expectedLocked else { throw ScanAccessError.denied }
			guard try findImportPage(taskID: taskID, sourceID: sourceID, pageIndex: pageIndex, in: transaction).isEmpty else {
				throw ScanTaskError.duplicatePage
			}
			let next = (scan.captures as? Set<ScanCapture> ?? []).map(\.order).max().map(Int64.init).map { $0 + 1 } ?? 0
			guard next <= Int64(Int32.max) else { throw ScanPageEditError.overflow }
			let page = try ScanPageTransaction.insert(ScanCapture.self, into: transaction)
			page.id = pageID
			page.timestamp = Date()
			page.order = Int32(next)
			page.imageData = prepared.fullImage
			page.thumbnailData = prepared.thumbnail
			page.setValue(taskID, forKey: "importTaskID")
			page.setValue(sourceID, forKey: "importSourceID")
			page.setValue(Int32(pageIndex), forKey: "importPageIndex")
			scan.addToCaptures(page)
			scan.invalidateReceiptConfirmation()
			scan.lastUpdate = Date()
			return ScanTaskCommittedPage(id: pageID, contentRevision: page.contentRevision)
		}
	}

	private static func reconcile(_ checkpoint: inout ScanTaskCheckpoint, store: ScanTaskStore, context: NSManagedObjectContext, destinationScanID: UUID) throws {
		let request = NSFetchRequest<ScanCapture>(entityName: "ScanCapture")
		request.predicate = NSPredicate(format: "importTaskID == %@", checkpoint.id as NSUUID)
		request.sortDescriptors = [NSSortDescriptor(key: "order", ascending: true)]
		let rows = try context.fetch(request)
		if checkpoint.firstPageCommitInFlight && rows.isEmpty { throw ScanTaskError.destinationRecoveryUncertain }
		let recorded = checkpoint.orderedPageReferences.map(\.pageID)
		guard checkpoint.completedPageIDs == Set(recorded), recorded.count == checkpoint.completedPageIDs.count else { throw ScanTaskError.invalidCheckpoint }
		guard rows.count >= recorded.count else { throw ScanTaskError.editedPage }
		var imported: [UUID: Set<Int>] = [:]
		for (offset, page) in rows.enumerated() {
			let index = Int(page.importPageIndex)
			guard let sourceID = page.importSourceID,
				let sourceIndex = checkpoint.sources.firstIndex(where: { $0.id == sourceID }),
				page.parent?.id == destinationScanID, page.parent?.deletedAt == nil,
				let pageID = page.id, page.deletedAt == nil, !page.isDeleted,
				page.imageRevision == 0, page.rotationQuarterTurns == 0 else { throw ScanTaskError.editedPage }
			let source = checkpoint.sources[sourceIndex]
			guard index >= 0, index < (source.pageCount ?? 0), index < checkpoint.limitPerPDF,
				!source.skippedPages.contains(index), checkpoint.skippedSourceIndices?.contains(source.selectionIndex) != true,
				imported[sourceID, default: []].insert(index).inserted else { throw ScanTaskError.duplicatePage }
			let expected = checkpoint.expectedContentRevisions[pageID] ?? 0
			guard page.ocrRevision == (page.contentRevision == 0 ? -1 : 0), !page.hasManualOCR else { throw ScanTaskError.editedPage }
			if page.contentRevision != expected {
				guard try store.confirmsImportOCR(for: page, expected: expected) else { throw ScanTaskError.editedPage }
			}
			if offset < recorded.count {
				guard recorded[offset] == pageID, index < source.nextPage, checkpoint.expectedContentRevisions[pageID] != nil else { throw ScanTaskError.editedPage }
			} else {
				guard offset == recorded.count, index == source.nextPage,
					checkpoint.completedPageIDs.insert(pageID).inserted else { throw ScanTaskError.duplicatePage }
				checkpoint.orderedPageReferences.append(ScanPageReference(scanID: destinationScanID, pageID: pageID))
				checkpoint.sources[sourceIndex].nextPage = index + 1
			}
			checkpoint.expectedContentRevisions[pageID] = page.contentRevision
			checkpoint.firstPageCommitInFlight = false
		}
		for source in checkpoint.sources {
			let skipped = Set(source.skippedPages)
			guard skipped.count == source.skippedPages.count, skipped.allSatisfy({ $0 >= 0 && $0 < source.nextPage }),
				(imported[source.id]?.count ?? 0) + skipped.count == source.nextPage else { throw ScanTaskError.invalidCheckpoint }
		}
		if !rows.isEmpty {
			let pageRequest = NSFetchRequest<ScanCapture>(entityName: "ScanCapture")
			pageRequest.predicate = NSPredicate(format: "id IN %@", Array(checkpoint.completedPageIDs) as NSArray)
			guard try context.count(for: pageRequest) == rows.count else { throw ScanTaskError.duplicatePage }
		}
	}

	private static func associate(scan: Scan, packageItemID: UUID, context: NSManagedObjectContext) -> Bool {
		let request = NSFetchRequest<ScanPackageItem>(entityName: "ScanPackageItem")
		request.predicate = NSPredicate(format: "id == %@", packageItemID as NSUUID)
		request.fetchLimit = 2
		guard let items = try? context.fetch(request), items.count == 1, let item = items.first,
			!item.isDeleted, !item.isInserted, item.package != nil else { return false }
		if item.sourcesArray.contains(where: { !$0.isDeleted && !$0.isInserted && $0.scan?.objectID == scan.objectID }) { return true }
		do {
			try ScanPackageImportTarget.associateSavedScan(scan, itemID: item.objectID, in: context)
			return true
		} catch { return false }
	}

	nonisolated private static func isPDF(_ url: URL) -> Bool { url.pathExtension.lowercased() == "pdf" }

	private static func checkedSourceURL(_ source: ScanImportSource, taskID: UUID, store: ScanTaskStore) async throws -> URL {
		let check = Task.detached(priority: .utility) { try store.sourceURL(for: source, taskID: taskID) }
		let url = try await withTaskCancellationHandler(operation: { try await check.value }, onCancel: { check.cancel() })
		try Task.checkCancellation()
		return url
	}

	private static func detachedPageCount(at url: URL, source: ScanImportSource) async throws -> Int {
		if let pageCount = source.pageCount { return pageCount }
		let task = Task.detached(priority: .utility) { () throws -> Int in
			let document = isPDF(url) ? PDFDocument(url: url) : nil
			if document?.isLocked == true { throw ScanTaskError.lockedPDF }
			let count = isPDF(url) ? document?.pageCount ?? 0 : (boundedImageSource(at: url) == nil ? 0 : 1)
			guard count > 0 else { throw ScanTaskError.unsupportedSource }
			return count
		}
		return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
	}

	private struct PreparedPage {
		let fullImage: Data
		let thumbnail: Data
	}

	nonisolated private static func boundedImageSource(at url: URL) -> CGImageSource? {
		guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
			size <= ScanTaskStore.maximumSourceBytes,
			let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
			let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
			let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
			let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
			width.doubleValue.isFinite, height.doubleValue.isFinite,
			width.doubleValue > 0, height.doubleValue > 0,
			width.doubleValue * height.doubleValue <= 100_000_000 else { return nil }
		return source
	}

	nonisolated private static func preparePage(at index: Int, sourceURL: URL) -> PreparedPage? {
		autoreleasepool {
			let image: UIImage?
			if isPDF(sourceURL) {
				guard let document = PDFDocument(url: sourceURL), !document.isLocked, let page = document.page(at: index) else { return nil }
				image = ScanImport.image(from: page)
			} else {
				guard index == 0, let source = boundedImageSource(at: sourceURL),
					let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
						kCGImageSourceCreateThumbnailFromImageAlways: true,
						kCGImageSourceCreateThumbnailWithTransform: true,
						kCGImageSourceThumbnailMaxPixelSize: 2400,
						kCGImageSourceShouldCacheImmediately: true
					] as CFDictionary) else { return nil }
				image = UIImage(cgImage: thumbnail)
			}
			guard let image,
				let full = image.resizeToWidth(min(2400, image.size.width)).jpegData(compressionQuality: 0.75),
				let thumbnail = image.resizeToWidth(min(360, image.size.width)).jpegData(compressionQuality: 0.75) else { return nil }
			return PreparedPage(fullImage: full, thumbnail: thumbnail)
		}
	}

}

private extension JSONEncoder {
	static var taskEncoder: JSONEncoder {
		let encoder = JSONEncoder()
		encoder.outputFormatting = [.sortedKeys]
		return encoder
	}
}
#endif
