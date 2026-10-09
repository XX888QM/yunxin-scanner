import CoreData
import SwiftUI

enum ScanAccessError: Error {
	case denied
	case authenticationInProgress
}

@MainActor
enum ScanPersistentProtection {
	static func enable(from scan: Scan, grant: ScanAccessGrant, access: ScanAccessSession, context: NSManagedObjectContext, afterPersist: () -> Void) throws {
		try access.validate(grant, scans: [scan])
		guard !scan.locked, let coordinator = context.persistentStoreCoordinator else { throw ScanAccessError.denied }
		try ScanPageTransaction.perform(coordinator: coordinator, mergingInto: [context]) { transaction in
			guard let local = try? transaction.existingObject(with: scan.objectID) as? Scan, !local.locked else { throw ScanAccessError.denied }
			local.locked = true
			local.lastUpdate = Date()
		}
		afterPersist()
	}

	static func remove(from scan: Scan, grant: ScanAccessGrant, access: ScanAccessSession, context: NSManagedObjectContext) throws {
		try access.validate(grant, scans: [scan])
		guard scan.locked, let coordinator = context.persistentStoreCoordinator else { throw ScanAccessError.denied }
		try ScanPageTransaction.perform(coordinator: coordinator, mergingInto: [context]) { transaction in
			guard let local = try? transaction.existingObject(with: scan.objectID) as? Scan, local.locked else { throw ScanAccessError.denied }
			local.locked = false
			local.lastUpdate = Date()
		}
	}
}

struct ScanAccessGrant {
	fileprivate let scanIDs: Set<UUID>
	fileprivate let lockedStates: [UUID: Bool]
	fileprivate let generation: Int
	fileprivate let sessionID: UUID

	fileprivate init(scanIDs: Set<UUID>, lockedStates: [UUID: Bool], generation: Int, sessionID: UUID) {
		self.scanIDs = scanIDs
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
				scan.id == id && !scan.isDeleted && scan.deletedAt == nil && lockedStates[id] == scan.locked
			  }) else {
			throw ScanAccessError.denied
		}
		return ScanAccessGrant(
			scanIDs: Set(ids),
			lockedStates: lockedStates,
			generation: requestGeneration,
			sessionID: sessionID
		)
	}

	func authorizeLibrary(reason: String, automatic: Bool = false) async throws {
		guard isForegroundAllowed else { throw ScanAccessError.denied }
		guard !isLibraryUnlocked() else { return }
		let requestGeneration = generation
		try await authenticateRequest(reason, automatic: automatic, generation: requestGeneration)
		if SettingsStore.shared.faceIDLockApp {
			AppState.shared.libraryUnlocked = true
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
				return !scan.isDeleted && scan.deletedAt == nil && grant.lockedStates[id] == scan.locked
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
