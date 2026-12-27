//
//  ScanKit.swift
//  云鑫全能扫描
//

import AVFoundation
import CoreData
import CoreImage
import CryptoKit
import Foundation
import LocalAuthentication
import PDFKit
import Photos
import SwiftUI
import UniformTypeIdentifiers
import Vision
import VisionKit

enum ScanCategory: String, CaseIterable, Identifiable {
	case office
	case receipt
	case note
	case textbook
	case identity
	
	var id: String { rawValue }
	
	var title: String {
		switch self {
		case .office: return L10n.t("办公", "Office")
		case .receipt: return L10n.t("收据", "Receipt")
		case .note: return L10n.t("笔记", "Notes")
		case .textbook: return L10n.t("教材", "Textbook")
		case .identity: return L10n.t("证件", "ID")
		}
	}
	
	var systemImage: String {
		switch self {
		case .office: return "doc.viewfinder"
		case .receipt: return "doc.text"
		case .note: return "note.text"
		case .textbook: return "book"
		case .identity: return "person.text.rectangle"
		}
	}
	
	var scanActionTitle: String {
		switch self {
		case .office: return L10n.t("扫描文档", "Scan document")
		case .receipt: return L10n.t("扫描收据", "Scan receipt")
		case .note: return L10n.t("扫描笔记", "Scan notes")
		case .textbook: return L10n.t("扫描教材", "Scan textbook")
		case .identity: return L10n.t("扫描证件", "Scan ID")
		}
	}
}

enum ScanExportQuality: String, CaseIterable, Identifiable, Codable, Sendable {
	case compact
	case standard
	case sharp
	
	var id: String { rawValue }
	
	var title: String {
		switch self {
		case .compact: return L10n.t("更小", "Smaller")
		case .standard: return L10n.t("标准", "Standard")
		case .sharp: return L10n.t("更清晰", "Sharper")
		}
	}
	
	var maxWidth: CGFloat {
		switch self {
		case .compact: return 1600
		case .standard: return 2400
		case .sharp: return 3200
		}
	}
	
	var jpegQuality: CGFloat {
		switch self {
		case .compact: return 0.55
		case .standard: return 0.75
		case .sharp: return 0.9
		}
	}
}

enum ScanExportFilter: String, CaseIterable, Identifiable, Codable, Sendable {
	case color
	case gray
	case mono
	
	var id: String { rawValue }
	
	var title: String {
		switch self {
		case .color: return L10n.t("彩色", "Color")
		case .gray: return L10n.t("灰度", "Grayscale")
		case .mono: return L10n.t("黑白", "Black & White")
		}
	}
}

enum ScanExportPaper: String, CaseIterable, Identifiable, Codable, Sendable {
	case original
	case a4
	
	var id: String { rawValue }
	
	var title: String {
		switch self {
		case .original: return L10n.t("原图尺寸", "Original size")
		case .a4: return "A4"
		}
	}
}

struct ScanExportOptions: Codable, Equatable, Sendable {
	var quality: ScanExportQuality = .standard
	var filter: ScanExportFilter = .color
	var paper: ScanExportPaper = .original
	var searchable: Bool = true
	var watermark: String? = nil
	var redactDigits: Bool = false
}

enum ScanUserError: Identifiable {
	case cameraDenied
	case cameraBusy
	case cameraFailed(String)
	case saveFailed
	case trashActionFailed
	case importFailed
	case importPaused(Int)
	case taskRecoveryFailed(String)
	case emptyResult
	case unlockFailed
	case photosDenied
	case biometryUnavailable
	case partialImport(Int)
	
	var id: String { title }
	
	var title: String {
		switch self {
		case .cameraDenied: return L10n.t("需要相机权限", "Camera access needed")
		case .cameraBusy: return L10n.t("相机当前正忙", "Camera is busy")
		case .cameraFailed: return L10n.t("没能完成", "Couldn’t finish")
		case .saveFailed: return L10n.t("保存失败", "Couldn’t save")
		case .trashActionFailed: return L10n.t("操作未完成", "Action couldn’t be completed")
		case .importFailed: return L10n.t("导入失败", "Import failed")
		case .importPaused: return L10n.t("导入已暂停", "Import paused")
		case .taskRecoveryFailed: return L10n.t("无法恢复任务", "Couldn’t recover task")
		case .emptyResult: return L10n.t("没有可用的页面", "No pages to save")
		case .unlockFailed: return L10n.t("未能解锁", "Couldn’t unlock")
		case .photosDenied: return L10n.t("需要相册权限", "Photos access needed")
		case .biometryUnavailable: return L10n.t("请先设置锁屏密码", "Set a passcode first")
		case .partialImport: return L10n.t("部分内容没能导入", "Some items didn’t import")
		}
	}
	
	var message: String {
		switch self {
		case .cameraDenied:
			return L10n.t("请在设置里打开相机权限，才能扫描。", "Turn on Camera access in Settings to scan.")
		case .cameraBusy:
			return L10n.t("请完成当前扫描后，再补拍这一页。", "Finish the current scan, then recapture this page.")
		case .cameraFailed(let reason):
			return reason.isEmpty ? L10n.t("这次操作没有完成，请再试一次。", "That didn’t finish. Try again.") : reason
		case .saveFailed:
			return L10n.t("文件没能写进资料库，请再试一次。", "The scan couldn’t be saved. Try again.")
		case .trashActionFailed:
			return L10n.t("扫描件未更改。请重新操作。", "The scan was unchanged. Try the action again.")
		case .importFailed:
			return L10n.t("选中的照片或 PDF 无法打开。", "The selected photo or PDF couldn’t be opened.")
		case .importPaused(let saved):
			return L10n.t("导入已暂停，已保存 \(saved) 页。回到首页，在「有未完成的导入」里可以继续。", "Import paused with \(L10n.count(saved, "page")) saved. Continue it under “An import is waiting to continue” on the library screen.")
		case .taskRecoveryFailed(let reason): return reason
		case .emptyResult:
			return L10n.t("这次没有生成页面。", "Nothing was captured this time.")
		case .unlockFailed:
			return L10n.t("验证没有通过，这份扫描件保持锁定。", "Authentication failed, so this scan stays locked.")
		case .photosDenied:
			return L10n.t("请在设置里允许添加照片，才能保存到相册。", "Allow adding photos in Settings to save to your album.")
		case .biometryUnavailable:
			return L10n.t(
				"这台设备还没有设置锁屏密码或面容，无法加锁或解锁。请先在系统「设置 — 面容与密码」里设置。",
				"This device has no passcode or biometrics set up, so scans can’t be locked or unlocked. Set one up in Settings first."
			)
		case .partialImport(let count):
			return L10n.t(
				"有 \(count) 项来源或页面未能导入，可能尚未下载完成、有密码保护、无法读取或超过页数限制。其余内容已导入。",
				"\(count) source(s) or page(s) were not imported because they may still be downloading, password-protected, unreadable, or over the page limit. The rest were imported."
			)
		}
	}
	
	var showsSettings: Bool {
		switch self {
		case .cameraDenied, .photosDenied, .biometryUnavailable: return true
		default: return false
		}
	}
}

/// 列表和详情页统一的时间写法：年月日 + 时分，不显示秒。
/// 之前用的是相对时间（「11分钟35秒」），秒数一直在跳，看着像在读秒。
enum ScanDateFormat {
	private static var cache: (chinese: Bool, formatter: DateFormatter)?
	private static let cacheLock = NSLock()
	
	static func label(_ date: Date) -> String {
		cacheLock.lock(); defer { cacheLock.unlock() }
		let chinese = SettingsStore.shared.usesChinese
		if let cache, cache.chinese == chinese {
			return cache.formatter.string(from: date)
		}
		let formatter = DateFormatter()
		formatter.locale = Locale(identifier: chinese ? "zh_Hans_CN" : "en_US")
		formatter.setLocalizedDateFormatFromTemplate("yMMMdjm")
		cache = (chinese, formatter)
		return formatter.string(from: date)
	}
}

enum ScanSave {
	enum SaveError: LocalizedError {
		case notDurableStore

		var errorDescription: String? { L10n.t("本机资料库当前无法持久保存。", "The local library cannot currently save changes durably.") }
	}
	enum Outcome { case saved, unchanged }
	static let didPersistNotification = Notification.Name("ScanSave.didPersist")
	static let didFailNotification = Notification.Name("ScanSave.didFail")
	static let coordinatorUserInfoKey = "coordinator"

	static func persist(_ context: NSManagedObjectContext) throws -> Outcome {
		var result: Result<Outcome, Error>!
		context.performAndWait {
			do {
				result = .success(try persistOnCurrentQueue(context))
			} catch {
				result = .failure(error)
			}
		}
		return try result.get()
	}

	static func requireDurable(_ context: NSManagedObjectContext) throws {
		guard PersistenceController.canDurablySave(context) else {
			if let coordinator = context.persistentStoreCoordinator { NotificationCenter.default.post(name: didFailNotification, object: coordinator) }
			throw SaveError.notDurableStore
		}
	}

	static func persistOnCurrentQueue(_ context: NSManagedObjectContext) throws -> Outcome {
		try requireDurable(context)
		guard context.hasChanges else { return .unchanged }
		do { try context.save() }
		catch {
			if let coordinator = context.persistentStoreCoordinator { NotificationCenter.default.post(name: didFailNotification, object: coordinator) }
			throw error
		}
		if let coordinator = context.persistentStoreCoordinator {
			NotificationCenter.default.post(name: didPersistNotification, object: coordinator, userInfo: [coordinatorUserInfoKey: ObjectIdentifier(coordinator)])
		}
		return .saved
	}

	@discardableResult
	static func context(_ context: NSManagedObjectContext) -> Bool {
		do {
			_ = try persist(context)
			return true
		} catch {
			print("ScanSave failed: \(error)")
			AppState.shared.presentError(.saveFailed)
			return false
		}
	}
}

/// 面容/密码验证期间的会话状态。系统验证框会把 App 打成 inactive，
/// 若把这次 inactive 当成「离开 App」再上锁，就会循环弹验证。
enum ScanLockGate {
	private static var authenticating = false
	private static var didAutoPromptThisLock = false
	private static var ignoreSceneLockUntil: Date?
	private static var lockGeneration = 0
	private static var permissionPrompts = 0
	
	static var isAuthenticating: Bool { authenticating }
	static var generation: Int { lockGeneration }
	
	static var shouldIgnoreSceneLock: Bool {
		if authenticating || permissionPrompts > 0 { return true }
		if let until = ignoreSceneLockUntil, Date() < until { return true }
		return false
	}
	
	/// 开始一次系统验证。自动弹出时，同一次上锁只允许一次，避免取消后立刻再弹。
	static func beginUnlock(automatic: Bool) -> Bool {
		if automatic, didAutoPromptThisLock { return false }
		guard !authenticating else { return false }
		if automatic { didAutoPromptThisLock = true }
		authenticating = true
		return true
	}
	
	static func finishUnlock(success: Bool) {
		_ = finishUnlock(success: success, expectedGeneration: lockGeneration)
	}

	static func finishUnlock(success: Bool, expectedGeneration: Int) -> Bool {
		authenticating = false
		guard expectedGeneration == lockGeneration else { return false }
		if success {
			// 验证框收起时 App 仍会短暂 inactive，这段时间不能重新上锁。
			ignoreSceneLockUntil = Date().addingTimeInterval(1.2)
		}
		return true
	}
	
	/// 用户真正离开 App 后调用，下次回前台才能再自动弹一次。
	static func markLocked() {
		didAutoPromptThisLock = false
		lockGeneration += 1
	}

	static func beginPermissionPrompt() {
		permissionPrompts += 1
	}

	static func endPermissionPrompt() {
		permissionPrompts = max(0, permissionPrompts - 1)
	}
	
	#if DEBUG
	static func resetForTests() {
		authenticating = false
		didAutoPromptThisLock = false
		ignoreSceneLockUntil = nil
		permissionPrompts = 0
	}
	#endif
}

enum ScanAuth {
	/// 设备没设锁屏密码时无法验证。此时必须拒绝，否则「锁定」形同虚设。
	static var isAvailable: Bool {
		#if WIDGET
		return false
		#else
		return LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
		#endif
	}
	
	static var unlockFailure: ScanUserError { isAvailable ? .unlockFailed : .biometryUnavailable }
	
	static var shouldIgnoreSceneLock: Bool { ScanLockGate.shouldIgnoreSceneLock }
	
	static func markLocked() {
		ScanLockGate.markLocked()
	}
	
	static func unlock(reason: String, completion: @escaping (Bool) -> Void) {
		unlock(reason: reason, automatic: false, completion: completion)
	}
	
	static func unlock(reason: String, automatic: Bool, completion: @escaping (Bool) -> Void) {
		#if WIDGET
		completion(false)
		#else
		guard ScanLockGate.beginUnlock(automatic: automatic) else {
			DispatchQueue.main.async { completion(false) }
			return
		}
		let requestGeneration = ScanLockGate.generation
		let context = LAContext()
		guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
		_ = ScanLockGate.finishUnlock(success: false, expectedGeneration: requestGeneration)
			DispatchQueue.main.async { completion(false) }
			return
		}
		context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
			DispatchQueue.main.async {
				let accepted = ScanLockGate.finishUnlock(success: success, expectedGeneration: requestGeneration)
				completion(success && accepted)
			}
		}
		#endif
	}
	
	static var unlockButtonTitle: String {
		#if WIDGET
		return L10n.t("解锁", "Unlock")
		#else
		let context = LAContext()
		_ = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
		switch context.biometryType {
		case .faceID:
			return L10n.t("使用面容解锁", "Unlock with Face ID")
		case .touchID:
			return L10n.t("使用指纹解锁", "Unlock with Touch ID")
		default:
			return L10n.t("使用密码解锁", "Unlock with Passcode")
		}
		#endif
	}
	
	static var unlockSystemImage: String {
		#if WIDGET
		return "lock.fill"
		#else
		let context = LAContext()
		_ = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
		switch context.biometryType {
		case .faceID: return "faceid"
		case .touchID: return "touchid"
		default: return "lock.fill"
		}
		#endif
	}
	
	static func openSettings() {
		#if !WIDGET
		if let url = URL(string: UIApplication.openSettingsURLString) {
			UIApplication.shared.open(url)
		}
		#endif
	}
}

