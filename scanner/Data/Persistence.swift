//
//  Persistence.swift
//  云鑫全能扫描
//
//  Created by Slaven Radic on 2024-09-01.
//

import CoreData
import CoreSpotlight
import UIKit

enum LocalStoreState: Equatable {
	case loading, durable, temporary, unavailable
}

/// 只把未删除、未加锁的非证件内容交给系统搜索。
final class ScanSpotlightDelegate: NSCoreDataCoreSpotlightDelegate {
	static let sharedDomainIdentifier = "com.yunxin.scanner.scans"
	var settings = ScannerSettingsDefaults.store

	override func domainIdentifier() -> String {
		Self.sharedDomainIdentifier
	}
	
	static func canIndex(_ scan: Scan, settings: UserDefaults = ScannerSettingsDefaults.store) -> Bool {
		!settings.bool(forKey: "faceIDLockApp")
			&& !scan.isDeleted && scan.deletedAt == nil && !scan.locked
			&& scan.scanCategory != .identity
	}

	static func searchableLine(_ item: ScanRecognizedItem, settings: UserDefaults = ScannerSettingsDefaults.store) -> (scan: Scan, text: String)? {
		guard !item.isDeleted, !item.isSuppressed, let capture = item.parent, !capture.isDeleted,
			  capture.deletedAt == nil, capture.ocrRevision == capture.imageRevision,
			  let scan = capture.parent, canIndex(scan, settings: settings),
			  let text = item.effectiveText else { return nil }
		return (scan, text)
	}

	override func attributeSet(for object: NSManagedObject) -> CSSearchableItemAttributeSet? {
		switch object {
		case let scan as Scan:
			guard Self.canIndex(scan, settings: settings) else { return nil }
			let attributes = CSSearchableItemAttributeSet(contentType: .content)
			attributes.title = scan.title
			attributes.contentDescription = scan.scanCategory.title
			return attributes
		case let item as ScanRecognizedItem:
			guard let (scan, text) = Self.searchableLine(item, settings: settings) else { return nil }
			let attributes = CSSearchableItemAttributeSet(contentType: .text)
			attributes.title = scan.title
			attributes.contentDescription = text
			return attributes
		default:
			return nil
		}
	}
}

/// Owns the UUID-scoped searchable index. The shared native domain is enumerated on every
/// pass so a physically deleted row is still removable; memory/work are O(visible metadata
/// and indexed item count), not image bytes. Keep this pass bounded to the current store UUID.
final class ScanSpotlightRepair: NSObject, CSSearchableIndexDelegate {
	private enum Mode: Equatable { case rebuild, cleanupOnly }
	private let coordinator: NSPersistentStoreCoordinator
	private let attributes: ScanSpotlightDelegate?
	private let settings: UserDefaults
	private let mode: Mode
	private let queue = DispatchQueue(label: "com.yunxin.scanner.spotlight-repair")
	private let queueKey = DispatchSpecificKey<UInt8>()
	private let inFlightPass = DispatchGroup()
	private let context: NSManagedObjectContext
	private let storeUUID: String?
	private let storePrefix: String?
	private let ownedDomain: String?
	private let ownedIndex: CSSearchableIndex?
	private var observers: [NSObjectProtocol] = []
	private var pendingAcknowledgements: [() -> Void] = []
	private var requestedIndex: CSSearchableIndex?
	private var dirty = false
	private var running = false
	private var passActive = false
	private var retryWork: DispatchWorkItem?
	private var retryAttempt = 0
	private var deferredPass: DispatchWorkItem?
	private var lastPassStart = -TimeInterval.infinity
	private var urgent = false
	private var walkedToken: NSPersistentHistoryToken?
	private var passSnapshot: [Int]?
	private var publishedSnapshot: [Int]?
	static let minimumPassInterval: TimeInterval = 2
	private var observedAppLock: Bool
	private var settingsRevision: UInt64 = 0
	private var passSettingsRevision: UInt64?
	private var started = false
	private var stopped = false
	#if DEBUG
	var fetchFailureForTesting: ((NSManagedObjectContext) -> Error?)?
	var afterItemsBuiltForTesting: (() -> Void)?
	var didDeleteOwnedDomainForTesting: ((String) -> Void)?
	var willIndexItemsForTesting: (([CSSearchableItem]) -> Void)?
	var enumerationFailureForTesting: ((String) -> Error?)?
	var retryScheduledForTesting: ((Int, TimeInterval) -> Void)?
	var usesStubbedIndexForTesting = false
	#endif

	init(coordinator: NSPersistentStoreCoordinator, delegate: ScanSpotlightDelegate) {
		self.coordinator = coordinator
		attributes = delegate
		settings = delegate.settings
		mode = .rebuild
		observedAppLock = delegate.settings.bool(forKey: "faceIDLockApp")
		context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		context.persistentStoreCoordinator = coordinator
		context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
		let stores = coordinator.persistentStores
		let uuid = stores.count == 1 ? stores.first.flatMap { coordinator.metadata(for: $0)[NSStoreUUIDKey] as? String } : nil
		let verifiedUUID = uuid.flatMap { UUID(uuidString: $0) == nil ? nil : $0 }
		storeUUID = verifiedUUID
		storePrefix = verifiedUUID.map { "x-coredata://\($0)/" }
		let domain = verifiedUUID.map { "com.yunxin.scanner.search.\($0)" }
		ownedDomain = domain
		ownedIndex = domain.map { CSSearchableIndex(name: $0) }
		super.init()
		queue.setSpecific(key: queueKey, value: 1)
		ownedIndex?.indexDelegate = self
	}

	private init(cleanupOnlyStoreUUID uuid: String, coordinator: NSPersistentStoreCoordinator, settings: UserDefaults) {
		self.coordinator = coordinator
		attributes = nil
		self.settings = settings
		mode = .cleanupOnly
		observedAppLock = settings.bool(forKey: "faceIDLockApp")
		context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		context.persistentStoreCoordinator = coordinator
		context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
		storeUUID = uuid
		storePrefix = "x-coredata://\(uuid)/"
		let domain = "com.yunxin.scanner.search.\(uuid)"
		ownedDomain = domain
		ownedIndex = CSSearchableIndex(name: domain)
		super.init()
		queue.setSpecific(key: queueKey, value: 1)
		ownedIndex?.indexDelegate = self
	}

