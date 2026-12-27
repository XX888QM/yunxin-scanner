import CoreData
import SwiftUI

enum ScanAccessError: LocalizedError {
	case denied
	case authenticationInProgress

	var errorDescription: String? {
		switch self {
		case .denied: return L10n.t("没有通过验证，或扫描件已经变化，这次没有改动资料库。", "Authentication didn’t pass or the scan changed, so the library was not modified.")
		case .authenticationInProgress: return L10n.t("正在进行验证，请先完成当前验证。", "Authentication is already in progress. Finish it first.")
		}
	}
}

@MainActor
enum ScanPersistentProtection {
	static func enable(from scan: Scan, grant: ScanAccessGrant, access: ScanAccessSession, context: NSManagedObjectContext, afterPersist: () -> Void) throws {
		try access.validate(grant, scans: [scan])
		guard !scan.locked, scan.managedObjectContext === context, let id = scan.id,
		      let coordinator = context.persistentStoreCoordinator else { throw ScanAccessError.denied }
		let objectID = scan.objectID
		try ScanPageTransaction.perform(coordinator: coordinator, mergingInto: [context]) { transaction in
			guard let local = try? transaction.existingObject(with: objectID) as? Scan,
			      local.id == id, local.deletedAt == nil, !local.locked else { throw ScanAccessError.denied }
			local.locked = true
			local.lastUpdate = Date()
		}
		afterPersist()
	}

	static func remove(from scan: Scan, grant: ScanAccessGrant, access: ScanAccessSession, context: NSManagedObjectContext) throws {
		try access.validate(grant, scans: [scan])
		guard scan.locked, scan.managedObjectContext === context, let id = scan.id,
		      let coordinator = context.persistentStoreCoordinator else { throw ScanAccessError.denied }
		let objectID = scan.objectID
		try ScanPageTransaction.perform(coordinator: coordinator, mergingInto: [context]) { transaction in
			guard let local = try? transaction.existingObject(with: objectID) as? Scan,
			      local.id == id, local.deletedAt == nil, local.locked else { throw ScanAccessError.denied }
			local.locked = false
			local.lastUpdate = Date()
		}
	}
}

struct ScanAccessGrant {
	fileprivate let scanIDs: Set<UUID>
	fileprivate let objectIDs: [UUID: NSManagedObjectID]
	fileprivate let lockedStates: [UUID: Bool]
	fileprivate let generation: Int
	fileprivate let sessionID: UUID

	fileprivate init(scanIDs: Set<UUID>, objectIDs: [UUID: NSManagedObjectID], lockedStates: [UUID: Bool], generation: Int, sessionID: UUID) {
		self.scanIDs = scanIDs
		self.objectIDs = objectIDs
		self.lockedStates = lockedStates
		self.generation = generation
		self.sessionID = sessionID
	}
}

struct OCRAccessSnapshot {
	let sessionID: UUID
	let scanID: UUID
	let scanObjectID: NSManagedObjectID
	let locked: Bool
}

enum ScanTrashAction {
	case moveToTrash, restore, permanentlyDelete

	fileprivate var reason: String {
		switch self {
		case .moveToTrash: return L10n.t("验证后将这份扫描件移到最近删除", "Authenticate to move this scan to Recently Deleted")
		case .restore: return L10n.t("验证后恢复这份扫描件", "Authenticate to restore this scan")
		case .permanentlyDelete: return L10n.t("验证后彻底删除这份扫描件", "Authenticate to permanently delete this scan")
		}
	}
}

struct ScanTrashRequest: Identifiable {
	let id = UUID()
	let action: ScanTrashAction
	let scan: Scan
	fileprivate let objectID: NSManagedObjectID
	private let scanID: UUID?
	private let locked: Bool
	private let deletedAt: Date?

	init?(_ action: ScanTrashAction, scan: Scan) {
		guard scan.managedObjectContext != nil, !scan.isDeleted, !scan.isInserted,
		      !scan.objectID.isTemporaryID else { return nil }
		let deletedAt = scan.deletedAt
		guard (deletedAt == nil) == (action == .moveToTrash) else { return nil }
		self.action = action
		self.scan = scan
		objectID = scan.objectID
		scanID = scan.id
		locked = scan.locked
		self.deletedAt = deletedAt
	}

	fileprivate func matches(_ candidate: Scan) -> Bool {
		guard candidate.managedObjectContext != nil, !candidate.isDeleted, !candidate.isInserted,
		      candidate.objectID == objectID else { return false }
		return candidate.id == scanID && candidate.locked == locked && candidate.deletedAt == deletedAt
	}
}

final class ScanTrashGrant {
	fileprivate let request: ScanTrashRequest
	fileprivate let generation: Int
	fileprivate let sessionID: UUID
	fileprivate var didCommit = false

	fileprivate init(request: ScanTrashRequest, generation: Int, sessionID: UUID) {
		self.request = request
		self.generation = generation
		self.sessionID = sessionID
	}
}