struct ScanOCRPageProgress: Equatable {
	var processed: Int
	var committed: Int
	let total: Int
}

final class OcrQueue: ObservableObject {
	static let shared = OcrQueue()
	private let container: NSPersistentContainer
	#if !WIDGET
	private let taskStore: ScanTaskStore
	#endif

	#if !WIDGET
	init(container: NSPersistentContainer = PersistenceController.shared.container, taskStore: ScanTaskStore = ScanTaskStore()) {
		self.container = container
		self.taskStore = taskStore
	}
	#else
	init(container: NSPersistentContainer = PersistenceController.shared.container) { self.container = container }
	#endif

	@Published var progress: [NSManagedObjectID: Double] = [:]
	@Published private(set) var pageProgress: [NSManagedObjectID: ScanOCRPageProgress] = [:]
	#if !WIDGET
	private struct Snapshot {
		let imageData: Data
		let imageRevision: Int32
		let contentRevision: Int32
	}
	private struct RunToken: Equatable {
		let id: UUID
		let sessionID: UUID
		let taskIDs: Set<UUID>
		let setTitle: Bool
	}
	private struct QueueRequest {
		let pageIDs: [NSManagedObjectID]
		let completedPageIDs: Set<NSManagedObjectID>
		let setTitle: Bool
		let access: OCRAccessSnapshot
		let confirmedContentRevisions: [NSManagedObjectID: Int32]
		let retryEmptyPageIDs: Set<NSManagedObjectID>
		let taskIDs: [UUID]

		init(pageIDs: [NSManagedObjectID], completedPageIDs: Set<NSManagedObjectID> = [], setTitle: Bool, access: OCRAccessSnapshot, confirmedContentRevisions: [NSManagedObjectID: Int32] = [:], retryEmptyPageIDs: Set<NSManagedObjectID> = [], taskIDs: [UUID] = []) {
			self.pageIDs = pageIDs
			self.completedPageIDs = completedPageIDs.subtracting(confirmedContentRevisions.keys)
			self.setTitle = setTitle
			self.access = access
			self.confirmedContentRevisions = confirmedContentRevisions
			self.retryEmptyPageIDs = retryEmptyPageIDs.subtracting(completedPageIDs)
			self.taskIDs = taskIDs
		}
	}
	private let tokenLock = NSLock()
	private var tokens: [NSManagedObjectID: RunToken] = [:]
	private var pendingRuns: [NSManagedObjectID: QueueRequest] = [:]
	private var interrupted: [UUID: (scanID: NSManagedObjectID, setTitle: Bool)] = [:]
	#if DEBUG
	var recognizeForTesting: ((Data) throws -> [ScanOCRValue])?
	var runDidFinishForTesting: (() -> Void)?
	var afterPageCommitBeforeCheckpointForTesting: (() -> Void)?
	#endif
	#endif
	
	func isRunning(_ scan: Scan) -> Bool {
		progress[scan.objectID] != nil
	}
	
	func fraction(for scan: Scan) -> Double {
		progress[scan.objectID] ?? 0
	}
	
	#if !WIDGET
	@MainActor func enqueue(_ scan: Scan, setTitleFromFirstPage: Bool = false, access: ScanAccessSession? = nil, grant: ScanAccessGrant? = nil, retryEmptyResults: Bool = false) {
		guard let snapshot = try? (access ?? .shared).ocrAccess(for: scan, grant: grant) else { return }
		_ = enqueue(scan, pages: scan.capturesArray, setTitle: setTitleFromFirstPage, access: snapshot, retryEmptyResults: retryEmptyResults)
	}

	@MainActor func continueRecognition(_ checkpoint: ScanTaskCheckpoint, for scan: Scan, access: ScanAccessSession, grant: ScanAccessGrant?, setTitle: Bool = false) -> Bool {
		resume(checkpoint, for: scan, access: access, grant: grant, setTitle: setTitle, restartIfEdited: true)
	}

	static func hasValidReferences(_ checkpoint: ScanTaskCheckpoint) -> Bool {
		let references = checkpoint.orderedPageReferences
		guard checkpoint.kind == .ocr, checkpoint.state != .completed, checkpoint.sources.isEmpty,
			let scanID = checkpoint.destinationScanID, !references.isEmpty,
			references.allSatisfy({ $0.scanID == scanID }) else { return false }
		let pageIDs = Set(references.map(\.pageID))
		return pageIDs.count == references.count && checkpoint.completedPageIDs.isSubset(of: pageIDs)
	}

	@MainActor func continueInterrupted(access: ScanAccessSession) {
		for (taskID, entry) in interrupted {
			guard let scan = try? container.viewContext.existingObject(with: entry.scanID) as? Scan,
				!scan.isDeleted, scan.deletedAt == nil, !scan.locked,
				let checkpoint = try? taskStore.checkpoint(id: taskID),
				checkpoint.state == .paused, checkpoint.requiresFreshOCRConfirmation != true else {
				interrupted[taskID] = nil
				continue
			}
			guard (try? access.ocrAccess(for: scan, grant: nil)) != nil else { continue }
			_ = continueRecognition(checkpoint, for: scan, access: access, grant: nil, setTitle: entry.setTitle)
		}
	}

	@MainActor func resume(_ checkpoint: ScanTaskCheckpoint, for scan: Scan, access: ScanAccessSession, grant: ScanAccessGrant?, setTitle: Bool = false, restartIfEdited: Bool = false) -> Bool {
		guard let snapshot = try? access.ocrAccess(for: scan, grant: grant) else {
			AppState.shared.presentError(.taskRecoveryFailed(ScanAccessError.denied.localizedDescription))
			return false
		}
		guard checkpoint.kind == .ocr, checkpoint.requiresFreshOCRConfirmation != true, checkpoint.destinationScanID == scan.id,
			!ScanTaskStore.isLive(checkpoint.id), var checkpoint = try? taskStore.checkpoint(id: checkpoint.id),
			Self.hasValidReferences(checkpoint), checkpoint.requiresFreshOCRConfirmation != true, checkpoint.destinationScanID == scan.id,
			let active = try? ScanPageIdentityValidation.activeReferences(for: scan) else {
			AppState.shared.presentError(.taskRecoveryFailed(ScanTaskError.invalidCheckpoint.localizedDescription))
			return false
		}
		let pages = scan.capturesArray
		let pagesByID = Dictionary(uniqueKeysWithValues: zip(active.map(\.pageID), pages))
		func restart() -> Bool {
			guard restartIfEdited else { return false }
			return enqueue(scan, pages: pages, id: checkpoint.id, setTitle: setTitle, access: snapshot, retryEmptyResults: checkpoint.retryEmptyOCRResults == true)
		}
		if let pending = checkpoint.pendingOCRCommit {
			guard let page = pagesByID[pending.pageID],
				page.imageRevision == pending.expectedImageRevision else { return restart() }
			if page.contentRevision == pending.expectedContentRevision {
				// The intent was durable but the database transaction did not commit; safely retry OCR.
			} else {
				guard Self.matchesCommittedOCR(pending, page: page) else { return restart() }
				do { try taskStore.recordImportOCR(for: page, previousContentRevision: pending.expectedContentRevision) }
				catch { AppState.shared.presentError(.saveFailed); return false }
				checkpoint.completedPageIDs.insert(pending.pageID)
				checkpoint.expectedContentRevisions[pending.pageID] = page.contentRevision
				checkpoint.expectedImageRevisions?[pending.pageID] = page.imageRevision
			}
			checkpoint.pendingOCRCommit = nil
		}
		var resumedPages: [ScanCapture] = []
		for reference in checkpoint.orderedPageReferences {
			guard let page = pagesByID[reference.pageID],
				page.contentRevision == checkpoint.expectedContentRevisions[reference.pageID] else { return restart() }
			if let imageRevision = checkpoint.expectedImageRevisions?[reference.pageID], imageRevision != page.imageRevision { return restart() }
			resumedPages.append(page)
		}
		return saveAndStart(checkpoint, pages: resumedPages, setTitle: setTitle, access: snapshot)
	}

	@MainActor func enqueue(capture: ScanCapture, access: ScanAccessSession? = nil, grant: ScanAccessGrant? = nil) {
		guard let scan = capture.parent else { return }
		guard let snapshot = try? (access ?? .shared).ocrAccess(for: scan, grant: grant) else { return }
		_ = enqueue(scan, pages: [capture], access: snapshot)
	}

	@MainActor func enqueueConfirmedReRecognition(
		capture: ScanCapture,
		confirmedContentRevision: Int32,
		access: ScanAccessSession,
		grant: ScanAccessGrant,
		recovery: ScanOCRRecoveryIntent? = nil
	) -> Bool {
		guard let scan = capture.parent,
		      capture.contentRevision == confirmedContentRevision,
		      let snapshot = try? access.ocrAccess(for: scan, grant: grant) else { return false }
		if let recovery {
			guard recovery.matches(capture, of: scan) else { return false }
			do { try taskStore.reconcileImportBeforeOCR(for: capture) }
			catch { AppState.shared.presentError(.taskRecoveryFailed(error.localizedDescription)); return false }
		}
		return enqueue(scan, pages: [capture], access: snapshot, confirmedContentRevisions: [capture.objectID: confirmedContentRevision], recovery: recovery)
	}

	@MainActor func cancel(scanID: NSManagedObjectID) {
		tokenLock.lock(); let token = tokens[scanID]; tokens[scanID] = nil; tokenLock.unlock()
		var paused = token?.taskIDs ?? []
		for taskID in token?.taskIDs ?? [] { try? taskStore.update(taskID) { $0.state = .paused } }
		if let pending = pendingRuns.removeValue(forKey: scanID) {
			for taskID in pending.taskIDs { try? taskStore.update(taskID) { $0.state = .paused } }
			paused.formUnion(pending.taskIDs)
		}
		progress[scanID] = nil
		pageProgress[scanID] = nil
		for taskID in paused { interrupted[taskID] = nil }
		ScanTaskStore.setLive(paused, false)
	}

	@MainActor func cancel(sessionID: UUID) {
		tokenLock.lock()
		let matching = tokens.filter { $0.value.sessionID == sessionID }
		let ids = matching.map(\.key)
		for id in ids { tokens[id] = nil }
		tokenLock.unlock()
		var paused = Set<UUID>()
		for (id, token) in matching {
			for taskID in token.taskIDs {
				try? taskStore.update(taskID) { $0.state = .paused }
				interrupted[taskID] = (scanID: id, setTitle: token.setTitle)
			}
			paused.formUnion(token.taskIDs)
		}
		for (id, request) in pendingRuns where request.access.sessionID == sessionID {
			pendingRuns[id] = nil
			for taskID in request.taskIDs {
				try? taskStore.update(taskID) { $0.state = .paused }
				interrupted[taskID] = (scanID: id, setTitle: request.setTitle)
			}
			paused.formUnion(request.taskIDs)
		}
		for id in ids {
			progress[id] = nil
			pageProgress[id] = nil
			if let pending = pendingRuns.removeValue(forKey: id) { start(pending) }
		}
		ScanTaskStore.setLive(paused, false)
	}

	@MainActor func resume(_ scan: Scan, access: ScanAccessSession? = nil, grant: ScanAccessGrant? = nil) {
		cancel(scanID: scan.objectID)
		enqueue(scan, access: access, grant: grant)
	}