	static func cleanupOnly(coordinator: NSPersistentStoreCoordinator, storeUUID: String, settings: UserDefaults = ScannerSettingsDefaults.store) -> ScanSpotlightRepair? {
		guard UUID(uuidString: storeUUID) != nil else { return nil }
		return ScanSpotlightRepair(cleanupOnlyStoreUUID: storeUUID, coordinator: coordinator, settings: settings)
	}

	func start() {
		queue.sync {
			guard !started, !stopped else { return }
			started = true
			let center = NotificationCenter.default
			if case .rebuild = mode {
				observedAppLock = settings.bool(forKey: "faceIDLockApp")
				observers.append(center.addObserver(forName: .NSManagedObjectContextDidSaveObjectIDs, object: nil, queue: nil) { [weak self] note in
					self?.contextDidSave(note)
				})
				observers.append(center.addObserver(forName: .NSPersistentStoreRemoteChange, object: coordinator, queue: nil) { [weak self] note in
					self?.remoteStoreDidChange(note)
				})
				// Some UserDefaults suites post the notification with a different object than
				// the one injected by the caller. Read the injected suite's current value instead.
				observers.append(center.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: nil) { [weak self] _ in
					self?.settingsDidChange()
				})
			}
			observers.append(center.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: nil) { [weak self] _ in
				self?.enqueueFullRebuild()
			})
			#if !WIDGET
			observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
				self?.resumePendingRebuild()
			})
			observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
				self?.resumePendingRebuild()
			})
			#endif
			dirty = true
			scheduleLocked()
		}
	}

	private func settingsDidChange() {
		let isAppLocked = settings.bool(forKey: "faceIDLockApp")
		if DispatchQueue.getSpecific(key: queueKey) != nil {
			refreshAppLockLocked(isAppLocked)
		} else {
			queue.sync { refreshAppLockLocked(isAppLocked) }
		}
	}

	private func refreshAppLockLocked(_ isAppLocked: Bool) {
		guard started, !stopped, isAppLocked != observedAppLock else { return }
		observedAppLock = isAppLocked
		settingsRevision &+= 1
		publishedSnapshot = nil
		markDirtyLocked()
	}

	@discardableResult
	func stop(timeout: TimeInterval = 25) -> Bool {
		if DispatchQueue.getSpecific(key: queueKey) == nil {
			queue.sync { stopLocked() }
			// Search/index callbacks are asynchronous; drain the active pass before callers
			// close a store or perform exact-ID test cleanup. Queries are bounded to 20 seconds.
			return inFlightPass.wait(timeout: .now() + timeout) == .success
		} else {
			stopLocked()
			return !passActive
		}
	}

	deinit { _ = stop() }

	private func stopLocked() {
		guard !stopped else { return }
		stopped = true
		started = false
		observers.forEach(NotificationCenter.default.removeObserver)
		observers.removeAll()
		retryWork?.cancel()
		retryWork = nil
		deferredPass?.cancel()
		deferredPass = nil
		dirty = false
		pendingAcknowledgements.removeAll()
		requestedIndex = nil
	}

	private var isProtectedDataAvailable: Bool {
		#if WIDGET
		false
		#else
		UIApplication.shared.isProtectedDataAvailable
		#endif
	}

	func searchableIndex(_ searchableIndex: CSSearchableIndex, reindexAllSearchableItemsWithAcknowledgementHandler acknowledgementHandler: @escaping () -> Void) {
		enqueueSystemReindex(on: searchableIndex, acknowledgementHandler: acknowledgementHandler)
	}

	func searchableIndex(_ searchableIndex: CSSearchableIndex, reindexSearchableItemsWithIdentifiers identifiers: [String], acknowledgementHandler: @escaping () -> Void) {
		// A partial request uses the same checked full pass so orphaned and neighboring items
		// cannot be missed; acknowledge only after both domains have completed successfully.
		enqueueSystemReindex(on: searchableIndex, acknowledgementHandler: acknowledgementHandler)
	}

	private func enqueueSystemReindex(on index: CSSearchableIndex, acknowledgementHandler: @escaping () -> Void) {
		queue.async { [weak self] in
			guard let self, !self.stopped else { return }
			self.pendingAcknowledgements.append(acknowledgementHandler)
			self.requestedIndex = index
			self.markDirtyLocked()
		}
	}

	private func contextDidSave(_ note: Notification) {
		guard let savedContext = note.object as? NSManagedObjectContext,
		      savedContext.persistentStoreCoordinator === coordinator,
		      let info = note.userInfo else { return }
		var identifiers = Set<NSManagedObjectID>()
		for key in [NSInsertedObjectIDsKey, NSUpdatedObjectIDsKey, NSDeletedObjectIDsKey] {
			if let ids = info[key] as? Set<NSManagedObjectID> { identifiers.formUnion(ids) }
		}
		guard !identifiers.isEmpty else { return }
		enqueueChange(coordinator.currentPersistentHistoryToken(fromStores: nil))
	}

	private func remoteStoreDidChange(_ note: Notification) {
		guard let expected = storeUUID,
		      note.userInfo?[NSStoreUUIDKey] as? String == expected else { return }
		enqueueChange(note.userInfo?[NSPersistentHistoryTokenKey] as? NSPersistentHistoryToken)
	}

	private func enqueueChange(_ token: NSPersistentHistoryToken?) {
		queue.async { [weak self] in
			guard let self, self.started, !self.stopped else { return }
			if let token, token == self.walkedToken { return }
			self.markDirtyLocked(urgent: false)
		}
	}

	private func enqueueFullRebuild() {
		queue.async { [weak self] in
			guard let self, self.started, !self.stopped else { return }
			self.markDirtyLocked()
		}
	}

	func resumePendingRebuild() {
		queue.async { [weak self] in
			guard let self, self.started, !self.stopped, self.dirty else { return }
			self.markDirtyLocked()
		}
	}

	private func markDirtyLocked(urgent isUrgent: Bool = true) {
		dirty = true
		if isUrgent { urgent = true }
		retryAttempt = 0
		retryWork?.cancel()
		retryWork = nil
		requestPassLocked()
	}

	private func requestPassLocked() {
		guard started, !stopped, !running, dirty else { return }
		let wait = urgent ? 0 : Self.minimumPassInterval - (ProcessInfo.processInfo.systemUptime - lastPassStart)
		guard wait > 0 else {
			deferredPass?.cancel()
			deferredPass = nil
			scheduleLocked()
			return
		}
		guard deferredPass == nil else { return }
		publishedSnapshot = nil
		if let ownedDomain, let ownedIndex {
			deleteOwnedDomain(ownedDomain, on: ownedIndex) { _ in }
		}
		let work = DispatchWorkItem { [weak self] in
			guard let self else { return }
			self.deferredPass = nil
			self.scheduleLocked()
		}
		deferredPass = work
		queue.asyncAfter(deadline: .now() + wait, execute: work)
	}

	private func scheduleLocked() {
		guard started, !stopped, !running, dirty else { return }
		running = true
		passActive = true
		inFlightPass.enter()
		dirty = false
		urgent = false
		lastPassStart = ProcessInfo.processInfo.systemUptime
		passSnapshot = nil
		passSettingsRevision = settingsRevision
		guard let storePrefix, let ownedDomain, let ownedIndex else {
			finishPass(NSError(domain: "com.yunxin.scanner.spotlight-repair", code: 1, userInfo: [NSLocalizedDescriptionKey: "Expected exactly one persistent store with a UUID"]))
			return
		}
		guard isProtectedDataAvailable else {
			publishedSnapshot = nil
			deleteOwnedDomain(ownedDomain, on: ownedIndex) { error in
				self.finishPass(error ?? NSError(domain: "com.yunxin.scanner.spotlight-repair", code: 2, userInfo: [NSLocalizedDescriptionKey: "Protected data is unavailable"]))
			}
			return
		}
		let targetIndex = requestedIndex ?? ownedIndex
		context.perform { [self] in
			let token = self.coordinator.currentPersistentHistoryToken(fromStores: nil)
			self.queue.sync {
				if !self.urgent { self.dirty = false }
				self.walkedToken = token
			}
			self.context.reset()
			do {
				var fingerprint = 0
				let items: [CSSearchableItem]
				if self.mode == .cleanupOnly || self.settings.bool(forKey: "faceIDLockApp") {
					items = []
				} else {
					let objectIDs = try self.allSearchableObjectIDs()
					items = try objectIDs.compactMap { id -> CSSearchableItem? in
						let object = try self.context.existingObject(with: id)
						guard let attributeSet = self.attributes?.attributeSet(for: object) else { return nil }
						let identifier = id.uriRepresentation().absoluteString
						var hasher = Hasher()
						hasher.combine(identifier)
						hasher.combine(attributeSet.title)
						hasher.combine(attributeSet.contentDescription)
						fingerprint ^= hasher.finalize()
						return CSSearchableItem(uniqueIdentifier: identifier, domainIdentifier: ownedDomain, attributeSet: attributeSet)
					}
				}
				let snapshot = [fingerprint, items.count]
				self.queue.async {
					guard self.started, !self.stopped else { self.finishPass(nil); return }
					#if DEBUG
					self.afterItemsBuiltForTesting?()
					#endif
					if case .rebuild = self.mode, self.requestedIndex == nil {
						self.passSnapshot = snapshot
						if snapshot == self.publishedSnapshot, self.currentPassMayPublishItems() {
							self.finishPass(nil)
							return
						}
					}
					self.clearSearchDomains(ownedDomain, on: ownedIndex, storePrefix: storePrefix) {
						guard case .rebuild = self.mode else { self.finishPass(nil); return }
						if targetIndex === ownedIndex {
							self.indexItems(items, on: targetIndex, completion: self.finishPass)
						} else {
							self.rebuildOwnedDomain(ownedDomain, items: items, on: targetIndex, completion: self.finishPass)
						}
					}
				}
			} catch {
				self.queue.async {
					self.clearSearchDomains(ownedDomain, on: ownedIndex, storePrefix: storePrefix) {
						self.finishPass(error)
					}
				}
			}
		}
	}

	private func clearSearchDomains(_ domain: String, on index: CSSearchableIndex, storePrefix: String, completion: @escaping () -> Void) {
		guard started, !stopped else { finishPass(nil); return }
		publishedSnapshot = nil
		let sharedDomain = attributes?.domainIdentifier() ?? ScanSpotlightDelegate.sharedDomainIdentifier
		deleteOwnedDomain(domain, on: index) { error in
			guard self.started, !self.stopped else { self.finishPass(nil); return }
			if let error { self.finishPass(error); return }
			self.cleanupLegacyIdentifiers(storePrefix: storePrefix, sharedDomain: sharedDomain) { error in
				guard self.started, !self.stopped else { self.finishPass(nil); return }
				if let error { self.finishPass(error); return }
				completion()
			}
		}
	}

	private func cleanupLegacyIdentifiers(storePrefix: String, sharedDomain: String, completion: @escaping (Error?) -> Void) {
		enumerateIdentifiers(in: sharedDomain) { result in
			guard case let .success((identifiers, _)) = result else { completion(result.error); return }
			let exactStoreIDs = identifiers.filter { $0.hasPrefix(storePrefix) }
			self.deleteExactIdentifiers(exactStoreIDs, from: CSSearchableIndex.default()) { deleteError in
				if let deleteError { completion(deleteError); return }
				self.enumerateIdentifiers(in: sharedDomain) { verifyResult in
					guard case let .success((remaining, _)) = verifyResult else { completion(verifyResult.error); return }
					let leftovers = remaining.filter { $0.hasPrefix(storePrefix) }
					guard leftovers.isEmpty else {
						completion(NSError(domain: "com.yunxin.scanner.spotlight-repair", code: 3, userInfo: [NSLocalizedDescriptionKey: "Old-domain identifiers remain after exact deletion: \(leftovers.count)"]))
						return
					}
					completion(nil)
				}
			}
		}
	}

	private func deleteOwnedDomain(_ domain: String, on index: CSSearchableIndex, completion: @escaping (Error?) -> Void) {
		#if DEBUG
		if usesStubbedIndexForTesting {
			didDeleteOwnedDomainForTesting?(domain)
			queue.async { completion(nil) }
			return
		}
		#endif
		index.deleteSearchableItems(withDomainIdentifiers: [domain]) { [weak self] error in
			guard let self else { return }
			self.queue.async {
				guard self.started, !self.stopped else { completion(nil); return }
				completion(error)
			}
		}
	}

	private enum EnumerationResult {
		case success(([String], Int))
		case failure(Error)

		var error: Error? {
			if case let .failure(error) = self { return error }
			return nil
		}
	}

	private func enumerateIdentifiers(in domain: String, completion: @escaping (EnumerationResult) -> Void) {
		#if DEBUG
		if let error = enumerationFailureForTesting?(domain) {
			completion(.failure(error))
			return
		}
		if usesStubbedIndexForTesting {
			completion(.success(([], 0)))
			return
		}
		#endif
		guard isProtectedDataAvailable else {
			completion(.failure(NSError(domain: "com.yunxin.scanner.spotlight-repair", code: 2, userInfo: [NSLocalizedDescriptionKey: "Protected data is unavailable"])))
			return
		}
		let queryContext = CSSearchQueryContext()
		queryContext.fetchAttributes = ["kMDItemTitle", "kMDItemDescription"]
		let queryString = "domainIdentifier == \"\(domain)\""
		let query = CSSearchQuery(queryString: queryString, queryContext: queryContext)
		query.protectionClasses = [.complete, .completeUnlessOpen, .completeUntilFirstUserAuthentication]
		let stateLock = NSLock()
		var identifiers: [String] = []
		var completed = false
		let timeout = DispatchWorkItem { [weak self] in
			stateLock.lock()
			guard !completed else { stateLock.unlock(); return }
			completed = true
			stateLock.unlock()
			query.cancel()
			query.foundItemsHandler = nil
			query.completionHandler = nil
			self?.queue.async {
				completion(.failure(NSError(domain: "com.yunxin.scanner.spotlight-repair", code: 4, userInfo: [NSLocalizedDescriptionKey: "Core Spotlight domain query timed out"])))
			}
		}
		queue.asyncAfter(deadline: .now() + 20, execute: timeout)
		query.foundItemsHandler = { batch in
			let batchIDs = batch.map(\.uniqueIdentifier)
			stateLock.lock()
			if !completed { identifiers.append(contentsOf: batchIDs) }
			stateLock.unlock()
		}
		query.completionHandler = { [weak self] error in
			stateLock.lock()
			guard !completed else { stateLock.unlock(); return }
			completed = true
			let collected = identifiers
			let expectedCount = Int(query.foundItemCount)
			stateLock.unlock()
			timeout.cancel()
			query.foundItemsHandler = nil
			query.completionHandler = nil
			self?.queue.async {
				if let error { completion(.failure(error)); return }
				guard collected.count == expectedCount else {
					completion(.failure(NSError(domain: "com.yunxin.scanner.spotlight-repair", code: 5, userInfo: [NSLocalizedDescriptionKey: "Core Spotlight returned \(collected.count) items but reported foundItemCount=\(expectedCount)"])))
					return
				}
				completion(.success((collected, expectedCount)))
			}
		}
		query.start()
	}

	private func currentPassMayPublishItems() -> Bool {
		let latestAppLock = settings.bool(forKey: "faceIDLockApp")
		if latestAppLock != observedAppLock {
			refreshAppLockLocked(latestAppLock)
		}
		guard !dirty,
		      let passRevision = passSettingsRevision,
		      passRevision == settingsRevision,
		      latestAppLock == observedAppLock else {
			dirty = true
			return false
		}
		return true
	}

	private func deleteExactIdentifiers(_ identifiers: [String], from index: CSSearchableIndex, completion: @escaping (Error?) -> Void) {
		guard !identifiers.isEmpty else { completion(nil); return }
		index.deleteSearchableItems(withIdentifiers: identifiers) { [weak self] error in
			guard let self else { return }
			self.queue.async {
				guard self.started, !self.stopped else { completion(nil); return }
				completion(error)
			}
		}
	}

	private func rebuildOwnedDomain(_ domain: String, items: [CSSearchableItem], on index: CSSearchableIndex, completion: @escaping (Error?) -> Void) {
		deleteOwnedDomain(domain, on: index) { error in
			if let error { completion(error); return }
			self.indexItems(items, on: index, completion: completion)
		}
	}

	private func indexItems(_ items: [CSSearchableItem], on index: CSSearchableIndex, completion: @escaping (Error?) -> Void) {
		guard started, !stopped else { completion(nil); return }
		guard !items.isEmpty else { completion(nil); return }
		guard currentPassMayPublishItems() else { completion(nil); return }
		#if DEBUG
		willIndexItemsForTesting?(items)
		if usesStubbedIndexForTesting {
			completion(nil)
			return
		}
		#endif
		index.indexSearchableItems(items) { [weak self] error in
			guard let self else { return }
			self.queue.async {
				guard self.started, !self.stopped else { completion(nil); return }
				completion(error)
			}
		}
	}

	private func finishPass(_ error: Error?) {
		queue.async { [weak self] in
			guard let self else { return }
			guard self.passActive else { return }
			self.passActive = false
			self.running = false
			self.inFlightPass.leave()
			guard self.started, !self.stopped else { return }
			if let error {
				self.dirty = true
				let retryDelays: [TimeInterval] = [1, 2, 4, 10, 30]
				let retryIndex = min(self.retryAttempt, retryDelays.count - 1)
				let delay = retryDelays[retryIndex]
				self.retryAttempt = min(self.retryAttempt + 1, retryDelays.count)
				let retry = DispatchWorkItem { [weak self] in
					guard let self, self.started, !self.stopped else { return }
					self.retryWork = nil
					self.scheduleLocked()
				}
				self.retryWork?.cancel()
				self.retryWork = retry
				self.queue.asyncAfter(deadline: .now() + delay, execute: retry)
				#if DEBUG
				self.retryScheduledForTesting?(self.retryAttempt, delay)
				#endif
				let codeError = error as NSError
				NSLog("[ScanSpotlightRepair] Rebuild deferred (domain=%@ code=%ld)", codeError.domain, codeError.code)
				return
			}
			if let passRevision = self.passSettingsRevision, passRevision != self.settingsRevision { self.dirty = true }
			self.passSettingsRevision = nil
			self.publishedSnapshot = self.dirty ? nil : self.passSnapshot
			guard !self.dirty else { self.requestPassLocked(); return }
			self.retryAttempt = 0
			self.retryWork?.cancel()
			self.retryWork = nil
			self.requestedIndex = nil
			let acknowledgements = self.pendingAcknowledgements
			self.pendingAcknowledgements.removeAll()
			acknowledgements.forEach { $0() }
		}
	}

	func allSearchableObjectIDs() throws -> Set<NSManagedObjectID> {
		#if DEBUG
		if let error = fetchFailureForTesting?(context) { throw error }
		#endif
		return try Self.allSearchableObjectIDs(in: context)
	}

	static func allSearchableObjectIDs(in context: NSManagedObjectContext) throws -> Set<NSManagedObjectID> {
		guard let coordinator = context.persistentStoreCoordinator,
		      !coordinator.persistentStores.isEmpty else {
			throw NSError(
				domain: "com.yunxin.scanner.spotlight-repair",
				code: 1,
				userInfo: [NSLocalizedDescriptionKey: "Cannot reconcile Spotlight without a loaded persistent store"]
			)
		}
		var result = Set<NSManagedObjectID>()
		for name in ["Scan", "ScanRecognizedItem"] {
			let request = NSFetchRequest<NSManagedObjectID>(entityName: name)
			request.resultType = .managedObjectIDResultType
			result.formUnion(try context.fetch(request))
		}
		return result
	}
}