@MainActor
final class ScanAccessSession: ObservableObject {
	static let shared = ScanAccessSession(systemAuthenticate: { reason, automatic in
		await withCheckedContinuation { continuation in
			ScanAuth.unlock(reason: reason, automatic: automatic) { continuation.resume(returning: $0) }
		}
	})

	private let authenticate: (String, Bool) async -> Bool
	private let isLibraryUnlocked: () -> Bool
	let sessionID = UUID()
	private let ocrQueue: OcrQueue
	@Published private(set) var generation = 0
	private var isAuthenticating = false
	private var isForegroundAllowed = true

	init(authenticate: @escaping (String) async -> Bool, isLibraryUnlocked: @escaping () -> Bool = {
		!SettingsStore.shared.faceIDLockApp || AppState.shared.libraryUnlocked
	}, ocrQueue: OcrQueue = .shared) {
		self.authenticate = { reason, _ in await authenticate(reason) }
		self.isLibraryUnlocked = isLibraryUnlocked
		self.ocrQueue = ocrQueue
	}

	private init(systemAuthenticate: @escaping (String, Bool) async -> Bool) {
		self.authenticate = systemAuthenticate
		self.isLibraryUnlocked = { !SettingsStore.shared.faceIDLockApp || AppState.shared.libraryUnlocked }
		self.ocrQueue = .shared
	}

	func authorize(scans: [Scan], reason: String) async throws -> ScanAccessGrant {
		guard isForegroundAllowed, !scans.isEmpty else { throw ScanAccessError.denied }
		let ids = scans.compactMap(\.id)
		guard ids.count == scans.count, Set(ids).count == scans.count,
			  scans.allSatisfy({ !$0.isDeleted && $0.deletedAt == nil }) else {
			throw ScanAccessError.denied
		}
		let objectIDs = Dictionary(uniqueKeysWithValues: zip(ids, scans.map(\.objectID)))
		let lockedStates = Dictionary(uniqueKeysWithValues: zip(ids, scans.map(\.locked)))
		let requestGeneration = generation
		if !isLibraryUnlocked() || scans.contains(where: \.locked) {
			try await authenticateRequest(reason, automatic: false, generation: requestGeneration)
			if SettingsStore.shared.faceIDLockApp {
				AppState.shared.libraryUnlocked = true
			}
		}
		guard isForegroundAllowed, requestGeneration == generation,
			  zip(ids, scans).allSatisfy({ id, scan in
				scan.id == id && objectIDs[id] == scan.objectID && !scan.isDeleted && scan.deletedAt == nil && lockedStates[id] == scan.locked
			  }) else {
			throw ScanAccessError.denied
		}
		return ScanAccessGrant(
			scanIDs: Set(ids),
			objectIDs: objectIDs,
			lockedStates: lockedStates,
			generation: requestGeneration,
			sessionID: sessionID
		)
	}

	func renew(_ grant: ScanAccessGrant, scans: [Scan], reason: String) async throws -> ScanAccessGrant {
		if (try? validate(grant, scans: scans)) != nil { return grant }
		return try await authorize(scans: scans, reason: reason)
	}

	func authorizeTrash(_ request: ScanTrashRequest, using detailGrant: ScanAccessGrant? = nil) async throws -> ScanTrashGrant {
		try Task.checkCancellation()
		guard isForegroundAllowed, request.matches(request.scan) else { throw ScanAccessError.denied }
		let requestGeneration = generation
		if let detailGrant {
			guard request.action == .moveToTrash, let id = request.scan.id,
			      detailGrant.scanIDs == [id],
			      detailGrant.objectIDs[id] == request.objectID else { throw ScanAccessError.denied }
			try validate(detailGrant, scans: [request.scan])
		} else if !isLibraryUnlocked() || request.scan.locked {
			try await authenticateRequest(request.action.reason, automatic: false, generation: requestGeneration)
			try Task.checkCancellation()
			if SettingsStore.shared.faceIDLockApp {
				AppState.shared.libraryUnlocked = true
			}
		}
		guard isForegroundAllowed, requestGeneration == generation, isLibraryUnlocked(),
		      request.matches(request.scan) else { throw ScanAccessError.denied }
		return ScanTrashGrant(request: request, generation: requestGeneration, sessionID: sessionID)
	}

	func applyTrash(_ grant: ScanTrashGrant, in context: NSManagedObjectContext) throws {
		try Task.checkCancellation()
		let request = grant.request
		guard isForegroundAllowed, isLibraryUnlocked(), grant.sessionID == sessionID,
		      grant.generation == generation, !grant.didCommit, request.matches(request.scan),
		      request.scan.managedObjectContext === context,
		      let coordinator = context.persistentStoreCoordinator else { throw ScanAccessError.denied }
		try ScanPageTransaction.perform(coordinator: coordinator, mergingInto: [context]) { transaction in
			guard let scan = try? transaction.existingObject(with: request.objectID) as? Scan,
			      request.matches(scan) else { throw ScanAccessError.denied }
			switch request.action {
			case .moveToTrash: scan.moveToTrash()
			case .restore: scan.restoreFromTrash()
			case .permanentlyDelete: scan.destroyPermanently()
			}
		}
		grant.didCommit = true
	}