	@MainActor private func start(_ request: QueueRequest, stalePageIDs: Set<NSManagedObjectID> = []) {
		let scanID = request.access.scanObjectID
		ScanTaskStore.setLive(Set(request.taskIDs), true)
		let run: () -> Void = {
			guard self.progress[scanID] == nil else {
				if let existing = self.pendingRuns[scanID] {
					let pageIDs = existing.pageIDs + request.pageIDs.filter { !existing.pageIDs.contains($0) }
					var confirmed = existing.confirmedContentRevisions
					for pageID in request.pageIDs {
						confirmed[pageID] = request.confirmedContentRevisions[pageID]
					}
					let taskIDs = Array(Set(existing.taskIDs + request.taskIDs))
					let completed = existing.completedPageIDs.subtracting(stalePageIDs).subtracting(request.retryEmptyPageIDs).union(request.completedPageIDs)
					let retryEmpty = existing.retryEmptyPageIDs.union(request.retryEmptyPageIDs)
					self.pendingRuns[scanID] = QueueRequest(pageIDs: pageIDs, completedPageIDs: completed, setTitle: existing.setTitle || request.setTitle, access: request.access, confirmedContentRevisions: confirmed, retryEmptyPageIDs: retryEmpty, taskIDs: taskIDs)
				} else {
					self.pendingRuns[scanID] = request
				}
				return
		}
		let token = RunToken(id: UUID(), sessionID: request.access.sessionID, taskIDs: Set(request.taskIDs), setTitle: request.setTitle)
			self.tokenLock.lock(); self.tokens[scanID] = token; self.tokenLock.unlock()
			let initialCount = request.completedPageIDs.count
			let initialProgress = ScanOCRPageProgress(processed: initialCount, committed: initialCount, total: request.pageIDs.count)
			self.progress[scanID] = request.pageIDs.isEmpty ? 0 : Double(initialCount) / Double(request.pageIDs.count)
			self.pageProgress[scanID] = initialProgress
			let background = self.container.newBackgroundContext()
			background.perform {
				#if DEBUG
				defer { self.runDidFinishForTesting?() }
				#endif
				let total = max(request.pageIDs.count, 1)
				var processed = initialCount
				var committed = initialCount
				do {
					for (index, pageID) in request.pageIDs.enumerated() {
						guard self.isCurrent(token, for: scanID) else { return }
						if request.completedPageIDs.contains(pageID) { continue }
						processed += 1
						let confirmedRevision = request.confirmedContentRevisions[pageID]
						guard let snapshot = try Self.snapshot(pageID, in: background, confirmedContentRevision: confirmedRevision, retryEmptyResults: request.retryEmptyPageIDs.contains(pageID)) else {
							let progressSnapshot = ScanOCRPageProgress(processed: processed, committed: committed, total: request.pageIDs.count)
							DispatchQueue.main.async {
								guard self.isCurrent(token, for: scanID) else { return }
								self.pageProgress[scanID] = progressSnapshot
								self.progress[scanID] = Double(progressSnapshot.processed) / Double(total)
							}
							continue
						}
						#if DEBUG && targetEnvironment(simulator) && !WIDGET
						guard ScannerOCRRevisionRaceGate.shared.waitForRelease() else {
							throw NSError(domain: "com.yunxin.scanner.ui-test-fixture", code: 4, userInfo: [NSLocalizedDescriptionKey: "OCR revision race fixture timed out before release"])
						}
						#endif
						let values = try self.recognizeForRun(snapshot.imageData)
						guard self.isCurrent(token, for: scanID) else { return }
						let processedSnapshot = ScanOCRPageProgress(processed: processed, committed: committed, total: request.pageIDs.count)
						DispatchQueue.main.async {
							guard self.isCurrent(token, for: scanID) else { return }
							self.pageProgress[scanID] = processedSnapshot
							self.progress[scanID] = Double(processedSnapshot.processed) / Double(total)
						}
						guard let page = try background.existingObject(with: pageID) as? ScanCapture, let pageUUID = page.id else { throw ScanTaskError.editedPage }
						try self.taskStore.reconcileImportBeforeOCR(for: page)
						let intent = ScanOCRCommitIntent(pageID: pageUUID, expectedContentRevision: snapshot.contentRevision, expectedImageRevision: snapshot.imageRevision, resultDigest: Self.ocrDigest(values), commitID: UUID())
						var prepared = false
						for taskID in request.taskIDs {
							try self.taskStore.update(taskID) { task in
								guard self.isCurrent(token, for: scanID) else { throw CancellationError() }
								guard task.orderedPageReferences.contains(where: { $0.pageID == pageUUID }) else { return }
								guard task.expectedContentRevisions[pageUUID] == snapshot.contentRevision,
									(task.expectedImageRevisions ?? [:])[pageUUID] == snapshot.imageRevision else { return }
								task.pendingOCRCommit = intent
								prepared = true
							}
						}
						guard prepared else { throw ScanTaskError.editedPage }
						do {
							try Self.commit(
								values,
								to: pageID,
								expectedImageRevision: snapshot.imageRevision,
								expectedContentRevision: snapshot.contentRevision,
								coordinator: background.persistentStoreCoordinator!,
								mergingInto: [background, self.container.viewContext],
								setTitleFromFirstPage: request.setTitle && index == 0,
								access: request.access,
								allowSameImageCorrectionReplacement: confirmedRevision != nil,
								confirmedContentRevision: confirmedRevision,
								commitID: intent.commitID,
								save: { try self.saveIfCurrent($0, scanID: scanID, token: token) }
							)
							guard let capture = try? background.existingObject(with: pageID) as? ScanCapture,
								capture.id == pageUUID,
								capture.contentRevision == snapshot.contentRevision + 1,
								capture.imageRevision == snapshot.imageRevision else { throw ScanTaskError.editedPage }
							committed += 1
							let committedSnapshot = ScanOCRPageProgress(processed: processed, committed: committed, total: request.pageIDs.count)
							DispatchQueue.main.async {
								guard self.isCurrent(token, for: scanID) else { return }
								self.pageProgress[scanID] = committedSnapshot
								self.progress[scanID] = Double(committedSnapshot.processed) / Double(total)
							}
							#if DEBUG
							self.afterPageCommitBeforeCheckpointForTesting?()
							#endif
							try self.taskStore.recordImportOCR(for: capture, previousContentRevision: snapshot.contentRevision)
							for taskID in request.taskIDs {
								try self.taskStore.update(taskID) { task in
									guard self.isCurrent(token, for: scanID) else { throw CancellationError() }
									guard task.pendingOCRCommit == intent else { return }
									task.completedPageIDs.insert(pageUUID)
									task.expectedContentRevisions[pageUUID] = capture.contentRevision
									task.expectedImageRevisions?[pageUUID] = capture.imageRevision
									task.pendingOCRCommit = nil
								}
							}
							#if DEBUG && targetEnvironment(simulator) && !WIDGET
							if initialCount == 0, committed == 1 {
								ScannerUITestHold.whileCurrent(.ocrCancellation) { self.isCurrent(token, for: scanID) }
							}
							#endif
						} catch ScanPageEditError.stale {
							if confirmedRevision != nil { throw ScanPageEditError.stale }
							continue
						}
					}
					let finalProgress = ScanOCRPageProgress(processed: processed, committed: committed, total: request.pageIDs.count)
					self.finish(scanID: scanID, token: token, error: nil, pageProgress: finalProgress)
				} catch {
					let finalProgress = ScanOCRPageProgress(processed: processed, committed: committed, total: request.pageIDs.count)
					self.finish(scanID: scanID, token: token, error: error, pageProgress: finalProgress)
				}
			}
		}
		run()
	}

	private func recognizeForRun(_ data: Data) throws -> [ScanOCRValue] {
		#if DEBUG
		if let recognizeForTesting { return try recognizeForTesting(data) }
		#endif
		return try Self.recognize(imageData: data)
	}

	private static func ocrDigest(_ values: [ScanOCRValue]) -> String {
		let canonical = values.sorted { $0.order < $1.order }.map { value in
			"\(value.order)|\(value.text)|\(value.originalText)|\(value.box.origin.x)|\(value.box.origin.y)|\(value.box.width)|\(value.box.height)"
		}.joined(separator: "\n")
		return SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
	}

	static func matchesCommittedOCR(_ pending: ScanOCRCommitIntent, page: ScanCapture) -> Bool {
		guard page.id == pending.pageID, !page.isDeleted, page.deletedAt == nil,
			pending.expectedContentRevision < Int32.max, page.contentRevision == pending.expectedContentRevision + 1,
			page.imageRevision == pending.expectedImageRevision, page.ocrRevision == pending.expectedImageRevision,
			!page.hasManualOCR else { return false }
		if let commitID = pending.commitID, page.ocrStateRaw != commitID.uuidString { return false }
		return ocrDigest(page.currentOCRItems.map {
			ScanOCRValue(order: $0.order, text: $0.transcript ?? "", box: CGRect(x: $0.boxX, y: $0.boxY, width: $0.boxWidth, height: $0.boxHeight))
		}) == pending.resultDigest
	}

	private func isCurrent(_ token: RunToken, for scanID: NSManagedObjectID) -> Bool {
		tokenLock.lock(); defer { tokenLock.unlock() }
		return tokens[scanID] == token
	}

	private func saveIfCurrent(_ context: NSManagedObjectContext, scanID: NSManagedObjectID, token: RunToken) throws {
		tokenLock.lock(); defer { tokenLock.unlock() }
		guard tokens[scanID] == token else { throw CancellationError() }
		_ = try ScanSave.persistOnCurrentQueue(context)
	}

	private func finish(scanID: NSManagedObjectID, token: RunToken, error: Error?, pageProgress finalProgress: ScanOCRPageProgress) {
		DispatchQueue.main.async {
			guard self.isCurrent(token, for: scanID) else { return }
			for taskID in token.taskIDs {
				if error == nil { try? self.taskStore.remove(id: taskID) }
				else { try? self.taskStore.update(taskID) { $0.state = error is CancellationError ? .paused : .failed } }
			}
			ScanTaskStore.setLive(token.taskIDs, false)
			self.tokenLock.lock(); self.tokens[scanID] = nil; self.tokenLock.unlock()
			if let pending = self.pendingRuns.removeValue(forKey: scanID) {
				self.progress[scanID] = nil
				self.pageProgress[scanID] = nil
				self.start(pending)
				return
			}
			self.progress[scanID] = nil
			self.pageProgress[scanID] = finalProgress
			if let error, !(error is CancellationError) {
				AppState.shared.presentError(.cameraFailed(error.localizedDescription))
			} else if error == nil {
				NotificationCenter.default.post(name: .scanOcrDidFinish, object: scanID)
			}
		}
	}

	@MainActor private func enqueue(_ scan: Scan, pages: [ScanCapture], id: UUID = UUID(), setTitle: Bool = false, access: OCRAccessSnapshot, retryEmptyResults: Bool = false, confirmedContentRevisions: [NSManagedObjectID: Int32] = [:], recovery: ScanOCRRecoveryIntent? = nil) -> Bool {
		guard !pages.isEmpty, let active = try? ScanPageIdentityValidation.activeReferences(for: scan) else {
			AppState.shared.presentError(.taskRecoveryFailed(ScanTaskError.invalidCheckpoint.localizedDescription))
			return false
		}
		var checkpoint = ScanTaskCheckpoint(id: recovery?.taskID ?? id, kind: .ocr, destinationScanID: access.scanID)
		checkpoint.requiresFreshOCRConfirmation = !confirmedContentRevisions.isEmpty
		checkpoint.retryEmptyOCRResults = retryEmptyResults
		let activeIDs = Set(active.map(\.pageID))
		for page in pages {
			guard let pageID = page.id, activeIDs.contains(pageID), page.deletedAt == nil, !page.isDeleted,
				checkpoint.expectedContentRevisions[pageID] == nil else {
				AppState.shared.presentError(.taskRecoveryFailed(ScanTaskError.invalidCheckpoint.localizedDescription))
				return false
			}
			checkpoint.orderedPageReferences.append(ScanPageReference(scanID: access.scanID, pageID: pageID))
			checkpoint.expectedContentRevisions[pageID] = page.contentRevision
		}
		return saveAndStart(checkpoint, pages: pages, setTitle: setTitle, access: access, confirmedContentRevisions: confirmedContentRevisions, recovery: recovery)
	}

	@MainActor private func saveAndStart(_ checkpoint: ScanTaskCheckpoint, pages: [ScanCapture], setTitle: Bool, access: OCRAccessSnapshot, confirmedContentRevisions: [NSManagedObjectID: Int32] = [:], recovery: ScanOCRRecoveryIntent? = nil) -> Bool {
		guard let context = pages.first?.managedObjectContext, PersistenceController.canDurablySave(context) else {
			AppState.shared.presentError(.saveFailed)
			return false
		}
		var checkpoint = checkpoint
		checkpoint.state = .running
		var imageRevisions: [UUID: Int32] = [:]
		var completedPageIDs = Set<NSManagedObjectID>()
		var stalePageIDs = Set<NSManagedObjectID>()
		var retryEmptyPageIDs = Set<NSManagedObjectID>()
		for (reference, page) in zip(checkpoint.orderedPageReferences, pages) {
			imageRevisions[reference.pageID] = page.imageRevision
			if checkpoint.completedPageIDs.contains(reference.pageID) { completedPageIDs.insert(page.objectID) }
			if page.ocrRevision != page.imageRevision { stalePageIDs.insert(page.objectID) }
			else if checkpoint.retryEmptyOCRResults == true && page.recognizedItemsArray.isEmpty { retryEmptyPageIDs.insert(page.objectID) }
		}
		checkpoint.expectedImageRevisions = imageRevisions
		do {
			if let recovery {
				try taskStore.update(recovery.taskID) { previous in
					guard recovery.matches(previous), previous.sources.isEmpty, !ScanTaskStore.isLive(previous.id) else {
						throw ScanTaskError.invalidCheckpoint
					}
					previous = checkpoint
				}
			} else {
				try taskStore.save(checkpoint)
			}
		} catch { AppState.shared.presentError(.taskRecoveryFailed(error.localizedDescription)); return false }
		interrupted[checkpoint.id] = nil
		let pageIDs = pages.map(\.objectID)
		let request = QueueRequest(pageIDs: pageIDs, completedPageIDs: completedPageIDs, setTitle: setTitle, access: access,
			confirmedContentRevisions: confirmedContentRevisions, retryEmptyPageIDs: retryEmptyPageIDs, taskIDs: [checkpoint.id])
		start(request, stalePageIDs: stalePageIDs)
		return true
	}

	private static func snapshot(_ pageID: NSManagedObjectID, in context: NSManagedObjectContext, confirmedContentRevision: Int32? = nil, retryEmptyResults: Bool) throws -> Snapshot? {
		guard let page = try? context.existingObject(with: pageID) as? ScanCapture,
		      page.deletedAt == nil, let parent = page.parent, parent.deletedAt == nil else { return nil }
		if let confirmedContentRevision {
			guard page.contentRevision == confirmedContentRevision else { throw ScanPageEditError.stale }
		} else if page.ocrRevision == page.imageRevision && (!retryEmptyResults || !page.recognizedItemsArray.isEmpty) {
			return nil
		}
		guard let imageData = page.imageData else { throw ScanPageEditError.invalidInput }
		return Snapshot(imageData: imageData, imageRevision: page.imageRevision, contentRevision: page.contentRevision)
	}

	static func recognize(imageData: Data) throws -> [ScanOCRValue] {
		guard let image = UIImage(data: imageData), let cgImage = image.cgImage else { throw ScanPageEditError.invalidInput }
		let request = VNRecognizeTextRequest()
		request.recognitionLevel = .accurate
		request.usesLanguageCorrection = true
		request.automaticallyDetectsLanguage = true
		if #available(iOS 16.0, *) { request.revision = VNRecognizeTextRequestRevision3 }
		try VNImageRequestHandler(cgImage: cgImage, options: [:]).perform([request])
		return (request.results ?? []).enumerated().compactMap { index, observation in
			guard let text = observation.topCandidates(1).first?.string, !text.isEmpty else { return nil }
			return ScanOCRValue(order: Int32(index), text: text, box: observation.boundingBox)
		}
	}
	#else
	func enqueue(_ scan: Scan, setTitleFromFirstPage: Bool = false) {}
	func enqueue(capture: ScanCapture) {}
	func cancel(scanID: NSManagedObjectID) {}
	func resume(_ scan: Scan) {}
	#endif