struct PersistenceController {
	private static let currentModel = NSPersistentContainer(name: "scanner").managedObjectModel

	#if DEBUG && targetEnvironment(simulator) && !WIDGET
	static let shared = makeSharedController(for: ScannerUITestLaunch.configuration)

	static func makeSharedController(for configuration: ScannerUITestLaunch.Configuration) -> PersistenceController {
		switch configuration {
		case .standard:
			return PersistenceController()
		case .invalid:
			let error = NSError(domain: "com.yunxin.scanner.ui-test-configuration", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid scanner UI test launch arguments"])
			return PersistenceController(inMemory: true, storeURL: nil, cloudKitEnabled: false, configurationError: error)
		case .test(let run):
			do {
				try FileManager.default.createDirectory(at: run.rootURL, withIntermediateDirectories: true)
				return PersistenceController(inMemory: false, storeURL: run.storeURL, cloudKitEnabled: false)
			} catch {
				return PersistenceController(inMemory: true, storeURL: nil, cloudKitEnabled: false, configurationError: error as NSError)
			}
		}
	}
	#else
	static let shared = PersistenceController()
	#endif
	
	private var spotlightIndexer: ScanSpotlightDelegate?
	private var spotlightRepair: ScanSpotlightRepair?
	
	let container: NSPersistentCloudKitContainer
	/// store 打不开时为 true。此时界面要提示，而不是崩溃。
	private(set) var loadError: NSError?
	private(set) var fallbackLoadError: NSError?
	private let usesTemporaryStore: Bool
	var localStoreState: LocalStoreState {
		Self.storeState(coordinator: container.persistentStoreCoordinator, isTemporary: usesTemporaryStore, fallbackError: fallbackLoadError)
	}
	#if DEBUG && targetEnvironment(simulator) && !WIDGET
	var uiTestIsolationDiagnostics: String? {
		guard case .test(let run) = ScannerUITestLaunch.configuration else { return nil }
		let store = container.persistentStoreCoordinator.persistentStores.first
		let cloudKitDisabled = container.persistentStoreDescriptions.allSatisfy { $0.cloudKitContainerOptions == nil }
		let setupError = ScannerSettingsDefaults.store.string(forKey: "scanner.uiTestSetupError") ?? "none"
		return "run=\(run.id.uuidString);sqlite=\(store?.url?.path ?? "missing");tasks=\(ScanTaskStore.defaultRootURL.path);defaults=\(run.defaultsSuiteName);cloudKitDisabled=\(cloudKitDisabled);setupError=\(setupError)"
	}
	#endif
	
	init(inMemory: Bool = false, storeURL: URL? = nil, cloudKitEnabled: Bool = true) {
		self.init(inMemory: inMemory, storeURL: storeURL, cloudKitEnabled: cloudKitEnabled, configurationError: nil)
	}

	private init(inMemory: Bool, storeURL: URL?, cloudKitEnabled: Bool, configurationError: NSError?) {
		container = NSPersistentCloudKitContainer(name: "scanner", managedObjectModel: Self.currentModel)
		
		let description = container.persistentStoreDescriptions.first
		description?.type = NSSQLiteStoreType
		if let storeURL { description?.url = storeURL }
		description?.setOption(true as NSNumber, forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey)
		description?.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
		description?.shouldMigrateStoreAutomatically = true
		description?.shouldInferMappingModelAutomatically = true
		if !cloudKitEnabled { description?.cloudKitContainerOptions = nil }
		
		if inMemory {
			description?.url = URL(fileURLWithPath: "/dev/null")
			description?.cloudKitContainerOptions = nil
		}
		
		var failure: NSError? = configurationError
		var normalization = StoreNormalization.none
		var preflightStoreUUID: String?
		var storePreparationFailed = false
		var storeLoadFailed = false
		if let storeURL = description?.url, !inMemory {
			do {
				normalization = try Self.prepareStoreForOpening(at: storeURL, model: container.managedObjectModel, storeUUID: &preflightStoreUUID)
			} catch {
				failure = error as NSError
				storePreparationFailed = true
			}
		}
		if failure == nil {
			container.loadPersistentStores { _, error in
				failure = error as NSError?
				storeLoadFailed = error != nil
			}
		}
		loadError = failure
		
		var fallbackFailure: NSError?
		if failure != nil {
			// 打不开就退到内存库，让用户还能看到提示并联系我们，而不是每次启动都闪退。
			container.persistentStoreDescriptions.forEach {
				$0.url = URL(fileURLWithPath: "/dev/null")
				$0.cloudKitContainerOptions = nil
			}
			container.loadPersistentStores { _, error in fallbackFailure = error as NSError? }
		}
		self.fallbackLoadError = fallbackFailure
		self.usesTemporaryStore = inMemory || failure != nil
		
		container.viewContext.automaticallyMergesChangesFromParent = true
		container.viewContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
		
		if failure == nil, !inMemory, cloudKitEnabled, let description {
			spotlightIndexer = ScanSpotlightDelegate(
				forStoreWith: description,
				coordinator: container.persistentStoreCoordinator
			)
		}
		let normalizationRequired = normalization != .none
		if failure == nil, normalizationRequired, let storeURL = description?.url {
			if let error = normalizeMigratedData(restoreLegacyOCR: normalization == .legacy) {
				loadError = error
			} else {
				do { try Self.writeNormalizationMarker(for: storeURL, model: container.managedObjectModel, coordinator: container.persistentStoreCoordinator) }
				catch { loadError = error as NSError }
			}
		}
		let migrationRepairFailed = storePreparationFailed || storeLoadFailed || (failure == nil && loadError != nil && normalizationRequired)
		if migrationRepairFailed, let preflightStoreUUID {
			if let repair = ScanSpotlightRepair.cleanupOnly(coordinator: container.persistentStoreCoordinator, storeUUID: preflightStoreUUID) {
				spotlightRepair = repair
				repair.start()
			} else {
				NSLog("[ScanSpotlightRepair] Cleanup-only skipped: preflight store UUID is invalid")
			}
		} else if migrationRepairFailed {
			NSLog("[ScanSpotlightRepair] Cleanup-only skipped: preflight store UUID was unavailable")
		}
		if failure == nil, loadError == nil, !inMemory, cloudKitEnabled, let spotlightIndexer {
			spotlightRepair = ScanSpotlightRepair(coordinator: container.persistentStoreCoordinator, delegate: spotlightIndexer)
			spotlightRepair?.start()
			#if !WIDGET
			Task { @MainActor [self] in
				ScanSyncStatus.shared.start(container: container)
				ScanSyncStatus.shared.purgeTrashWhenRemoteStateIsKnown(for: container) {
					Task {
						do { try await purgeExpiredTrash() }
						catch {
							let failure = error as NSError
							NSLog("[ScanTrash] Cleanup deferred (domain=%@ code=%ld)", failure.domain, failure.code)
						}
					}
				}
			}
			#endif
		}
		#if !WIDGET
		if failure == nil, loadError == nil, !inMemory, !normalizationRequired, let storeURL = description?.url {
			DispatchQueue.global(qos: .utility).async { Self.removeMigrationBackups(for: storeURL) }
		}
		#endif
	}

	static func storeState(coordinator: NSPersistentStoreCoordinator, isTemporary: Bool = false, fallbackError: NSError? = nil) -> LocalStoreState {
		let stores = coordinator.persistentStores
		guard !stores.isEmpty else { return fallbackError == nil ? .loading : .unavailable }
		if isTemporary { return .temporary }
		let hasWritableSQLite = stores.contains { store in
			guard let url = store.url else { return false }
			return store.type == NSSQLiteStoreType && !store.isReadOnly && url.standardizedFileURL.path != "/dev/null"
		}
		return hasWritableSQLite ? .durable : .unavailable
	}

	static func canDurablySave(_ context: NSManagedObjectContext) -> Bool {
		guard context.parent == nil, let coordinator = context.persistentStoreCoordinator else { return false }
		return storeState(coordinator: coordinator) == .durable
	}

	private enum StoreNormalization { case none, identifiersOnly, legacy }

	private static func prepareStoreForOpening(at storeURL: URL, model: NSManagedObjectModel, storeUUID: inout String?) throws -> StoreNormalization {
		let version = model.versionIdentifiers.first.map { String(describing: $0) } ?? "current"
		guard FileManager.default.fileExists(atPath: storeURL.path) else { return .identifiersOnly }
		let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(ofType: NSSQLiteStoreType, at: storeURL)
		storeUUID = metadata[NSStoreUUIDKey] as? String
		let modelMigrationRequired = !model.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata)
		if modelMigrationRequired {
			try createMigrationBackup(at: storeURL, version: version)
		}
		guard let storeID = storeUUID else { return .legacy }
		func normalized(_ version: String) throws -> Bool {
			let markerURL = normalizationMarkerURL(for: storeURL, version: version)
			do {
				return try Data(contentsOf: markerURL) == Data(normalizationMarker(version: version, storeID: storeID).utf8)
			} catch let error as CocoaError where error.code == .fileReadNoSuchFile {
				return false
			}
		}
		if !modelMigrationRequired, try normalized(version) { return .none }
		return try normalized("v2") ? .identifiersOnly : .legacy
	}