	func performTrash(_ request: ScanTrashRequest, using detailGrant: ScanAccessGrant? = nil, in context: NSManagedObjectContext) async -> Bool {
		do {
			let grant = try await authorizeTrash(request, using: detailGrant)
			try applyTrash(grant, in: context)
			return true
		} catch is CancellationError {
			return false
		} catch ScanAccessError.authenticationInProgress {
			return false
		} catch {
			if !Task.isCancelled, isForegroundAllowed {
				AppState.shared.presentError(.trashActionFailed)
			}
			return false
		}
	}

	func authorizeLibrary(reason: String, automatic: Bool = false) async throws {
		guard isForegroundAllowed else { throw ScanAccessError.denied }
		guard !isLibraryUnlocked() else { return }
		let requestGeneration = generation
		try await authenticateRequest(reason, automatic: automatic, generation: requestGeneration)
		if SettingsStore.shared.faceIDLockApp {
			AppState.shared.libraryUnlocked = true
		}
		ocrQueue.continueInterrupted(access: self)
	}

	func reauthenticate(reason: String) async throws {
		guard isForegroundAllowed else { throw ScanAccessError.denied }
		try await authenticateRequest(reason, automatic: false, generation: generation)
	}

	func toggle(_ flag: ReferenceWritableKeyPath<Scan, Bool>, of scan: Scan, reason: String, using detailGrant: ScanAccessGrant? = nil) async throws {
		guard flag == \.fave || flag == \.pinned,
		      let context = scan.managedObjectContext, let coordinator = context.persistentStoreCoordinator,
		      let id = scan.id, !scan.objectID.isTemporaryID else { throw ScanAccessError.denied }
		let objectID = scan.objectID
		let locked = scan.locked
		let previous = scan[keyPath: flag]
		let grant: ScanAccessGrant
		if let detailGrant { grant = detailGrant }
		else { grant = try await authorize(scans: [scan], reason: reason) }
		try Task.checkCancellation()
		try validate(grant, scans: [scan])
		guard scan[keyPath: flag] == previous else { throw ScanAccessError.denied }
		try ScanPageTransaction.perform(coordinator: coordinator, mergingInto: [context]) { transaction in
			guard let local = try? transaction.existingObject(with: objectID) as? Scan,
			      local.id == id, local.deletedAt == nil, local.locked == locked,
			      local[keyPath: flag] == previous else { throw ScanAccessError.denied }
			local[keyPath: flag].toggle()
		}
	}

	private func authenticateRequest(_ reason: String, automatic: Bool, generation requestGeneration: Int) async throws {
		guard !isAuthenticating else { throw ScanAccessError.authenticationInProgress }
		isAuthenticating = true
		defer { isAuthenticating = false }
		guard await authenticate(reason, automatic), isForegroundAllowed, requestGeneration == generation else {
			throw ScanAccessError.denied
		}
	}

	func validate(_ grant: ScanAccessGrant, scans: [Scan]) throws {
		let ids = scans.compactMap(\.id)
		guard !scans.isEmpty,
			  isForegroundAllowed,
			  grant.sessionID == sessionID,
			  grant.generation == generation,
			  isLibraryUnlocked(),
			  ids.count == scans.count,
			  Set(ids).count == scans.count,
			  Set(ids).isSubset(of: grant.scanIDs),
			  scans.allSatisfy({ scan in
				guard let id = scan.id else { return false }
				return scan.managedObjectContext != nil && !scan.isDeleted && scan.deletedAt == nil
					&& grant.objectIDs[id] == scan.objectID && grant.lockedStates[id] == scan.locked
			  }) else {
			throw ScanAccessError.denied
		}
	}

	func ocrAccess(for scan: Scan, grant: ScanAccessGrant?) throws -> OCRAccessSnapshot {
		guard let scanID = scan.id, !scan.objectID.isTemporaryID,
		      !scan.isDeleted, scan.deletedAt == nil else { throw ScanAccessError.denied }
		if let grant {
			try validate(grant, scans: [scan])
		} else {
			guard isForegroundAllowed, isLibraryUnlocked(), !scan.locked else { throw ScanAccessError.denied }
		}
		return OCRAccessSnapshot(sessionID: sessionID, scanID: scanID, scanObjectID: scan.objectID, locked: scan.locked)
	}

	func invalidate() {
		ocrQueue.cancel(sessionID: sessionID)
		generation += 1
	}

	static func shouldRevokeAccess(phase: ScenePhase, ignoringSceneLock: Bool) -> Bool {
		phase != .active && !(phase == .inactive && ignoringSceneLock)
	}

	func sceneDidChange(_ phase: ScenePhase) {
		if phase == .active {
			isForegroundAllowed = true
			ocrQueue.continueInterrupted(access: self)
		} else if Self.shouldRevokeAccess(phase: phase, ignoringSceneLock: ScanAuth.shouldIgnoreSceneLock) {
			revokeForegroundAccess()
		}
	}

	private func revokeForegroundAccess() {
		guard isForegroundAllowed else { return }
		isForegroundAllowed = false
		invalidate()
	}
}