	#if !WIDGET
	static func commit(
		_ values: [ScanOCRValue],
		to pageID: NSManagedObjectID,
		expectedImageRevision: Int32,
		expectedContentRevision: Int32,
		coordinator: NSPersistentStoreCoordinator,
		mergingInto contexts: [NSManagedObjectContext],
		setTitleFromFirstPage: Bool = false,
		access: OCRAccessSnapshot,
		allowSameImageCorrectionReplacement: Bool = false,
		confirmedContentRevision: Int32? = nil,
		commitID: UUID? = nil,
		save: @escaping (NSManagedObjectContext) throws -> Void
	) throws {
		do {
		try ScanPageTransaction.perform(coordinator: coordinator, mergingInto: contexts, save: save) { context in
			guard !allowSameImageCorrectionReplacement || confirmedContentRevision == expectedContentRevision else { throw ScanPageEditError.stale }
			guard let page = try? context.existingObject(with: pageID) as? ScanCapture,
			      page.deletedAt == nil, let scan = page.parent, scan.deletedAt == nil,
			      scan.objectID == access.scanObjectID, scan.id == access.scanID, scan.locked == access.locked,
			      page.imageRevision == expectedImageRevision,
			      page.contentRevision == expectedContentRevision,
			      confirmedContentRevision == nil || page.contentRevision == confirmedContentRevision,
			      page.contentRevision < Int32.max else { throw ScanPageEditError.stale }
			guard allowSameImageCorrectionReplacement || page.ocrRevision != expectedImageRevision || !page.hasManualOCR else {
				throw ScanPageEditError.stale
			}
			for oldItem in page.recognizedItemsArray { context.delete(oldItem) }
			for value in values {
				let item = try ScanPageTransaction.insert(ScanRecognizedItem.self, into: context)
				item.id = UUID(); item.timestamp = Date(); item.order = value.order; item.transcript = value.text
				item.boxX = value.box.minX; item.boxY = value.box.minY; item.boxWidth = value.box.width; item.boxHeight = value.box.height
				page.addToRecognizedItems(item)
			}
			page.ocrRevision = expectedImageRevision
			page.ocrStateRaw = commitID?.uuidString
			page.contentRevision += 1
			if setTitleFromFirstPage, let text = values.first?.text.whitespaceCondensed().truncate(to: 50), !text.isEmpty,
			   (scan.title == nil || scan.title == scan.defaultTitle) {
				scan.title = text
			}
			if scan.scanCategory == .receipt { ReceiptParser.apply(to: scan) }
			scan.lastUpdate = Date()
		}
		} catch let error as NSError where error.code == NSManagedObjectMergeError || error.code == NSPersistentStoreSaveConflictsError {
			throw ScanPageEditError.stale
		}
	}
	#endif
}

extension Notification.Name {
	static let scanOcrDidFinish = Notification.Name("scanOcrDidFinish")
}

enum ReceiptAmount {
	static let currencySymbols = "¥$€£"

	static func parse(_ value: String?) -> (text: String, decimal: Decimal)? {
		guard var number = value?.folding(options: .widthInsensitive, locale: nil)
			.trimmingCharacters(in: .whitespacesAndNewlines), !number.isEmpty else { return nil }
		let hasYuanUnit = number.last == "元"
		if hasYuanUnit {
			number = String(number.dropLast()).trimmingCharacters(in: .whitespaces)
		}
		var sign = ""
		if let first = number.first, first == "+" || first == "-" {
			sign = String(number.removeFirst())
		}
		if let first = number.first, currencySymbols.contains(first) {
			guard !hasYuanUnit || first == "¥" else { return nil }
			number = String(number.dropFirst()).trimmingCharacters(in: .whitespaces)
			if sign.isEmpty, let first = number.first, first == "+" || first == "-" {
				sign = String(number.removeFirst())
			}
		}
		let pattern = #"\A(?:[0-9]+(?:\.[0-9]+)?|[0-9]{1,3}(?:,[0-9]{3})+(?:\.[0-9]+)?|\.[0-9]+)\z"#
		guard number.range(of: pattern, options: .regularExpression) != nil else { return nil }
		let text = sign + number.replacingOccurrences(of: ",", with: "")
		guard withinDecimalRange(text),
			let decimal = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")),
			!NSDecimalNumber(decimal: decimal).isEqual(to: NSDecimalNumber.notANumber) else { return nil }
		return (text, decimal)
	}

	private static func withinDecimalRange(_ value: String) -> Bool {
		let unsigned = value.first == "-" || value.first == "+" ? String(value.dropFirst()) : value
		let parts = unsigned.split(separator: ".", omittingEmptySubsequences: false)
		let integer = String(parts.first ?? "")
		let fraction = parts.count > 1 ? String(parts[1]) : ""
		let significantDigits = integer + fraction
		guard let firstNonZero = significantDigits.firstIndex(where: { $0 != "0" }) else { return true }
		let coefficient = String(significantDigits[firstNonZero...])
		let coefficientText = String(coefficient.reversed().drop(while: { $0 == "0" }).reversed())
		guard coefficientText.count <= 38 else { return false }
		let integerSignificant = integer.drop(while: { $0 == "0" }).count
		let exponent = integerSignificant > 0 ? integerSignificant - 1 : -(fraction.prefix(while: { $0 == "0" }).count + 1)
		return exponent <= 127 && (-128...127).contains(exponent - coefficientText.count + 1)
	}
}

enum ReceiptParser {
	struct Suggestions {
		let merchant: String?
		let amountText: String?
		let currency: String?
		let date: Date?
	}

	static func suggestions(for scan: Scan, locale: Locale = .current) -> Suggestions {
		let items = scan.capturesArray.enumerated().flatMap { page, capture -> [Line] in
			capture.currentOCRItems.compactMap { item in
				item.effectiveText.map { Line(text: $0, page: page, box: item.displayBounds) }
			}
		}
		let lines = items.map(\.text)
		let amount = firstAmount(in: items)
		return Suggestions(merchant: firstMerchant(in: lines), amountText: amount?.text, currency: amount.flatMap { currency(in: $0.source, locale: locale) }, date: firstDate(in: lines.joined(separator: "\n")))
	}

	static func apply(to scan: Scan) {
		guard scan.receiptConfirmedAt == nil, scan.reimbursementRaw == nil else { return }
		let suggestions = suggestions(for: scan)
		if let amount = suggestions.amountText {
			scan.amountText = amount
		}
		if let date = suggestions.date {
			#if WIDGET
			scan.receiptDate = date
			#else
			scan.setReceiptDate(date)
			#endif
		}
		if scan.merchant == nil || scan.merchant?.isEmpty == true {
			scan.merchant = suggestions.merchant
		}
	}
	
	static func suggestedTitle(for scan: Scan) -> String {
		let merchant = scan.merchant?.trimmingCharacters(in: .whitespacesAndNewlines)
		let amount = scan.amountText
		#if WIDGET
		let ticketDate = scan.receiptDate
		#else
		let ticketDate = scan.receiptDisplayDate()
		#endif
		let date = (ticketDate ?? scan.timestamp ?? Date()).formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(SettingsStore.shared.locale))
		if let merchant, !merchant.isEmpty, let amount {
			return "\(merchant) \(amount) \(date)"
		}
		if let merchant, !merchant.isEmpty {
			return "\(merchant) \(date)"
		}
		return L10n.t("收据 \(date)", "Receipt \(date)")
	}
	
	private struct Line {
		let text: String
		let page: Int
		let box: CGRect
	}

	private static let currencyCode = #"(?:(?:rmb|cny|usd|hkd|eur|gbp|jpy|人民币)(?![A-Za-z])\s*)?"#

	private static let amountLabels = [
		#"价税合计(?:\s*\(\s*小写\s*\))?|实付(?:款(?:额)?|金额)?|实际支付(?:金额)?|grand\s+total(?:\s+(?:amount|due|payable))?|(?:amount|total)\s+paid"#,
		#".*?\(\s*小写\s*\)|小写"#,
		#"合计(?:金额)?|总计(?:金额)?|金额合计|总金额|应[付收](?:金额)?|total(?:\s+(?:amount|due|payable))?|(?:amount|balance)\s+due|due"#,
		// 现金小票的实收可能是顾客递交的现金，优先使用应付或合计。
		#"实收(?:款(?:额)?|金额)?"#,
		#"金额|amount"#
	].map { labels in
		#"\A(?:"# + labels + #")(?![A-Za-z])(?:\s*\(\s*(?:人民币\s*)?元\s*\))?[\s:]*"# + currencyCode
	}

	private static func money(_ text: String) -> String? {
		let number = text.replacingOccurrences(of: #"\A"# + currencyCode, with: "", options: [.regularExpression, .caseInsensitive])
		guard number != text || text.contains(".") || text.hasSuffix("元") || text.contains(where: ReceiptAmount.currencySymbols.contains) else { return nil }
		return ReceiptAmount.parse(number)?.text
	}

	private static func currency(in text: String, locale: Locale) -> String? {
		if let code = text.range(of: #"(?<![A-Za-z])(?:rmb|cny|usd|hkd|eur|gbp|jpy)(?![A-Za-z])|人民币"#, options: [.regularExpression, .caseInsensitive]) {
			let value = text[code].uppercased()
			return value == "RMB" || value == "人民币" ? "CNY" : value
		}
		if text.contains("€") { return "EUR" }
		if text.contains("£") { return "GBP" }
		if text.contains("元") { return "CNY" }
		if text.contains("¥") { return locale.currency?.identifier == "JPY" ? "JPY" : "CNY" }
		if text.contains("$") { return locale.currencySymbol?.contains("$") == true ? locale.currency?.identifier : "USD" }
		return nil
	}

	private static func pairedAmount(of index: Int, in lines: [Line]) -> (text: String, source: String)? {
		let label = lines[index]
		let row = lines.filter {
			$0.page == label.page && $0.box.minX > label.box.minX && $0.box.midY > label.box.minY && $0.box.midY < label.box.maxY
		}.sorted { $0.box.minX < $1.box.minX }
		let next = lines.indices.contains(index + 1) && lines[index + 1].page == label.page ? [lines[index + 1]] : []
		for line in row + next {
			if let amount = money(line.text) { return (amount, label.text + " " + line.text) }
		}
		return nil
	}

	private static func firstAmount(in items: [Line]) -> (text: String, source: String)? {
		let lines = items.flatMap { item in
			item.text.components(separatedBy: .newlines).map {
				Line(text: $0.folding(options: .widthInsensitive, locale: nil).trimmingCharacters(in: .whitespaces), page: item.page, box: item.box)
			}
		}
		for pattern in amountLabels {
			var labelOnly: [Int] = []
			for (index, line) in lines.enumerated() {
				guard let label = line.text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else { continue }
				let rest = String(line.text[label.upperBound...])
				if let amount = ReceiptAmount.parse(rest) { return (amount.text, line.text) }
				if rest.isEmpty { labelOnly.append(index) }
			}
			for index in labelOnly {
				if let amount = pairedAmount(of: index, in: lines) { return amount }
			}
		}
		// 无标签时只考虑单独成行的带货币符号或小数的金额，避免把订单号当金额。
		for line in lines {
			if let amount = money(line.text) { return (amount, line.text) }
		}
		return nil
	}
	
	private static func firstDate(in text: String) -> Date? {
		let text = text.folding(options: .widthInsensitive, locale: nil)
		// 先认「2026年8月15日」「2026-08-15」这类中文/数字写法，NSDataDetector 对中文年月日不稳。
		let pattern = #"(?<!\d)(\d{4})\s*[年\-/\.]\s*(\d{1,2})\s*[月\-/\.]\s*(\d{1,2})(?!\d)"#
		let calendar = Calendar(identifier: .gregorian)
		let now = Date()
		let source = text as NSString
		let range = NSRange(location: 0, length: source.length)
		var rejected: [NSRange] = []
		if let regex = try? NSRegularExpression(pattern: pattern) {
			for match in regex.matches(in: text, range: range) {
				let numbers = (1...3).compactMap { Int(source.substring(with: match.range(at: $0))) }
				if numbers.count == 3, (1990...calendar.component(.year, from: now) + 1).contains(numbers[0]) {
					let components = DateComponents(calendar: calendar, year: numbers[0], month: numbers[1], day: numbers[2])
					if components.isValidDate, let date = components.date { return date }
				}
				rejected.append(match.range)
			}
		}
		guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue) else { return nil }
		let month = "(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)"
		let written = #"\d\s*[年月/\-]\s*\d|(?<!\d)(?:19|20)\d{2}|"# + month + #"[a-z]*\.?\s*\d|\d\s*-?\s*"# + month
		let latest = now.addingTimeInterval(86_400)
		return detector.matches(in: text, options: [], range: range).first { match in
			guard let date = match.date, date <= latest,
				!rejected.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) else { return false }
			return source.substring(with: match.range).range(of: written, options: [.regularExpression, .caseInsensitive]) != nil
		}?.date
	}
	
	private static func firstMerchant(in lines: [String]) -> String? {
		let ignored = [
			"total", "合计", "总计", "小计", "应付", "实付", "金额",
			"收据", "发票", "订单", "单号", "日期", "时间",
			"thank", "谢谢", "欢迎光临", "欢迎", "welcome", "receipt", "invoice"
		]
		for line in lines {
			let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
			guard trimmed.count >= 2, trimmed.count <= 24 else { continue }
			if trimmed.rangeOfCharacter(from: .decimalDigits) != nil { continue }
			if ignored.contains(where: { trimmed.localizedCaseInsensitiveContains($0) }) { continue }
			return trimmed
		}
		// 宁可留空让用户自己填，也不要把「欢迎光临」当成商家名写进文件名。
		return nil
	}
}

enum ScanImport {
	@MainActor static func images(_ images: [UIImage], category: ScanCategory = .office) -> Scan? {
		guard !images.isEmpty else {
			AppState.shared.presentError(.emptyResult)
			return nil
		}
		let context = PersistenceController.shared.container.viewContext
		let scan = Scan(context: context)
		scan.createDefaults()
		scan.scanCategory = category
		for (index, image) in images.enumerated() {
			append(image, to: scan, order: Int32(index))
		}
		guard ScanSave.context(context) else { return nil }
		OcrQueue.shared.enqueue(scan, setTitleFromFirstPage: true)
		return scan
	}
	
	@MainActor static func pdf(at url: URL) -> Scan? {
		guard url.startAccessingSecurityScopedResource() else {
			return images(pdfImages(at: url))
		}
		defer { url.stopAccessingSecurityScopedResource() }
		return images(pdfImages(at: url))
	}
	