	private static func createMigrationBackup(at storeURL: URL, version: String) throws {
		let directory = storeURL.deletingLastPathComponent()
		let originalName = storeURL.deletingPathExtension().lastPathComponent
		let fileExtension = storeURL.pathExtension.isEmpty ? "sqlite" : storeURL.pathExtension
		removeMigrationBackups(for: storeURL, incompleteOnly: true)
		let uniqueName = "\(originalName).pre-migration-\(version)-\(UUID().uuidString).\(fileExtension)"
		let backupURL = directory.appendingPathComponent(uniqueName)
		let supportDirectory = directory.appendingPathComponent(".\(backupURL.deletingPathExtension().lastPathComponent)_SUPPORT", isDirectory: true)
		guard !FileManager.default.fileExists(atPath: backupURL.path),
			!FileManager.default.fileExists(atPath: backupURL.path + "-wal"),
			!FileManager.default.fileExists(atPath: backupURL.path + "-shm"),
			!FileManager.default.fileExists(atPath: backupURL.path + "-journal"),
			!FileManager.default.fileExists(atPath: supportDirectory.path) else {
			throw CocoaError(.fileWriteFileExists)
		}
		let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(ofType: NSSQLiteStoreType, at: storeURL)
		guard let sourceModel = NSManagedObjectModel.mergedModel(from: [Bundle(for: Scan.self)], forStoreMetadata: metadata) else {
			throw CocoaError(.persistentStoreIncompatibleVersionHash)
		}
		let coordinator = NSPersistentStoreCoordinator(managedObjectModel: sourceModel)
		defer {
			for store in coordinator.persistentStores { try? coordinator.remove(store) }
		}
		let sourceStore = try coordinator.addPersistentStore(
			ofType: NSSQLiteStoreType,
			configurationName: nil,
			at: storeURL,
			options: [NSReadOnlyPersistentStoreOption: true]
		)
		let incompleteMarker = directory.appendingPathComponent(uniqueName + ".incomplete")
		do {
			try Data().write(to: incompleteMarker)
			// Read-only migration honors file protection at creation; DELETE avoids weaker WAL/SHM artifacts.
			let backupStore = try coordinator.migratePersistentStore(
				sourceStore,
				to: backupURL,
				options: [
					NSPersistentStoreFileProtectionKey: FileProtectionType.complete,
					NSSQLitePragmasOption: ["journal_mode": "DELETE"]
				],
				type: .sqlite
			)
			try coordinator.remove(backupStore)
			try protectMigrationBackup(backupURL, sourceURL: storeURL, supportDirectory: supportDirectory)
			try FileManager.default.removeItem(at: incompleteMarker)
		} catch {
			removeMigrationBackupFiles(named: uniqueName, in: directory)
			throw error
		}
	}

