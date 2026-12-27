import CloudKit
import CoreData
import SwiftUI

enum ScanCloudEventKind: String, Codable { case setup, importData, exportData }

struct ScanCloudEventSnapshot: Equatable {
	let id: UUID
	let storeID: String
	let kind: ScanCloudEventKind
	let startDate: Date
	let endDate: Date?
	let succeeded: Bool
	let errorDomain: String?
	let errorCode: Int?

	init(id: UUID, storeID: String, kind: ScanCloudEventKind, startDate: Date, endDate: Date?, succeeded: Bool, errorDomain: String? = nil, errorCode: Int? = nil) {
		self.id = id
		self.storeID = storeID
		self.kind = kind
		self.startDate = startDate
		self.endDate = endDate
		self.succeeded = succeeded
		self.errorDomain = errorDomain
		self.errorCode = errorCode
	}

	init(event: NSPersistentCloudKitContainer.Event) {
		id = event.identifier
		storeID = event.storeIdentifier
		switch event.type {
		case .setup: kind = .setup
		case .import: kind = .importData
		case .export: kind = .exportData
		@unknown default: kind = .setup
		}
		startDate = event.startDate
		endDate = event.endDate
		succeeded = event.succeeded
		let error = (event.error as NSError?).map(Self.rootCause)
		errorDomain = error.map { String($0.domain.prefix(80)) }
		errorCode = error?.code
	}

	static func rootCause(of error: NSError) -> NSError {
		if error.domain == CKErrorDomain, error.code == CKError.Code.partialFailure.rawValue,
			let causes = (error.userInfo[CKPartialErrorsByItemIDKey] as? NSDictionary)?.allValues.compactMap({ $0 as? NSError }) {
			let relevant = causes.filter { !($0.domain == CKErrorDomain && $0.code == CKError.Code.batchRequestFailed.rawValue) }
			return relevant.first { $0.domain == CKErrorDomain && $0.code == CKError.Code.quotaExceeded.rawValue } ?? relevant.first ?? error
		}
		if error.domain != CKErrorDomain, let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == CKErrorDomain {
			return rootCause(of: underlying)
		}
		return error
	}

	var isTerminal: Bool { endDate != nil }
	var isSuccessful: Bool { isTerminal && succeeded && errorDomain == nil }
	var isQuotaFailure: Bool { errorDomain == CKErrorDomain && errorCode == CKError.Code.quotaExceeded.rawValue }

	var failureReason: String? {
		guard let errorCode else { return nil }
		if errorDomain == CKErrorDomain {
			switch CKError.Code(rawValue: errorCode) {
			case .quotaExceeded?:
				return L10n.t("iCloud 储存空间已满，清理空间或升级容量后会自动继续", "iCloud storage is full; sync resumes after you free up space or upgrade your plan")
			case .notAuthenticated?, .accountTemporarilyUnavailable?:
				return L10n.t("未登录 iCloud，或需要在系统设置里重新验证 Apple 账户", "not signed in to iCloud, or the Apple Account needs to be verified again in Settings")
			case .networkUnavailable?, .networkFailure?:
				return L10n.t("没有连上网络，联网后会自动重试", "no network connection; it retries automatically once you are online")
			case .serviceUnavailable?, .requestRateLimited?, .zoneBusy?:
				return L10n.t("iCloud 服务暂时繁忙，稍后会自动重试", "iCloud is busy right now; it retries automatically later")
			default:
				break
			}
		}
		if errorDomain == NSCocoaErrorDomain, errorCode == 134400 {
			return L10n.t("未登录 iCloud 账户", "no iCloud account is signed in")
		}
		return L10n.t("错误代码 \(errorDomain ?? "CloudKit"):\(errorCode)", "error code \(errorDomain ?? "CloudKit"):\(errorCode)")
	}
}

struct ScanSyncReducer {
	private(set) var generation = 0
	private(set) var events: [UUID: ScanCloudEventSnapshot] = [:]
	private var ignoredOldEventIDs: Set<UUID> = []
	private var accountEpochStartedAt: Date?