	static func append(_ image: UIImage, to scan: Scan, order: Int32? = nil) {
		guard let context = scan.managedObjectContext else { return }
		#if !WIDGET
		scan.invalidateReceiptConfirmation()
		#endif
		let capture = ScanCapture(context: context)
		capture.id = UUID()
		capture.timestamp = Date()
		capture.order = order ?? Int32(scan.capturesArray.count)
		capture.createImage(fullSizedImage: image)
		capture.createThumbnail(fullSizedImage: image)
		scan.addToCaptures(capture)
		scan.lastUpdate = Date()
	}
	
	#if !WIDGET
	@MainActor
	static func replace(
		_ capture: ScanCapture,
		with image: UIImage,
		grant: ScanAccessGrant,
		access: ScanAccessSession,
		expectedContentRevision: Int32? = nil,
		expectedPage: ScanReplacementBaseline? = nil
	) throws {
		guard let scan = capture.parent,
			  let sourceContext = capture.managedObjectContext,
			  !capture.objectID.isTemporaryID,
			  let coordinator = sourceContext.persistentStoreCoordinator,
			  let fullData = image.resizeToWidth(min(2400, image.size.width)).jpegData(compressionQuality: 0.75),
			  let thumbnailData = image.resizeToWidth(min(360, image.size.width)).jpegData(compressionQuality: 0.75) else {
			throw ScanPageEditError.invalidInput
		}
		try access.validate(grant, scans: [scan])
		try ScanPageTransaction.validateNoPendingPageEdits([capture])
		guard let baseline = ScanReplacementBaseline(capture),
			expectedPage == nil || baseline == expectedPage,
			expectedContentRevision == nil || baseline.contentRevision == expectedContentRevision else { throw ScanPageEditError.stale }
		try ScanPageTransaction.perform(coordinator: coordinator, mergingInto: [sourceContext]) { context in
			guard let page = try? context.existingObject(with: baseline.pageObjectID) as? ScanCapture,
			      page.deletedAt == nil,
			      let localScan = page.parent,
			      localScan.deletedAt == nil else { throw ScanPageEditError.missingPage }
			guard ScanReplacementBaseline(page) == baseline else { throw ScanPageEditError.stale }
			guard page.imageRevision < Int32.max, page.contentRevision < Int32.max else { throw ScanPageEditError.overflow }
			page.imageData = fullData
			page.thumbnailData = thumbnailData
			page.timestamp = Date()
			page.rotationQuarterTurns = 0
			page.imageRevision += 1
			page.contentRevision += 1
			localScan.invalidateReceiptConfirmation()
			localScan.lastUpdate = Date()
		}
	}
	#endif
	
	static let pdfPageLimit = 40
	
	static func pdfImages(at url: URL) -> [UIImage] {
		pdfImport(at: url).images
	}
	
	static func pdfImport(at url: URL, maxPages: Int = pdfPageLimit) -> (images: [UIImage], droppedPages: Int) {
		guard let document = PDFDocument(url: url), !document.isLocked else { return ([], 0) }
		let limit = min(document.pageCount, maxPages)
		var images: [UIImage] = []
		for index in 0..<limit {
			if let page = document.page(at: index), let image = image(from: page) {
				images.append(image)
			}
		}
		return (images, max(0, document.pageCount - limit))
	}

	static func files(
		_ urls: [URL],
		in context: NSManagedObjectContext,
		category: ScanCategory = .office,
		maxPDFPages: Int = pdfPageLimit
	) -> (scanID: NSManagedObjectID?, importedPages: Int, droppedItems: Int) {
		var scanID: NSManagedObjectID?
		var importedPages = 0
		var droppedItems = 0
		context.performAndWait {
			let scan = Scan(context: context)
			scan.createDefaults()
			scan.scanCategory = category
			for url in urls {
				if url.pathExtension.lowercased() == "pdf" {
					guard let document = PDFDocument(url: url), !document.isLocked else {
						droppedItems += 1
						continue
					}
					let limit = min(document.pageCount, maxPDFPages)
					for index in 0..<limit {
						let imported = autoreleasepool { () -> Bool in
							guard let page = document.page(at: index), let pageImage = image(from: page) else { return false }
							append(pageImage, to: scan, order: Int32(importedPages))
							return true
						}
						if imported { importedPages += 1 } else { droppedItems += 1 }
					}
					droppedItems += max(0, document.pageCount - limit)
					if document.pageCount == 0 { droppedItems += 1 }
				} else {
					let imported = autoreleasepool { () -> Bool in
						guard let data = try? Data(contentsOf: url), let fileImage = UIImage(data: data) else { return false }
						append(fileImage, to: scan, order: Int32(importedPages))
						return true
					}
					if imported { importedPages += 1 } else { droppedItems += 1 }
				}
			}
			guard importedPages > 0, ScanSave.context(context) else {
				context.rollback()
				return
			}
			scanID = scan.objectID
		}
		return (scanID, importedPages, droppedItems)
	}

	static func image(from page: PDFPage) -> UIImage? {
		let bounds = page.bounds(for: .mediaBox)
		guard bounds.origin.x.isFinite, bounds.origin.y.isFinite,
			bounds.width.isFinite, bounds.height.isFinite,
			bounds.width > 1, bounds.height > 1 else { return nil }
		let maxSide: CGFloat = 2400
		let scale = min(maxSide / max(bounds.width, bounds.height), 3)
		let sideways = abs(page.rotation) % 180 == 90
		let size = CGSize(width: min((sideways ? bounds.height : bounds.width) * scale, maxSide),
			height: min((sideways ? bounds.width : bounds.height) * scale, maxSide))
		guard scale.isFinite, scale > 0, size.width.isFinite, size.height.isFinite,
			size.width > 0, size.height > 0,
			ceil(size.width) <= maxSide, ceil(size.height) <= maxSide else { return nil }
		let format = UIGraphicsImageRendererFormat()
		format.scale = 1
		format.opaque = true
		let renderer = UIGraphicsImageRenderer(size: size, format: format)
		return renderer.image { ctx in
			UIColor.white.set()
			ctx.fill(CGRect(origin: .zero, size: size))
			ctx.cgContext.translateBy(x: 0, y: size.height)
			ctx.cgContext.scaleBy(x: scale, y: -scale)
			page.draw(with: .mediaBox, to: ctx.cgContext)
		}
	}
}

enum ScanFolderStore {
	static func bookmarkData() -> Data? {
		ScannerSettingsDefaults.store.data(forKey: "exportFolderBookmark")
	}
	
	static func saveBookmark(from url: URL) {
		let accessed = url.startAccessingSecurityScopedResource()
		defer { if accessed { url.stopAccessingSecurityScopedResource() } }
		if let data = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
			ScannerSettingsDefaults.store.set(data, forKey: "exportFolderBookmark")
		}
	}
	
	static func resolvedURL() -> URL? {
		guard let data = bookmarkData() else { return nil }
		var stale = false
		guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
			return nil
		}
		if stale {
			let accessed = url.startAccessingSecurityScopedResource()
			defer { if accessed { url.stopAccessingSecurityScopedResource() } }
			if let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
				ScannerSettingsDefaults.store.set(fresh, forKey: "exportFolderBookmark")
			}
		}
		return url
	}
	
	fileprivate struct Version: Equatable {
		let device: dev_t
		let inode: ino_t
		let size: off_t
		let seconds: Int
		let nanoseconds: Int
		let changeSeconds: Int
		let changeNanoseconds: Int

		init?(_ url: URL) throws {
			var info = stat()
			guard lstat(url.path, &info) == 0 else {
				if errno == ENOENT { return nil }
				throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
			}
			guard info.st_mode & S_IFMT == S_IFREG else { return nil }
			device = info.st_dev
			inode = info.st_ino
			size = info.st_size
			seconds = info.st_mtimespec.tv_sec
			nanoseconds = info.st_mtimespec.tv_nsec
			changeSeconds = info.st_ctimespec.tv_sec
			changeNanoseconds = info.st_ctimespec.tv_nsec
		}

		func matchesAfterMove(_ other: Version) -> Bool {
			device == other.device && inode == other.inode && size == other.size
				&& seconds == other.seconds && nanoseconds == other.nanoseconds
		}

		static func destination(at url: URL) throws -> Version? {
			guard try Version(url) != nil else { return nil }
			var error: NSError?
			var result: Result<Version?, Error> = .failure(CocoaError(.fileReadUnknown))
			NSFileCoordinator().coordinate(readingItemAt: url, options: .immediatelyAvailableMetadataOnly, error: &error) { target in
				result = Result { try Version(target) }
			}
			if let error { throw error }
			return try result.get()
		}
	}

	fileprivate struct Copy {
		let source: URL
		let destination: URL
		let input: Version
		let existing: Version?

		init(_ source: URL, at destination: URL) throws {
			guard let input = try Version(source) else { throw CocoaError(.fileReadNoSuchFile) }
			self.source = source
			self.destination = destination
			self.input = input
			existing = try Version.destination(at: destination)
		}

		struct Staged {
			let url: URL
			let version: Version
			let digest: SHA256.Digest
		}

		func stage(fileManager: FileManager = .default, copy: ((URL, URL) throws -> Void)? = nil) throws -> Staged {
			try Task.checkCancellation()
			guard try Version(source) == input else { throw CocoaError(.fileReadCorruptFile) }
			let expected = try digest(source)
			let staging = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
			do {
				if let copy { try copy(source, staging) }
				else { try fileManager.copyItem(at: source, to: staging) }
				guard let version = try Version(staging), version.size == input.size,
				      try digest(staging) == expected, try Version(source) == input else { throw CocoaError(.fileReadCorruptFile) }
				return Staged(url: staging, version: version, digest: expected)
			} catch {
				unlink(staging.path)
				throw error
			}
		}

		private func digest(_ url: URL, cancellable: Bool = true) throws -> SHA256.Digest {
			let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
			guard descriptor >= 0 else { throw CocoaError(.fileReadNoPermission) }
			let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
			defer { try? file.close() }
			var hash = SHA256()
			while let bytes = try file.read(upToCount: 1024 * 1024), !bytes.isEmpty {
				if cancellable { try Task.checkCancellation() }
				hash.update(data: bytes)
			}
			return hash.finalize()
		}

		func commit(_ file: Staged, replacingExisting: Bool, validate: () -> Bool = { true }, beforeSwap: (() throws -> Void)? = nil) throws {
			let staging = file.url
			let replacement = file.version
			func verifiedTarget(_ url: URL) -> Version? {
				guard let current = try? Version(url), replacement.matchesAfterMove(current),
				      (try? digest(url, cancellable: false)) == file.digest,
				      (try? Version(url)) == current else { return nil }
				return current
			}
			var staged = true
			defer { if staged { unlink(staging.path) } }
			guard try Version(source) == input, try Version(staging) == replacement else { throw CocoaError(.fileReadCorruptFile) }
			try Task.checkCancellation()
			guard let existing else {
				guard renamex_np(staging.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
					throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
				}
				staged = false
				guard verifiedTarget(destination) != nil else { throw CocoaError(.fileWriteUnknown) }
				return
			}
			guard replacingExisting else { throw CocoaError(.fileWriteFileExists) }
			var error: NSError?
			var result: Result<Void, Error> = .failure(CocoaError(.fileWriteUnknown))
			NSFileCoordinator().coordinate(writingItemAt: destination, options: .forReplacing, error: &error) { target in
				result = Result {
					guard try Version(target) == existing else { throw CocoaError(.fileWriteFileExists) }
					let previous = try digest(target)
					guard validate() else { throw CancellationError() }
					guard try Version(source) == input, try Version(staging) == replacement,
					      try Version(target) == existing else { throw CocoaError(.fileWriteFileExists) }
					try beforeSwap?()
					guard try Version(staging) == replacement else { throw CocoaError(.fileReadCorruptFile) }
					try Task.checkCancellation()
					guard renamex_np(staging.path, target.path, UInt32(RENAME_SWAP)) == 0 else {
						throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
					}
					staged = false
					if let published = verifiedTarget(target),
					   let displaced = try? Version(staging), existing.matchesAfterMove(displaced),
					   (try? digest(staging, cancellable: false)) == previous, (try? Version(staging)) == displaced,
					   (try? Version(target)) == published,
					   unlink(staging.path) == 0 { return }
					if let current = try? Version(target), replacement.device == current.device, replacement.inode == current.inode {
						_ = renamex_np(staging.path, target.path, UInt32(RENAME_SWAP))
					}
					let conflict = target.deletingLastPathComponent().appendingPathComponent("Conflict-\(UUID().uuidString)").appendingPathExtension(target.pathExtension)
					_ = renamex_np(staging.path, conflict.path, UInt32(RENAME_EXCL))
					throw CocoaError(.fileWriteFileExists)
				}
			}
			if let error { throw error }
			try result.get()
		}
	}

	struct SavePlan {
		let folder: URL
		fileprivate let copies: [Copy]
		var needsConfirmation: Bool { copies.contains { $0.existing != nil } }

		init(folder: URL, files: [URL]) throws {
			self.folder = folder
			copies = try files.map { file in
				try Task.checkCancellation()
				return try Copy(file, at: folder.appendingPathComponent(file.lastPathComponent, isDirectory: false))
			}
		}

		@concurrent func save(replacingExisting: Bool, progress: @MainActor @Sendable (Int) -> Void, validate: @MainActor @Sendable (Int) -> Bool) async throws -> [URL] {
			guard resolvedURL() == folder, folder.startAccessingSecurityScopedResource() else { throw CocoaError(.fileWriteNoPermission) }
			defer { folder.stopAccessingSecurityScopedResource() }
			return try await saveInAccessibleFolder(replacingExisting: replacingExisting, progress: progress, validate: validate)
		}

		@concurrent func saveInAccessibleFolder(replacingExisting: Bool, progress: @MainActor @Sendable (Int) -> Void = { _ in }, validate: @MainActor @Sendable (Int) -> Bool) async throws -> [URL] {
			var saved = IndexSet()
			for (index, item) in copies.enumerated() {
				try Task.checkCancellation()
				guard await validate(index) else { break }
				do {
					let staging = try item.stage()
					guard await validate(index) else { unlink(staging.url.path); break }
					try item.commit(staging, replacingExisting: replacingExisting, validate: {
						DispatchQueue.main.sync { validate(index) }
					})
					saved.insert(index)
					await progress(saved.count)
				} catch is CancellationError {
					try Task.checkCancellation()
					break
				} catch {
					try Task.checkCancellation()
				}
			}
			return copies.indices.compactMap { saved.contains($0) ? nil : copies[$0].source }
		}
	}

	@concurrent static func prepareSave(for files: [URL]) async throws -> SavePlan? {
		guard let folder = resolvedURL() else { return nil }
		guard folder.startAccessingSecurityScopedResource() else { throw CocoaError(.fileWriteNoPermission) }
		defer { folder.stopAccessingSecurityScopedResource() }
		return try SavePlan(folder: folder, files: files)
	}

	static func replaceCopy(_ source: URL, at destination: URL, replacingExisting: Bool = true, fileManager: FileManager = .default, beforeSwap: (() throws -> Void)? = nil, copy: ((URL, URL) throws -> Void)? = nil) throws {
		let item = try Copy(source, at: destination)
		let staging = try item.stage(fileManager: fileManager, copy: copy)
		try item.commit(staging, replacingExisting: replacingExisting, beforeSwap: beforeSwap)
	}
}