	static func removeMigrationBackups(for storeURL: URL, incompleteOnly: Bool = false) {
		let directory = storeURL.deletingLastPathComponent()
		let prefix = "\(storeURL.deletingPathExtension().lastPathComponent).pre-migration-v"
		let suffix = "." + (storeURL.pathExtension.isEmpty ? "sqlite" : storeURL.pathExtension)
		guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
		for name in names where name.hasPrefix(prefix) {
			let incomplete = name.hasSuffix(".incomplete")
			guard incomplete || !incompleteOnly else { continue }
			let backup = incomplete ? String(name.dropLast(".incomplete".count)) : name
			guard backup.hasSuffix(suffix) else { continue }
			let parts = backup.dropFirst(prefix.count).dropLast(suffix.count).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
			guard parts.count == 2, UInt(parts[0]) != nil, UUID(uuidString: String(parts[1])) != nil,
				  let attributes = try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(name).path),
				  attributes[.type] as? FileAttributeType == .typeRegular else { continue }
			removeMigrationBackupFiles(named: backup, in: directory)
		}
	}

	private static func removeMigrationBackupFiles(named backupName: String, in directory: URL) {
		let supportName = ".\((backupName as NSString).deletingPathExtension)_SUPPORT"
		for name in [backupName + "-wal", backupName + "-shm", backupName + "-journal", supportName, backupName, backupName + ".incomplete"] {
			try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
		}
	}

	private static func protectMigrationBackup(_ backupURL: URL, sourceURL: URL, supportDirectory: URL) throws {
		let fileManager = FileManager.default
		let backupRoot = backupURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
		var targets = [backupURL]
		for suffix in ["-wal", "-shm", "-journal"] {
			let sidecar = URL(fileURLWithPath: backupURL.path + suffix)
			if fileManager.fileExists(atPath: sidecar.path) { targets.append(sidecar) }
		}
		if fileManager.fileExists(atPath: supportDirectory.path) {
			let supportAttributes = try fileManager.attributesOfItem(atPath: supportDirectory.path)
			guard supportAttributes[.type] as? FileAttributeType == .typeDirectory else {
				throw CocoaError(.fileReadCorruptFile)
			}
			targets.append(supportDirectory)
			var enumerationError: Error?
			guard let enumerator = fileManager.enumerator(at: supportDirectory, includingPropertiesForKeys: nil, options: [], errorHandler: { _, error in
				enumerationError = error
				return false
			}) else {
				throw CocoaError(.fileReadUnknown)
			}
			for case let item as URL in enumerator { targets.append(item) }
			if let enumerationError { throw enumerationError }
		}

		let sourceSupportDirectory = sourceURL.deletingLastPathComponent().appendingPathComponent(".\(sourceURL.deletingPathExtension().lastPathComponent)_SUPPORT", isDirectory: true)
		for target in targets {
			guard try target.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
				throw CocoaError(.fileReadNoPermission)
			}
			let resolved = target.resolvingSymlinksInPath().standardizedFileURL
			guard resolved.path.hasPrefix(backupRoot.path + "/") else { throw CocoaError(.fileReadNoPermission) }
			let attributes = try fileManager.attributesOfItem(atPath: target.path)
			guard let type = attributes[.type] as? FileAttributeType,
				type == .typeRegular || type == .typeDirectory else {
				throw CocoaError(.fileReadNoPermission)
			}
			if type == .typeRegular {
				guard let linkCount = attributes[.referenceCount] as? NSNumber, linkCount.intValue == 1 else {
					throw CocoaError(.fileReadNoPermission)
				}
				let sourceFile: URL?
				if target.path == backupURL.path { sourceFile = sourceURL }
				else if target.path.hasPrefix(backupURL.path + "-") {
					sourceFile = URL(fileURLWithPath: sourceURL.path + target.path.dropFirst(backupURL.path.count))
				} else {
					let relativePath = target.path.dropFirst(supportDirectory.path.count)
					let candidate = URL(fileURLWithPath: sourceSupportDirectory.path + relativePath)
					sourceFile = fileManager.fileExists(atPath: candidate.path) ? candidate : nil
				}
				if let sourceFile, fileManager.fileExists(atPath: sourceFile.path) {
					let sourceAttributes = try fileManager.attributesOfItem(atPath: sourceFile.path)
					if attributes[.systemNumber] as? NSNumber == sourceAttributes[.systemNumber] as? NSNumber,
						attributes[.systemFileNumber] as? NSNumber == sourceAttributes[.systemFileNumber] as? NSNumber {
						throw CocoaError(.fileReadNoPermission)
					}
				}
			}
			try fileManager.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: target.path)
			#if !targetEnvironment(simulator)
			let updated = try fileManager.attributesOfItem(atPath: target.path)
			guard let protection = updated[.protectionKey] as? String,
				FileProtectionType(rawValue: protection) == .complete else {
				throw CocoaError(.fileWriteUnknown)
			}
			#endif
		}
	}

	private static func normalizationMarkerURL(for storeURL: URL, version: String) -> URL {
		storeURL.appendingPathExtension("normalized-\(version)")
	}

	private static func normalizationMarker(version: String, storeID: String) -> String {
		"\(version)\n\(storeID)"
	}

	private static func writeNormalizationMarker(for storeURL: URL, model: NSManagedObjectModel, coordinator: NSPersistentStoreCoordinator) throws {
		guard let store = coordinator.persistentStores.first,
			  let storeID = coordinator.metadata(for: store)[NSStoreUUIDKey] as? String else {
			throw CocoaError(.persistentStoreSave)
		}
		let version = model.versionIdentifiers.first.map { String(describing: $0) } ?? "current"
		let data = Data(normalizationMarker(version: version, storeID: storeID).utf8)
		try data.write(to: normalizationMarkerURL(for: storeURL, version: version), options: .atomic)
	}

	private func normalizeMigratedData(restoreLegacyOCR: Bool) -> NSError? {
		let context = container.viewContext
		var failure: NSError?
		context.performAndWait {
			let request = Scan.fetchRequest()
			let scans: [Scan]
			do { scans = try context.fetch(request) }
			catch { failure = error as NSError; return }
			var changed = false
			for scan in scans {
				if scan.id == nil { scan.id = UUID(); changed = true }
				for capture in scan.captures as? Set<ScanCapture> ?? [] {
					if capture.id == nil { capture.id = UUID(); changed = true }
					if restoreLegacyOCR, capture.imageRevision == 0, capture.ocrRevision < 0, !capture.recognizedItemsArray.isEmpty {
						capture.ocrRevision = capture.imageRevision
						changed = true
					}
					for item in capture.recognizedItemsArray where item.id == nil {
						item.id = UUID()
						changed = true
					}
				}
			}
			if changed {
				do { try context.save() }
				catch { failure = error as NSError; context.rollback() }
			}
		}
		return failure
	}
	
	static func trashExpirationCutoff(asOf date: Date = Date()) -> Date {
		date.addingTimeInterval(-30 * 24 * 60 * 60)
	}

	/// 保留过期单页的删除记录，防止导入恢复时重新创建已删除页。
	func purgeExpiredTrash(asOf date: Date = Date()) async throws {
		guard loadError == nil, localStoreState == .durable else { return }
		let cutoff = Self.trashExpirationCutoff(asOf: date)
		let context = container.newBackgroundContext()
		try await context.perform {
			context.mergePolicy = NSErrorMergePolicy
			context.stalenessInterval = 0
			let request = Scan.fetchRequest()
			request.predicate = NSPredicate(format: "deletedAt != nil AND deletedAt < %@", cutoff as NSDate)
			for scan in try context.fetch(request) {
				context.refresh(scan, mergeChanges: false)
				guard let deletedAt = scan.deletedAt, deletedAt < cutoff else { continue }
				context.delete(scan)
			}
			if context.hasChanges { try context.save() }
			context.reset()

			let pages = ScanCapture.fetchRequest()
			pages.predicate = NSPredicate(
				format: "deletedAt != nil AND deletedAt < %@ AND (imageData != nil OR thumbnailData != nil OR recognizedItems.@count > 0)", cutoff as NSDate
			)
			pages.fetchLimit = 32
			while true {
				let expiredPages = try context.fetch(pages)
				guard !expiredPages.isEmpty else { break }
				for page in expiredPages {
					guard let deletedAt = page.deletedAt, deletedAt < cutoff else { continue }
					page.imageData = nil
					page.thumbnailData = nil
					(page.recognizedItems as? Set<ScanRecognizedItem> ?? []).forEach(context.delete)
				}
				guard context.hasChanges else { break }
				try context.save()
				context.reset()
			}
		}
	}
	
	func scanFromUri(_ uri: URL) -> Scan? {
		guard let objectID = container.viewContext.persistentStoreCoordinator?.managedObjectID(forURIRepresentation: uri),
			  let scan = try? container.viewContext.existingObject(with: objectID) as? Scan,
			  ScanSpotlightDelegate.canIndex(scan)
		else {
			return nil
		}
		return scan
	}
	
	func recognizedItemFromUri(_ uri: URL) -> ScanRecognizedItem? {
		guard let objectID = container.viewContext.persistentStoreCoordinator?.managedObjectID(forURIRepresentation: uri),
			  let item = try? container.viewContext.existingObject(with: objectID) as? ScanRecognizedItem,
			  ScanSpotlightDelegate.searchableLine(item) != nil
		else {
			return nil
		}
		return item
	}
	
	static var preview: PersistenceController = {
		let result = PersistenceController(inMemory: true)
		let viewContext = result.container.viewContext
		for _ in 0..<2 {
			let newScan = Scan(context: viewContext)
			newScan.timestamp = Date()
			for _ in 0..<4 {
				let newPage = ScanCapture(context: viewContext)
				newPage.timestamp = Date()
				for index in 0..<3 {
					let newItem = ScanRecognizedItem(context: viewContext)
					newItem.timestamp = Date()
					newItem.transcript = "Transcript \(index)"
				}
			}
		}
		try? viewContext.save()
		return result
	}()
	
}