	var activeEvents: [ScanCloudEventSnapshot] {
		events.values.filter { !$0.isTerminal }.sorted { $0.startDate < $1.startDate }
	}

	var lastSuccessfulImport: Date? { latestSuccessfulDate(for: .importData) }
	var lastSuccessfulExport: Date? { latestSuccessfulDate(for: .exportData) }
	var latestImport: ScanCloudEventSnapshot? { latestTerminal(for: .importData) }
	var latestExport: ScanCloudEventSnapshot? { latestTerminal(for: .exportData) }
	var latestSetup: ScanCloudEventSnapshot? { latestTerminal(for: .setup) }

	var hasUnresolvedExportQuotaFailure: Bool {
		var successfulExports: [String: Date] = [:]
		for event in events.values where event.kind == .exportData && event.isSuccessful {
			if let end = event.endDate {
				successfulExports[event.storeID] = max(successfulExports[event.storeID] ?? .distantPast, end)
			}
		}
		return events.values.contains { event in
			guard event.kind == .exportData, event.isQuotaFailure, let end = event.endDate else { return false }
			return (successfulExports[event.storeID] ?? .distantPast) <= end
		}
	}

	func observationText(accountStatus: String) -> String {
		L10n.t("本次观察期间：\(accountStatus)", "During this observation: \(accountStatus)")
	}

	mutating func beginObservation() {
		generation += 1
		events.removeAll()
		ignoredOldEventIDs.removeAll()
		accountEpochStartedAt = nil
	}

	mutating func beginAccountEpoch(at boundary: Date = Date()) {
		ignoredOldEventIDs.formUnion(events.keys)
		events.removeAll()
		accountEpochStartedAt = boundary
	}

	mutating func record(_ event: ScanCloudEventSnapshot, generation incomingGeneration: Int? = nil) {
		guard incomingGeneration == nil || incomingGeneration == generation,
			!ignoredOldEventIDs.contains(event.id),
			accountEpochStartedAt.map({ event.startDate >= $0 }) ?? true else { return }
		if let previous = events[event.id], previous.isTerminal && !event.isTerminal { return }
		events[event.id] = event
	}

	private func latestSuccessfulDate(for kind: ScanCloudEventKind) -> Date? {
		events.values.filter { $0.kind == kind && $0.isSuccessful }.compactMap(\.endDate).max()
	}

	private func latestTerminal(for kind: ScanCloudEventKind) -> ScanCloudEventSnapshot? {
		events.values.filter { $0.kind == kind && $0.isTerminal }.max { lhs, rhs in
			let leftEnd = lhs.endDate ?? .distantPast
			let rightEnd = rhs.endDate ?? .distantPast
			if leftEnd != rightEnd { return leftEnd < rightEnd }
			if lhs.startDate != rhs.startDate { return lhs.startDate < rhs.startDate }
			return lhs.id.uuidString < rhs.id.uuidString
		}
	}
}

@MainActor
final class ScanSyncStatus: ObservableObject {
	static let shared = ScanSyncStatus()

	@Published private(set) var accountStatus = L10n.t("尚未检查 iCloud 账户", "iCloud account has not been checked")
	@Published private(set) var accountError: String?
	@Published private(set) var localStoreState: LocalStoreState = .loading
	@Published private(set) var lastLocalSave: Date?
	@Published private(set) var lastLocalSaveFailed = false
	@Published private(set) var observationStarted = false
	@Published private(set) var lastSuccessfulImport: Date?
	@Published private(set) var lastSuccessfulExport: Date?
	@Published private(set) var activeEventText: [String] = []
	@Published private(set) var latestSetupText = L10n.t("本次观察期间尚未观察到准备结果", "No setup result observed during this observation")
	@Published private(set) var latestImportText = L10n.t("本次观察期间尚未观察到导入结果", "No import result observed during this observation")
	@Published private(set) var latestExportText = L10n.t("本次观察期间尚未观察到导出结果", "No export result observed during this observation")
	@Published private(set) var syncWarning: String?