enum ScanPhotoLibrary {
	static func save(_ fileURLs: [URL], canCommit: @escaping () -> Bool, completion: @escaping (Bool) -> Void) {
		#if WIDGET
		completion(false)
		#else
		guard !fileURLs.isEmpty else {
			completion(false)
			return
		}
		let write = {
			guard PHPhotoLibrary.authorizationStatus(for: .addOnly) == .authorized || PHPhotoLibrary.authorizationStatus(for: .addOnly) == .limited,
				canCommit(), fileURLs.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else {
				completion(false)
				return
			}
			PHPhotoLibrary.shared().performChanges({
				for url in fileURLs {
					PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: url, options: nil)
				}
			}) { ok, _ in
				DispatchQueue.main.async { completion(ok) }
			}
		}
		switch PHPhotoLibrary.authorizationStatus(for: .addOnly) {
		case .authorized, .limited:
			write()
		case .notDetermined:
			ScanLockGate.beginPermissionPrompt()
			PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
				DispatchQueue.main.async {
					ScanLockGate.endPermissionPrompt()
					if status == .authorized || status == .limited {
						write()
					} else {
						AppState.shared.presentError(.photosDenied)
						completion(false)
					}
				}
			}
		default:
			AppState.shared.presentError(.photosDenied)
			completion(false)
		}
		#endif
	}
}

#if !WIDGET
struct ScanReplacementBaseline: Equatable {
	let pageObjectID: NSManagedObjectID
	let pageID: UUID
	let scanObjectID: NSManagedObjectID
	let scanID: UUID
	let locked: Bool
	let imageRevision: Int32
	let contentRevision: Int32

	init?(_ page: ScanCapture) {
		guard page.managedObjectContext != nil, !page.objectID.isTemporaryID, !page.isInserted, !page.isDeleted, page.deletedAt == nil,
			let pageID = page.id, let scan = page.parent, let scanID = scan.id,
			!scan.objectID.isTemporaryID, !scan.isInserted, !scan.isDeleted, scan.deletedAt == nil else { return nil }
		pageObjectID = page.objectID
		self.pageID = pageID
		scanObjectID = scan.objectID
		self.scanID = scanID
		locked = scan.locked
		imageRevision = page.imageRevision
		contentRevision = page.contentRevision
	}
}

enum ScanCameraIntent {
	case create(ScanCategory, packageOperation: ScanPackageImportOperation?, onSaved: ((NSManagedObjectID) -> Void)?, onCancelled: (() -> Void)?)
	case append(Scan, ScanAccessGrant)
	case replace(ScanCapture, ScanAccessGrant)
	case resumeImport(taskID: UUID, selectionIndex: Int)

	var guardsLockedScan: Bool {
		switch self {
		case .create: return false
		case .append(let scan, _): return scan.locked
		case .replace(let capture, _): return capture.parent?.locked ?? true
		case .resumeImport: return true
		}
	}

	var startsNewScan: Bool {
		if case .create(_, _, nil, _) = self { return true }
		return false
	}

	var fillsSingleSlot: Bool {
		switch self {
		case .replace, .resumeImport: return true
		case .create, .append: return false
		}
	}
}

struct ScanCameraPresentation {
	fileprivate enum Phase: Equatable {
		case authorizing, opening, displayed(ObjectIdentifier), choosingReplacement, ending, accepted
	}

	struct Request {
		let token = UUID()
		let intent: ScanCameraIntent
		let replacement: ScanReplacementBaseline?
		let packageItemID: UUID?
		fileprivate var phase: Phase = .authorizing

		fileprivate var waitingForCamera: Bool {
			if case .displayed = phase { return true }
			return phase == .choosingReplacement
		}
	}

	private(set) var current: Request?

	mutating func begin(_ intent: ScanCameraIntent, packageItemID: UUID? = nil) -> UUID? {
		guard current == nil else { return nil }
		var replacement: ScanReplacementBaseline?
		if case .replace(let page, _) = intent {
			guard let baseline = ScanReplacementBaseline(page) else { return nil }
			replacement = baseline
		}
		let request = Request(intent: intent, replacement: replacement, packageItemID: packageItemID)
		current = request
		return request.token
	}

	func canSupersede(with intent: ScanCameraIntent) -> Bool {
		guard intent.startsNewScan, let request = current, case .displayed = request.phase else { return false }
		return !request.intent.startsNewScan
	}

	mutating func supersede(with intent: ScanCameraIntent) -> Request? {
		guard canSupersede(with: intent), let request = current else { return nil }
		current = nil
		return request
	}

	mutating func makeReadyToPresent(_ token: UUID) -> Bool {
		guard current?.token == token, current?.phase == .authorizing else { return false }
		current?.phase = .opening
		return true
	}

	func isReadyToPresent(_ token: UUID) -> Bool {
		current?.token == token && current?.phase == .opening
	}

	func closesOnLeave(appLock: Bool) -> Bool {
		guard let current else { return true }
		return appLock || current.replacement?.locked == true || current.intent.guardsLockedScan
	}

	mutating func setDisplayed(_ controller: ObjectIdentifier, token: UUID) -> Bool {
		guard isReadyToPresent(token) else { return false }
		current?.phase = .displayed(controller)
		return true
	}

	mutating func retryPresentation(_ controller: ObjectIdentifier, token: UUID) {
		guard current?.token == token, current?.phase == .displayed(controller) else { return }
		current?.phase = .opening
	}

	mutating func claimDelegate(_ controller: ObjectIdentifier, acceptingScan: Bool, pageCount: Int = 0) -> Request? {
		guard current?.phase == .displayed(controller) else { return nil }
		if acceptingScan, current?.intent.fillsSingleSlot == true, pageCount > 1 {
			current?.phase = .choosingReplacement
		} else {
			current?.phase = acceptingScan ? .accepted : .ending
		}
		return current
	}

	mutating func acceptReplacementChoice(_ token: UUID) -> Request? {
		guard current?.token == token, current?.phase == .choosingReplacement else { return nil }
		current?.phase = .accepted
		return current
	}

	mutating func cancelPending() -> Request? {
		guard let request = current, request.phase != .accepted else { return nil }
		current = nil
		return request
	}

	mutating func finishAccepted(_ token: UUID) -> Request? {
		guard let request = current, request.token == token, request.phase == .accepted else { return nil }
		current = nil
		return request
	}
}

struct ScanCameraTaskProgress {
	var label: String
	var handled: Int
	var total: Int
	var saved: Int
}

@MainActor
final class CameraScanViewModel: NSObject, ObservableObject, VNDocumentCameraViewControllerDelegate {
	static let shared = CameraScanViewModel()
	@Published private(set) var taskProgress: ScanCameraTaskProgress?
	
	private var presentation = ScanCameraPresentation()
	private weak var displayedCamera: VNDocumentCameraViewController?
	private weak var interruptedCamera: VNDocumentCameraViewController?
	private weak var cameraScene: UIWindowScene?
	private var importTask: Task<Void, Never>?
	private var isStaging = false
	private var pauseAfterStaging = false
	private var didDropCaptures = false
	private var stagingBackgroundTask: UIBackgroundTaskIdentifier = .invalid

	#if DEBUG && targetEnvironment(simulator) && !WIDGET
	private var isBusyForUITest: Bool {
		if case .test(let run) = ScannerUITestLaunch.configuration { return run.fixture == .cameraBusy }
		return false
	}
	#endif

	private override init() {
		super.init()
		// The native camera can cover the SwiftUI scene when UIKit reports the transition.
		let notifications = NotificationCenter.default
		notifications.addObserver(self, selector: #selector(applicationDidEnterBackground(_:)), name: UIApplication.didEnterBackgroundNotification, object: nil)
		notifications.addObserver(self, selector: #selector(applicationDidBecomeActive(_:)), name: UIApplication.didBecomeActiveNotification, object: nil)
		notifications.addObserver(self, selector: #selector(sceneDidEnterBackground(_:)), name: UIScene.didEnterBackgroundNotification, object: nil)
		notifications.addObserver(self, selector: #selector(sceneDidActivate(_:)), name: UIScene.didActivateNotification, object: nil)
	}

	@objc private func applicationDidEnterBackground(_ notification: Notification) {
		willDismissModals(pausingImport: true)
	}

	@objc private func applicationDidBecomeActive(_ notification: Notification) {
		resumeAfterInterruption()
	}

	@objc private func sceneDidEnterBackground(_ notification: Notification) {
		guard let scene = notification.object as? UIWindowScene else { return }
		if let cameraScene {
			guard cameraScene === scene else { return }
		} else {
			guard UIApplication.shared.applicationState == .background else { return }
		}
		willDismissModals(pausingImport: true)
	}

	@objc private func sceneDidActivate(_ notification: Notification) {
		guard let scene = notification.object as? UIWindowScene,
			cameraScene == nil || cameraScene === scene else { return }
		resumeAfterInterruption()
	}

	@discardableResult
	private func reclaimOrphanedCamera() -> Bool {
		guard displayedCamera == nil, presentation.current?.waitingForCamera == true,
			let orphaned = presentation.cancelPending() else { return false }
		finishCreateNavigation(for: orphaned.intent)
		return true
	}

	private func resumeAfterInterruption() {
		if reclaimOrphanedCamera() { didDropCaptures = true }
		reportDroppedCaptures()
		guard let camera = interruptedCamera else { return }
		dismissInterruptedCamera()
		DispatchQueue.main.async { [weak self, weak camera] in
			guard let self, let camera, self.interruptedCamera === camera else { return }
			self.dismissInterruptedCamera()
		}
	}

	private func reportDroppedCaptures() {
		guard didDropCaptures, presentation.current == nil else { return }
		didDropCaptures = false
		AppState.shared.presentError(.cameraFailed(L10n.t(
			"离开 App 时相机已自动关闭，还没保存的页面没有保留，请重新拍摄。",
			"The camera closed when you left the app. Pages you hadn’t saved were not kept, so scan them again."
		)))
	}

	func cancelImportTask() {
		// VisionKit pages remain in memory until their checkpoint files are written.
		if isStaging { pauseAfterStaging = true }
		else { importTask?.cancel() }
	}

	var keepsCameraOpen: Bool {
		displayedCamera != nil && !presentation.closesOnLeave(appLock: SettingsStore.shared.faceIDLockApp)
	}

	func willDismissModals(pausingImport: Bool) {
		if pausingImport { cancelImportTask() }
		guard presentation.closesOnLeave(appLock: SettingsStore.shared.faceIDLockApp) else { return }
		let cancelled = presentation.cancelPending()
		if cancelled?.waitingForCamera == true { didDropCaptures = true }
		if let displayedCamera {
			interruptedCamera = displayedCamera
			self.displayedCamera = nil
		}
		dismissInterruptedCamera()
		if let cancelled { finishCreateNavigation(for: cancelled.intent) }
	}

	private func dismissInterruptedCamera() {
		guard let camera = interruptedCamera, let presenter = camera.presentingViewController else {
			interruptedCamera = nil
			return
		}
		guard presenter.presentedViewController === camera else { return }
		presenter.dismiss(animated: false)
	}
	
	@discardableResult
	func present(_ intent: ScanCameraIntent) -> Bool {
		#if DEBUG && targetEnvironment(simulator) && !WIDGET
		guard !isBusyForUITest else { return false }
		#endif
		reclaimOrphanedCamera()
		if let superseded = presentation.supersede(with: intent) {
			if let displayedCamera {
				interruptedCamera = displayedCamera
				self.displayedCamera = nil
			}
			dismissInterruptedCamera()
			finishCreateNavigation(for: superseded.intent)
			didDropCaptures = true
		}
		if intent.startsNewScan, presentation.current?.intent.startsNewScan == true { return true }
		var packageItemID: UUID?
		if case .create(_, let operation?, _, _) = intent {
			let context = PersistenceController.shared.container.viewContext
			guard let item = try? context.existingObject(with: operation.targetItemID) as? ScanPackageItem,
				!item.isDeleted, item.package != nil, let id = item.id else {
				AppState.shared.presentError(.cameraFailed(L10n.t("目标条目已不存在。", "The package item no longer exists.")))
				finishCreateNavigation(for: intent)
				return true
			}
			packageItemID = id
		}
		guard let token = presentation.begin(intent, packageItemID: packageItemID) else { return false }
		cameraScene = nil
		switch AVCaptureDevice.authorizationStatus(for: .video) {
		case .denied, .restricted:
			finishAuthorization(token: token, granted: false)
		case .notDetermined:
			ScanLockGate.beginPermissionPrompt()
			AVCaptureDevice.requestAccess(for: .video) { granted in
				DispatchQueue.main.async {
					ScanLockGate.endPermissionPrompt()
					self.finishAuthorization(token: token, granted: granted)
				}
			}
		default:
			finishAuthorization(token: token, granted: true)
		}
		return true
	}
	
	func cancelClassicPresentation() {
		guard let request = presentation.current, case .create(_, _, nil, _) = request.intent else {
			AppState.shared.finishScanning(open: nil)
			return
		}
		if let cancelled = presentation.cancelPending() {
			finishCreateNavigation(for: cancelled.intent)
		}
	}

	private func finishAuthorization(token: UUID, granted: Bool) {
		guard presentation.makeReadyToPresent(token) else { return }
		if granted { showCamera(token: token) }
		else if let denied = presentation.cancelPending() {
			AppState.shared.presentError(.cameraDenied)
			finishCreateNavigation(for: denied.intent)
		}
	}

	private func finishCreateNavigation(for intent: ScanCameraIntent) {
		if case .create(_, _, let onSaved, let onCancelled) = intent {
			if onSaved == nil { AppState.shared.finishScanning(open: nil) }
			else { onCancelled?() }
		}
	}

	private func showCamera(token: UUID) {
		let controller = VNDocumentCameraViewController()
		controller.delegate = self
		if presentCamera(controller, token: token) { return }
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
			guard self.presentation.isReadyToPresent(token), !self.presentCamera(controller, token: token),
				let failed = self.presentation.cancelPending() else { return }
			AppState.shared.presentError(.cameraFailed(L10n.t("没能打开相机，请再试一次。", "The camera couldn’t open. Try again.")))
			self.finishCreateNavigation(for: failed.intent)
		}
	}

	private func presentCamera(_ controller: VNDocumentCameraViewController, token: UUID) -> Bool {
		if interruptedCamera?.presentingViewController != nil {
			dismissInterruptedCamera()
			return false
		}
		interruptedCamera = nil
		let controllerID = ObjectIdentifier(controller)
		guard presentation.setDisplayed(controllerID, token: token) else { return false }
		displayedCamera = controller
		cameraScene = SharePresenter.topViewController()?.viewIfLoaded?.window?.windowScene
		if SharePresenter.present(controller, completion: { [weak self, weak controller] in
			guard let self, let controller, self.displayedCamera === controller else { return }
			self.cameraScene = controller.viewIfLoaded?.window?.windowScene ?? self.cameraScene
		}) { return true }
		displayedCamera = nil
		presentation.retryPresentation(controllerID, token: token)
		return false
	}
	
	func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
		endCamera(controller, error: nil)
	}
	
	func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) {
		endCamera(controller, error: error)
	}

	private func endCamera(_ controller: VNDocumentCameraViewController, error: Error?) {
		guard let request = presentation.claimDelegate(ObjectIdentifier(controller), acceptingScan: false) else { return }
		controller.dismiss(animated: true) {
			guard self.presentation.current?.token == request.token,
				let ended = self.presentation.cancelPending() else { return }
			if let error { AppState.shared.presentError(.cameraFailed(error.localizedDescription)) }
			else { self.reportDroppedCaptures() }
			self.finishCreateNavigation(for: ended.intent)
		}
	}
	
	func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
		guard let request = presentation.claimDelegate(ObjectIdentifier(controller), acceptingScan: true, pageCount: scan.pageCount) else { return }
		if request.phase == .choosingReplacement {
			chooseReplacement(scan, controller: controller, token: request.token, canAppend: request.replacement != nil)
			return
		}
		controller.dismiss(animated: true)
		saveCameraScan(scan, request: request)
	}