	var localStoreText: String {
		switch localStoreState {
		case .loading: return L10n.t("正在打开本机资料库…", "Opening the local library…")
		case .durable: return L10n.t("可保存到本机", "Can save to this device")
		case .temporary: return L10n.t("临时存储，无法持久保存", "Temporary storage; changes cannot be kept")
		case .unavailable: return L10n.t("无法打开本机资料库", "The local library is unavailable")
		}
	}

	var lastLocalSaveText: String {
		if lastLocalSaveFailed { return L10n.t("最近一次本机保存失败", "The latest local save failed") }
		guard let lastLocalSave else { return L10n.t("尚未观察到本机写入", "No local write observed yet") }
		return L10n.t("本机资料库最近写入：\(ScanDateFormat.label(lastLocalSave))", "Latest local library write: \(ScanDateFormat.label(lastLocalSave))")
	}

	private var activeContainer: NSPersistentCloudKitContainer?
	private var activeCoordinator: NSPersistentStoreCoordinator?
	private var activeStoreIDs: Set<String> = []
	private var cloudContainer: CKContainer?
	private var observers: [NSObjectProtocol] = []
	private var reducer = ScanSyncReducer()
	private var accountRequest = 0
	private var accountEpoch = 0
	private var knownAccountStatus: CKAccountStatus?
	private var pendingTrashPurge: (container: NSPersistentCloudKitContainer, run: () -> Void)?

	static func remoteStateAllowsTrashPurge(hasSuccessfulImport: Bool, accountStatus: CKAccountStatus?) -> Bool {
		hasSuccessfulImport || accountStatus == .noAccount || accountStatus == .restricted
	}

	func purgeTrashWhenRemoteStateIsKnown(for container: NSPersistentCloudKitContainer, _ run: @escaping () -> Void) {
		pendingTrashPurge = (container, run)
		runPendingTrashPurge()
	}

	private func runPendingTrashPurge() {
		guard let pending = pendingTrashPurge, pending.container === activeContainer,
			Self.remoteStateAllowsTrashPurge(hasSuccessfulImport: reducer.lastSuccessfulImport != nil, accountStatus: knownAccountStatus) else { return }
		pendingTrashPurge = nil
		pending.run()
	}