	private enum ReplacementChoice { case appendAll, replaceFirst, discard }

	private func chooseReplacement(_ scan: VNDocumentCameraScan, controller: VNDocumentCameraViewController, token: UUID, canAppend: Bool) {
		let alert = UIAlertController(
			title: L10n.t("这次拍了 \(scan.pageCount) 页", "Captured \(L10n.count(scan.pageCount, "page"))"),
			message: canAppend
				? L10n.t("可以保留原页，把新拍的页面全部加到末尾。若只用第一张替换原页，其余新拍页面将丢弃。", "Keep the original and append all new pages, or replace it with the first new page and discard the rest.")
				: L10n.t("这个位置只能补拍一页。使用第一张将丢弃其余新拍页面。", "Only one page fits this slot. Using the first page discards all other new pages."),
			preferredStyle: .alert
		)
		let choose: (ReplacementChoice) -> Void = { [weak self, weak controller] choice in
			guard let self, let request = self.presentation.acceptReplacementChoice(token) else { return }
			controller?.presentingViewController?.dismiss(animated: true)
			if choice == .discard {
				self.finishCameraScan(token: token, opened: nil, error: nil, missingPages: 0)
			} else {
				self.saveCameraScan(scan, request: request, appendAll: choice == .appendAll)
			}
		}
		if canAppend {
			alert.addAction(UIAlertAction(title: L10n.t("保留原页，追加全部", "Keep original and append all"), style: .default) { _ in choose(.appendAll) })
		}
		let firstOnly = canAppend ? L10n.t("仅用第一张替换", "Replace with first only") : L10n.t("仅使用第一张", "Use first page only")
		alert.addAction(UIAlertAction(title: firstOnly, style: .destructive) { _ in choose(.replaceFirst) })
		alert.addAction(UIAlertAction(title: L10n.t("放弃本次拍摄", "Discard all new pages"), style: .cancel) { _ in choose(.discard) })
		controller.present(alert, animated: true)
	}

	private func saveCameraScan(_ scan: VNDocumentCameraScan, request: ScanCameraPresentation.Request, appendAll: Bool = false) {
		let token = request.token
		let context = PersistenceController.shared.container.viewContext
		switch request.intent {
		case .create(let category, let packageOperation, _, _):
			guard scan.pageCount > 0 else {
				finishCameraScan(token: token, opened: nil, error: nil, missingPages: 0)
				return
			}
			startCameraImport(scan, token: token, category: category, destination: nil, grant: nil, packageOperation: packageOperation, context: context)
			return
		case .append(let existing, let grant):
			guard existing.managedObjectContext != nil, !existing.isDeleted, existing.id != nil else {
				finishCameraScan(token: token, opened: nil, error: ScanTaskError.missingDestination, missingPages: 0)
				return
			}
			guard scan.pageCount > 0 else {
				finishCameraScan(token: token, opened: existing, error: nil, missingPages: 0)
				return
			}
			startCameraImport(scan, token: token, category: existing.scanCategory, destination: existing, grant: grant, packageOperation: nil, context: context)
			return
		case .replace(let capture, let grant):
			guard scan.pageCount > 0 else {
				finishCameraScan(token: token, opened: nil, error: nil, missingPages: 0)
				return
			}
			guard let baseline = request.replacement, let parent = capture.parent, !parent.isDeleted, parent.deletedAt == nil,
				parent.objectID == baseline.scanObjectID, parent.id == baseline.scanID, parent.locked == baseline.locked else {
				finishCameraScan(token: token, opened: nil, error: ScanPageEditError.stale, missingPages: 0)
				return
			}
			if appendAll {
				startCameraImport(scan, token: token, category: parent.scanCategory, destination: parent, grant: grant, packageOperation: nil, context: context)
				return
			}
			let image = scan.imageOfPage(at: 0)
			importTask = Task {
				var opened: Scan?
				var failure: Error?
				do {
					let access = ScanAccessSession.shared
					let current = try await access.renew(grant, scans: [parent], reason: L10n.t("重扫这一页", "Rescan this page"))
					guard !Task.isCancelled else { throw ScanAccessError.denied }
					try ScanImport.replace(capture, with: image, grant: current, access: access, expectedPage: baseline)
					OcrQueue.shared.enqueue(capture: capture, grant: current)
					opened = capture.parent
				} catch {
					failure = error
				}
				self.finishCameraScan(token: token, opened: opened, error: failure, missingPages: 0)
			}
			return
		case .resumeImport(let taskID, let selectionIndex):
			guard scan.pageCount > 0 else {
				finishCameraScan(token: token, opened: nil, error: ScanTaskError.unsupportedSource, missingPages: 1)
				return
			}
			startCameraMissingImport(scan, token: token, taskID: taskID, selectionIndex: selectionIndex, context: context)
			return
		}
	}

	private func beginStaging(token: UUID) {
		isStaging = true
		stagingBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "ScanCameraStaging") { [weak self] in
			guard let self, self.isStaging, self.presentation.current?.token == token else { return }
			self.importTask?.cancel()
			self.endStaging()
		}
	}

	private func endStaging() {
		isStaging = false
		let task = stagingBackgroundTask
		stagingBackgroundTask = .invalid
		if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
	}

	private func startCameraImport(
		_ cameraScan: VNDocumentCameraScan,
		token: UUID,
		category: ScanCategory,
		destination: Scan?,
		grant: ScanAccessGrant?,
		packageOperation: ScanPackageImportOperation?,
		context: NSManagedObjectContext
	) {
		let store = ScanTaskStore()
		let packageItemID = presentation.current?.packageItemID
		var checkpoint: ScanTaskCheckpoint
		do {
			checkpoint = try store.createImport(category: category, operationID: packageOperation?.id, packageItemID: packageItemID, existingDestinationID: destination?.id, requestedSourceCount: cameraScan.pageCount)
			checkpoint.acquisitionKind = "camera"
			try store.save(checkpoint)
		} catch {
			finishCameraScan(token: token, opened: nil, error: error, missingPages: cameraScan.pageCount)
			return
		}
		let taskID = checkpoint.id
		ScanTaskStore.setLive([taskID], true)
		taskProgress = ScanCameraTaskProgress(label: L10n.t("正在保留相机页面", "Saving camera pages"), handled: 0, total: cameraScan.pageCount, saved: 0)
		importTask = Task {
			defer { ScanTaskStore.setLive([taskID], false) }
			var staged = 0
			var missing = 0
			for index in 0..<cameraScan.pageCount {
				guard !Task.isCancelled else { missing += cameraScan.pageCount - index; break }
				self.taskProgress = ScanCameraTaskProgress(label: L10n.t("正在保留相机页面", "Saving camera pages"), handled: index, total: cameraScan.pageCount, saved: 0)
				let image = cameraScan.imageOfPage(at: index)
				do {
					_ = try await Task.detached(priority: .utility) {
						try store.stageImage(image, for: taskID, selectionIndex: index)
					}.value
					staged += 1
				} catch { missing += 1 }
				self.taskProgress = ScanCameraTaskProgress(label: L10n.t("已保留相机页面", "Camera pages saved"), handled: index + 1, total: cameraScan.pageCount, saved: staged)
			}
			let shouldPause = Task.isCancelled || self.pauseAfterStaging
			do {
				let acquired = try store.finishAcquisition(taskID)
				if shouldPause, acquired.state != .paused { try store.update(taskID) { $0.state = .paused } }
			} catch {
				self.finishCameraScan(token: token, opened: nil, error: error, missingPages: missing, savedPages: 0)
				return
			}
			self.endStaging()
			if shouldPause {
				self.finishCameraScan(token: token, opened: nil, error: CancellationError(), missingPages: missing, savedPages: 0)
				return
			}
			guard staged > 0 else {
				try? store.update(taskID) { $0.state = .failed }
				self.finishCameraScan(token: token, opened: nil, error: ScanTaskError.unsupportedSource, missingPages: missing)
				return
			}
			do {
				var importGrant = grant
				if let destination, let grant {
					importGrant = try await ScanAccessSession.shared.renew(grant, scans: [destination], reason: L10n.t("继续导入扫描件", "Continue importing scans"))
				}
				let result = try await ScanImport.runTask(id: taskID, store: store, context: context, access: .shared, initialGrant: importGrant) { handled, total, saved in
					self.taskProgress = ScanCameraTaskProgress(label: L10n.t("正在导入相机页面", "Importing camera pages"), handled: handled, total: total ?? cameraScan.pageCount, saved: saved)
				}
				try self.finishCameraImport(result, token: token, context: context)
			} catch {
				try? store.update(taskID) { $0.state = Self.isPausedImportError(error) ? .paused : .failed }
				let checkpoint = try? store.checkpoint(id: taskID)
				self.finishCameraScan(token: token, opened: nil, error: error, missingPages: missing, savedPages: checkpoint?.orderedPageReferences.count ?? 0, keptForResume: checkpoint != nil)
			}
		}
		beginStaging(token: token)
	}

	private func startCameraMissingImport(
		_ cameraScan: VNDocumentCameraScan,
		token: UUID,
		taskID: UUID,
		selectionIndex: Int,
		context: NSManagedObjectContext
	) {
		let store = ScanTaskStore()
		ScanTaskStore.setLive([taskID], true)
		taskProgress = ScanCameraTaskProgress(label: L10n.t("正在保留补拍页面", "Saving recaptured page"), handled: 0, total: 1, saved: 0)
		importTask = Task {
			defer { ScanTaskStore.setLive([taskID], false) }
			let extras = max(0, cameraScan.pageCount - 1)
			do {
				let image = cameraScan.imageOfPage(at: 0)
				_ = try await Task.detached(priority: .utility) {
					try store.stageRecoveredImage(image, for: taskID, selectionIndex: selectionIndex)
				}.value
				guard !Task.isCancelled, !self.pauseAfterStaging else { throw CancellationError() }
				self.endStaging()
				self.taskProgress = ScanCameraTaskProgress(label: L10n.t("正在继续导入", "Continuing import"), handled: 0, total: 1, saved: 0)
				let result = try await ScanImport.runTask(id: taskID, store: store, context: context, access: .shared) { handled, total, saved in
					self.taskProgress = ScanCameraTaskProgress(label: L10n.t("正在继续导入", "Continuing import"), handled: handled, total: total ?? 1, saved: saved)
				}
				try self.finishCameraImport(result, token: token, context: context, extras: extras)
			} catch {
				try? store.update(taskID) { $0.state = Self.isPausedImportError(error) ? .paused : .failed }
				let checkpoint = try? store.checkpoint(id: taskID)
				let saved = checkpoint?.orderedPageReferences.count ?? 0
				let missing = max(extras, checkpoint?.missingSelectionIndices?.count ?? 0)
				self.finishCameraScan(token: token, opened: nil, error: error, missingPages: missing, savedPages: saved, keptForResume: checkpoint != nil)
			}
		}
		beginStaging(token: token)
	}

	static func recognizeImport(_ result: ScanTaskRunResult, in context: NSManagedObjectContext, access: ScanAccessSession, queue: OcrQueue) throws -> Scan? {
		guard result.packageAssociationSucceeded != false else { return nil }
		guard let id = result.scanID, let scan = try? ScanPageIdentityValidation.uniqueScan(with: id, in: context),
			scan.deletedAt == nil else { throw ScanTaskError.missingDestination }
		queue.enqueue(scan, setTitleFromFirstPage: !result.requiresExistingDestination, access: access, grant: result.grant)
		return scan
	}

	private func finishCameraImport(_ result: ScanTaskRunResult, token: UUID, context: NSManagedObjectContext, extras: Int = 0) throws {
		let missing = extras + result.droppedPages + result.droppedSources + result.skippedOverLimit + result.missingAcquisitionCount
		guard let opened = try Self.recognizeImport(result, in: context, access: .shared, queue: .shared) else {
			finishCameraScan(token: token, opened: nil, error: nil, missingPages: 0)
			let message = L10n.t("扫描件已保存，但清单关联失败。请在首页的「有未完成的导入」里继续。", "The scan was saved, but linking failed. Resume the import from the library screen.")
			AppState.shared.presentError(.cameraFailed(missing > 0 ? message + "\n" + ScanUserError.partialImport(missing).message : message))
			return
		}
		finishCameraScan(token: token, opened: opened, error: nil, missingPages: missing)
	}

	private func finishCameraScan(
		token: UUID,
		opened: Scan?,
		error: Error?,
		missingPages: Int,
		savedPages: Int = 0,
		keptForResume: Bool = false
	) {
		guard let completed = presentation.finishAccepted(token) else { return }
		importTask = nil
		endStaging()
		pauseAfterStaging = false
		taskProgress = nil
		if case .create(_, _, let onSaved, let onCancelled) = completed.intent {
			if let onSaved {
				if let opened, !opened.objectID.isTemporaryID { onSaved(opened.objectID) }
				else { onCancelled?() }
			} else {
				AppState.shared.finishScanning(open: opened)
			}
		} else if AppState.shared.openScan != nil, let opened {
			// 详情页是 push 出来的时候不要动 openScan，
			// 否则根视图会再叠一层同一份文档，用户得按两次返回。
			AppState.shared.openScan = opened
		}
		reportDroppedCaptures()
		if let alert = Self.completionAlert(error: error, missingPages: missingPages, savedPages: savedPages, keptForResume: keptForResume) {
			AppState.shared.presentError(alert)
		}
		if error == nil, opened != nil { AppState.shared.requestReviewIfNecessary() }
	}

	static func completionAlert(error: Error?, missingPages: Int, savedPages: Int, keptForResume: Bool) -> ScanUserError? {
		if isPausedImportError(error) { return .importPaused(savedPages) }
		if let error {
			let kept = keptForResume ? L10n.t("已拍的页面保留在首页的「有未完成的导入」里。", " The captured pages were kept under “An import is waiting to continue” on the library screen.") : ""
			return .cameraFailed(error.localizedDescription + kept)
		}
		return missingPages > 0 ? .partialImport(missingPages) : nil
	}

	private static func isPausedImportError(_ error: Error?) -> Bool {
		if error is CancellationError { return true }
		guard let taskError = error as? ScanTaskError else { return false }
		if case .acquisitionIncomplete = taskError { return true }
		return false
	}
}
#endif