	func start(container: NSPersistentCloudKitContainer) {
		let coordinator = container.persistentStoreCoordinator
		let cloudDescriptions = container.persistentStoreDescriptions.filter { $0.cloudKitContainerOptions != nil }
		let cloudURLs = Set(cloudDescriptions.compactMap { $0.url?.standardizedFileURL })
		let stores = coordinator.persistentStores.filter { store in store.url.map { cloudURLs.contains($0.standardizedFileURL) } ?? false }
		let storeIDs = Set(stores.compactMap(\.identifier))
		guard activeContainer !== container || activeStoreIDs != storeIDs else { return }
		stop()
		activeContainer = container
		activeCoordinator = coordinator
		activeStoreIDs = storeIDs
		localStoreState = PersistenceController.storeState(coordinator: coordinator)
		lastLocalSave = nil
		lastLocalSaveFailed = false
		observers.append(NotificationCenter.default.addObserver(forName: ScanSave.didPersistNotification, object: coordinator, queue: nil) { [weak self, weak coordinator] notification in
			guard let self, let coordinator, notification.object as AnyObject? === coordinator else { return }
			DispatchQueue.main.async {
				guard self.activeCoordinator === coordinator else { return }
				self.localStoreState = PersistenceController.storeState(coordinator: coordinator)
				self.lastLocalSave = Date()
				self.lastLocalSaveFailed = false
			}
		})
		observers.append(NotificationCenter.default.addObserver(forName: ScanSave.didFailNotification, object: coordinator, queue: nil) { [weak self, weak coordinator] notification in
			guard let self, let coordinator, notification.object as AnyObject? === coordinator else { return }
			DispatchQueue.main.async {
				guard self.activeCoordinator === coordinator else { return }
				self.localStoreState = PersistenceController.storeState(coordinator: coordinator)
				self.lastLocalSaveFailed = true
			}
		})
		reducer.beginObservation()
		let observerGeneration = reducer.generation
		publishEvents()
		observationStarted = true
		guard !stores.isEmpty,
			let description = cloudDescriptions.first(where: { candidate in stores.contains { $0.url?.standardizedFileURL == candidate.url?.standardizedFileURL } }),
			let containerID = description.cloudKitContainerOptions?.containerIdentifier else {
			accountStatus = L10n.t("此资料库未启用 iCloud 同步", "iCloud sync is not enabled for this library")
			return
		}
		cloudContainer = CKContainer(identifier: containerID)
		observers.append(NotificationCenter.default.addObserver(forName: NSPersistentCloudKitContainer.eventChangedNotification, object: container, queue: nil) { [weak self, weak container] notification in
			guard let self, let container, notification.object as AnyObject? === container,
				let event = notification.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey] as? NSPersistentCloudKitContainer.Event else { return }
				let snapshot = ScanCloudEventSnapshot(event: event)
			DispatchQueue.main.async { self.enqueueObserverSnapshot(snapshot, from: container, generation: observerGeneration) }
		})
		observers.append(NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: nil) { [weak self, weak container] _ in
			guard let container else { return }
			let boundary = Date()
			DispatchQueue.main.async { self?.enqueueAccountChange(from: container, generation: observerGeneration, boundary: boundary) }
		})
		Task { await refreshAccountStatus() }
	}

	func stop() {
		for observer in observers { NotificationCenter.default.removeObserver(observer) }
		observers.removeAll()
		accountRequest += 1
		activeContainer = nil
		activeCoordinator = nil
		activeStoreIDs.removeAll()
		cloudContainer = nil
		knownAccountStatus = nil
		observationStarted = false
		reducer.beginObservation()
		publishEvents()
	}

	func refreshAccountStatus() async {
		guard let cloudContainer else { return }
		accountRequest += 1
		let requestID = accountRequest
		let epoch = accountEpoch
		knownAccountStatus = nil
		accountStatus = L10n.t("正在检查 iCloud 账户…", "Checking iCloud account…")
		accountError = nil
		let value = await withCheckedContinuation { continuation in
			cloudContainer.accountStatus { status, error in continuation.resume(returning: (status, error as NSError?)) }
		}
		guard requestID == accountRequest, epoch == accountEpoch else { return }
		if let error = value.1 {
			accountStatus = L10n.t("暂时无法确定 iCloud 账户状态", "Couldn’t determine iCloud account status")
			accountError = L10n.t("账户检查失败", "Account check failed") + " (\(error.domain):\(error.code))"
			return
		}
		knownAccountStatus = value.0
		runPendingTrashPurge()
		switch value.0 {
		case .available:
			accountStatus = L10n.t("iCloud 账户可用，等待系统同步", "iCloud account is available; waiting for system sync")
		case .noAccount:
			accountStatus = L10n.t("未登录 iCloud 账户", "No iCloud account is signed in")
		case .restricted:
			accountStatus = L10n.t("iCloud 账户受到限制", "iCloud account is restricted")
		case .temporarilyUnavailable:
			accountStatus = L10n.t("iCloud 账户暂时不可用", "iCloud account is temporarily unavailable")
		case .couldNotDetermine:
			accountStatus = L10n.t("暂时无法确定 iCloud 账户状态", "Couldn’t determine iCloud account status")
		@unknown default:
			accountStatus = L10n.t("暂时无法确定 iCloud 账户状态", "Couldn’t determine iCloud account status")
		}
	}

	func accountDidChange(at boundary: Date = Date()) async {
		accountEpoch += 1
		knownAccountStatus = nil
		reducer.beginAccountEpoch(at: boundary)
		accountRequest += 1
		accountError = nil
		accountStatus = L10n.t("正在检查 iCloud 账户…", "Checking iCloud account…")
		publishEvents()
		await refreshAccountStatus()
	}

	func enqueueObserverSnapshot(_ snapshot: ScanCloudEventSnapshot, from container: NSPersistentCloudKitContainer, generation: Int) {
		Task { @MainActor [weak self, weak container] in
			guard let self, let container, self.activeContainer === container,
				self.activeStoreIDs.contains(snapshot.storeID) else { return }
			self.reducer.record(snapshot, generation: generation)
			self.publishEvents()
		}
	}

	func enqueueAccountChange(from container: NSPersistentCloudKitContainer, generation: Int, boundary: Date) {
		Task { @MainActor [weak self, weak container] in
			guard let self, let container, self.activeContainer === container,
				self.reducer.generation == generation else { return }
			await self.accountDidChange(at: boundary)
		}
	}

	#if DEBUG
	func bindForTesting(container: NSPersistentCloudKitContainer, storeID: String) {
		stop()
		activeContainer = container
		activeStoreIDs = [storeID]
		reducer.beginObservation()
		observationStarted = true
		publishEvents()
	}

	var observationGenerationForTesting: Int { reducer.generation }
	#endif

	var statusText: String {
		let active = activeEventText.isEmpty ? "" : " · " + activeEventText.joined(separator: " · ")
		return reducer.observationText(accountStatus: accountStatus) + active
	}

	func apply(_ snapshot: ScanCloudEventSnapshot) {
		guard activeStoreIDs.contains(snapshot.storeID) else { return }
		reducer.record(snapshot, generation: reducer.generation)
		publishEvents()
	}

	private func publishEvents() {
		lastSuccessfulImport = reducer.lastSuccessfulImport
		lastSuccessfulExport = reducer.lastSuccessfulExport
		activeEventText = reducer.activeEvents.map { event in
			switch event.kind {
			case .setup: return L10n.t("正在准备 iCloud", "Preparing iCloud")
			case .importData: return L10n.t("正在从 iCloud 导入", "Importing from iCloud")
			case .exportData: return L10n.t("正在向 iCloud 导出", "Exporting to iCloud")
			}
		}
		latestImportText = describe(reducer.latestImport, successDate: lastSuccessfulImport, label: L10n.t("导入", "Import"))
		latestExportText = describe(reducer.latestExport, successDate: lastSuccessfulExport, label: L10n.t("导出", "Export"))
		latestSetupText = describe(reducer.latestSetup, successDate: nil, label: L10n.t("准备", "Setup"))
		syncWarning = reducer.hasUnresolvedExportQuotaFailure
			? L10n.t("iCloud 储存空间已满，新扫描件目前只保存在这台设备上，还没有传到 iCloud。", "iCloud storage is full. New scans are saved on this device only and have not been uploaded to iCloud.")
			: nil
		runPendingTrashPurge()
	}

	private func describe(_ event: ScanCloudEventSnapshot?, successDate: Date?, label: String) -> String {
		guard let event else { return L10n.t("本次观察期间尚未观察到\(label)结果", "No \(label.lowercased()) result observed during this observation") }
		if event.isSuccessful {
			if let successDate {
				return L10n.t("本机最近\(label)：\(ScanDateFormat.label(successDate))", "This device’s latest \(label.lowercased()): \(ScanDateFormat.label(successDate))")
			}
			return L10n.t("本次观察期间已完成 iCloud 准备", "iCloud setup completed during this observation")
		}
		let failure = L10n.t("最近\(label)失败", "Latest \(label.lowercased()) failed")
		let details = event.failureReason.map { L10n.t("\(failure)：\($0)", "\(failure): \($0)") } ?? failure
		guard let successDate else { return details }
		return details + L10n.t("；此前本次观察期间成功：\(ScanDateFormat.label(successDate))", "; previous success during this observation: \(ScanDateFormat.label(successDate))")
	}
}

struct ScanSyncWarningCard: View {
	@ObservedObject private var status = ScanSyncStatus.shared

	var body: some View {
		if let warning = status.syncWarning {
			Label(warning, systemImage: "exclamationmark.icloud")
				.font(.system(size: 14))
				.foregroundColor(ScanTheme.ink)
				.frame(maxWidth: .infinity, alignment: .leading)
				.padding(16)
				.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
				.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
				.accessibilityIdentifier("library.sync.warning")
		}
	}
}