enum ScanImageFX {
	static func apply(_ image: UIImage, filter: ScanExportFilter, maxWidth: CGFloat, quality: CGFloat, watermark: String?, redactDigits: Bool, boxes: [ScanRecognizedItem]) -> UIImage? {
		guard let rects = redactDigits ? redactionRects(for: boxes) : [] else { return nil }
		return applyExport(image, filter: filter, maxWidth: maxWidth, quality: quality, watermark: watermark, redactionRects: rects)
	}

	static func applyExport(_ image: UIImage, filter: ScanExportFilter, maxWidth: CGFloat, quality: CGFloat, watermark: String?, redactionRects: [CGRect]) -> UIImage? {
		let content = watermark?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
		var width = image.size.width
		if !content.isEmpty {
			let shortSide = min(image.size.width, image.size.height)
			let longSide = max(image.size.width, image.size.height)
			width *= max(1, min(288 / shortSide, maxWidth / longSide))
		}
		var output = image.resizeToWidth(min(width, maxWidth))
		output = redact(output, rects: redactionRects)
		output = colorize(output, filter: filter)
		if !content.isEmpty {
			guard let stamped = stamp(output, text: content) else { return nil }
			output = stamped
		}
		if let pixels = output.cgImage?.width, CGFloat(pixels) > maxWidth {
			output = output.resizeToWidth(maxWidth)
		}
		if let data = output.jpegData(compressionQuality: quality), let compressed = UIImage(data: data) { return compressed }
		return output
	}
	
	private static func colorize(_ image: UIImage, filter: ScanExportFilter) -> UIImage {
		guard filter != .color, let ciImage = CIImage(image: image) else { return image }
		let context = CIContext(options: nil)
		var current = ciImage
		if let gray = CIFilter(name: "CIPhotoEffectMono") {
			gray.setValue(current, forKey: kCIInputImageKey)
			current = gray.outputImage ?? current
		}
		if filter == .mono, let mono = CIFilter(name: "CIColorControls") {
			mono.setValue(current, forKey: kCIInputImageKey)
			mono.setValue(0.0, forKey: kCIInputSaturationKey)
			mono.setValue(1.15, forKey: kCIInputContrastKey)
			current = mono.outputImage ?? current
		}
		guard let cgImage = context.createCGImage(current, from: current.extent) else { return image }
		return UIImage(cgImage: cgImage, scale: image.scale, orientation: image.imageOrientation)
	}
	
	/// 整版斜向平铺水印。
	/// 之前是在正中画一行，正好压在证件信息上，既挡内容又像是显示出错；
	/// 平铺也更接近证件复印件的通行做法，别人不容易裁掉。
	private static func stamp(_ image: UIImage, text: String) -> UIImage? {
		guard text.utf16.count <= 4096 else { return nil }
		let content = text as NSString
		let size = image.size
		let side = min(size.width, size.height)
		let minimumFontSize = max(12, side / 48)
		var fontSize = max(12, side / 18)
		let style = NSMutableParagraphStyle()
		style.alignment = .center
		style.lineBreakMode = .byCharWrapping
		var attributes: [NSAttributedString.Key: Any] = [
			.paragraphStyle: style,
			.foregroundColor: UIColor(red: 0.16, green: 0.34, blue: 0.52, alpha: 0.20)
		]
		let options: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
		var textSize: CGSize
		while true {
			attributes[.font] = UIFont.systemFont(ofSize: fontSize, weight: .semibold)
			let width = min(floor(side * 0.8), ceil(content.size(withAttributes: attributes).width) + 2)
			let bounds = content.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude), options: options, attributes: attributes, context: nil)
			textSize = CGSize(width: width, height: ceil(bounds.height) + 2)
			if bounds.width <= width && textSize.height <= side * 0.32 { break }
			guard fontSize > minimumFontSize else { return nil }
			fontSize = max(minimumFontSize, fontSize * 0.8)
		}
		let renderer = pixelRenderer(size: size)
		return renderer.image { ctx in
			image.draw(in: CGRect(origin: .zero, size: size))

			let cg = ctx.cgContext
			cg.saveGState()
			cg.translateBy(x: size.width / 2, y: size.height / 2)
			cg.rotate(by: -.pi / 6)

			let stepX = textSize.width + fontSize * 2.0
			let stepY = textSize.height + fontSize * 2.4
			// 旋转后四角会露白，绘制范围要比画布大一圈。
			let radius = hypot(size.width, size.height) / 2
			let columns = Int(ceil(radius / stepX))
			let rows = Int(ceil(radius / stepY))
			for row in -rows...rows {
				for column in -columns...columns {
					let origin = CGPoint(x: CGFloat(column) * stepX - textSize.width / 2, y: CGFloat(row) * stepY - textSize.height / 2)
					content.draw(with: CGRect(origin: origin, size: textSize), options: options, attributes: attributes, context: nil)
				}
			}
			cg.restoreGState()
		}
	}
	
	/// 只在证件字段后合并分组数字，避免把同一行其他字段的数字拼在一起。
	private static let identityNumberCandidates = try? NSRegularExpression(
		pattern: #"(?:公民\h*身份\h*号码|身份\h*证\h*号码?|证件\h*号码?)\h*:?\h*([0-9]+(?:[\h\p{Pd}]+[0-9]+)*(?:[\h\p{Pd}]*[Xx])?[\p{Latin}\p{N}]*(?:\h*\p{Pd}\h*[0-9]+)*)|(?<![\p{Latin}\p{N}])[0-9]{17}[0-9Xx](?![\p{Latin}\p{N}])"#
	)

	private static let accountNumberCandidates = try? NSRegularExpression(
		pattern: #"(?:[卡账帐賬帳]\h*[号户號戶]|(?<![\p{Latin}])(?:card|account|acct|a/c)(?![\p{Latin}]))([^\n]*)"#,
		options: [.caseInsensitive]
	)

	private static let digitRuns = try? NSRegularExpression(pattern: #"[0-9]+(?:[\h\p{Pd}]+[0-9]+)*"#)

	/// 识别独立的长数字串，以及和字段名称一起识别出的居民身份证号。
	static func looksLikeSensitiveNumber(_ text: String) -> Bool {
		let compact = text.filter { !$0.isWhitespace && $0 != "-" }
		guard compact.count >= 12 else { return false }
		let digits = compact.filter(\.isNumber).count
		if digits >= 12 && Double(digits) / Double(compact.count) >= 0.9 { return true }
		guard digits >= 12 else { return false }

		let normalized = text.folding(options: .widthInsensitive, locale: nil)
		let labelledAccounts = accountNumberCandidates?.matches(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)) ?? []
		if labelledAccounts.contains(where: { match in
			guard let range = Range(match.range(at: 1), in: normalized) else { return false }
			let rest = String(normalized[range])
			return digitRuns?.matches(in: rest, range: NSRange(rest.startIndex..., in: rest)).contains { run in
				Range(run.range, in: rest).map { rest[$0].filter(\.isNumber).count >= 12 } ?? false
			} ?? false
		}) { return true }
		guard digits >= 17 else { return false }

		let matches = identityNumberCandidates?.matches(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)) ?? []
		return matches.contains { match in
			let groupedRange = match.range(at: 1)
			// 没有捕获组时，正则已匹配到独立的连续号码。
			guard groupedRange.location != NSNotFound else { return true }
			guard let range = Range(groupedRange, in: normalized) else { return false }
			let candidate = normalized[range].replacingOccurrences(of: #"[\h\p{Pd}]"#, with: "", options: .regularExpression)
			return candidate.range(of: #"\A[0-9]{17}[0-9Xx]\z"#, options: .regularExpression) != nil
		}
	}
	
	static func numberMaskRect(for rect: CGRect) -> CGRect? {
		let page = CGRect(x: 0, y: 0, width: 1, height: 1)
		guard rect.origin.x.isFinite, rect.origin.y.isFinite, rect.size.width > 0, rect.size.height > 0,
		      rect.maxX.isFinite, rect.maxY.isFinite, !rect.intersection(page).isEmpty else { return nil }
		let padded = rect.insetBy(dx: -rect.width * 0.04, dy: -rect.height * 0.18)
		guard padded.minX.isFinite, padded.minY.isFinite, padded.maxX.isFinite, padded.maxY.isFinite else { return nil }
		return padded.intersection(page)
	}

	/// Vision 的归一化坐标（左下原点），图片遮挡与 PDF 文字过滤必须使用同一区域。
	static func redactionRects(for items: [ScanRecognizedItem]) -> [CGRect]? {
		var rects: [CGRect] = []
		for item in items where item.requiresNumberMask {
			let source = CGRect(x: item.boxX, y: item.boxY, width: item.boxWidth, height: item.boxHeight)
			guard let padded = numberMaskRect(for: source) else { return nil }
			rects.append(ScanPageGeometry.rotated(padded, clockwiseQuarterTurns: item.parent?.rotationQuarterTurns ?? 0))
		}
		return rects
	}

	/// 按识别到的真实位置涂黑，而不是在固定高度画一条黑条。
	/// 没有位置信息时宁可不画，也不能让用户以为已经遮住了。
	private static func redact(_ image: UIImage, rects redactions: [CGRect]) -> UIImage {
		guard !redactions.isEmpty else { return image }
		let size = image.size
		let renderer = pixelRenderer(size: size)
		return renderer.image { ctx in
			image.draw(in: CGRect(origin: .zero, size: size))
			UIColor.black.setFill()
			for bounds in redactions {
				// Vision 是左下原点，绘制上下文是左上原点。
				let rect = CGRect(
					x: bounds.minX * size.width,
					y: (1 - bounds.maxY) * size.height,
					width: bounds.width * size.width,
					height: bounds.height * size.height
				)
				ctx.fill(rect)
			}
		}
	}

	private static func pixelRenderer(size: CGSize) -> UIGraphicsImageRenderer {
		let format = UIGraphicsImageRendererFormat()
		format.scale = 1
		return UIGraphicsImageRenderer(size: size, format: format)
	}
	
	static func identityLayout(front: CGSize, back: CGSize) -> (size: CGSize, frontRect: CGRect, backRect: CGRect) {
		let width = max(front.width, back.width)
		let gap: CGFloat = 24
		let size = CGSize(width: width, height: front.height + back.height + gap)
		return (size, CGRect(x: (width - front.width) / 2, y: 0, width: front.width, height: front.height), CGRect(x: (width - back.width) / 2, y: front.height + gap, width: back.width, height: back.height))
	}

	static func composeIdentity(front: UIImage, back: UIImage) -> UIImage {
		let placement = identityLayout(front: front.size, back: back.size)
		let size = placement.size
		let format = UIGraphicsImageRendererFormat(); format.scale = 1
		let renderer = UIGraphicsImageRenderer(size: size, format: format)
		let composed = renderer.image { _ in
			UIColor.white.setFill()
			UIRectFill(CGRect(origin: .zero, size: size))
			front.draw(in: placement.frontRect)
			back.draw(in: placement.backRect)
		}
		return composed
	}
}

enum ScanPrinter {
	static func print(urls: [URL], completion: @escaping (Bool) -> Void) {
		#if !WIDGET
		guard !urls.isEmpty else { completion(false); return }
		let controller = UIPrintInteractionController.shared
		let info = UIPrintInfo.printInfo()
		info.outputType = .general
		info.jobName = AppBrand.displayName
		controller.printInfo = info
		controller.printingItems = urls
		if !controller.present(animated: true, completionHandler: { _, completed, error in
			completion(completed && error == nil)
		}) {
			completion(false)
		}
		#endif
	}
}
