import CoreData
import XCTest
@testable import scanner

@MainActor
final class ScanAccessTests: XCTestCase {
	private func makeScan(locked: Bool = false) throws -> (PersistenceController, Scan) {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let scan = try ScanTestFixture(context: persistence.container.viewContext).makeScan(locked: locked)
		return (persistence, scan)
	}

	func testCancelledAuthenticationLeavesContentUntouchedAndCanRetry() async throws {
		let (persistence, scan) = try makeScan(locked: true)
		let sourcePages = scan.activeCaptures.map(\.objectID)
		var authenticationResults = [false, true]
		let session = ScanAccessSession(authenticate: { _ in
			guard !authenticationResults.isEmpty else { return false }
			return authenticationResults.removeFirst()
		}, isLibraryUnlocked: { true })
		await XCTAssertThrowsErrorAsync {
			try await session.authorize(scans: [scan], reason: "测试")
		}
		XCTAssertTrue(scan.locked)
		XCTAssertEqual(scan.activeCaptures.map(\.objectID), sourcePages)
		let retryGrant = try await session.authorize(scans: [scan], reason: "重试")
		XCTAssertNoThrow(try session.validate(retryGrant, scans: [scan]), "A canceled request must leave the session available for a real retry.")
		XCTAssertTrue(scan.locked, "Successful retry does not unlock or mutate the protected scan itself.")
		withExtendedLifetime(persistence) {}
	}

	func testRemovingPersistentProtectionSavesAcrossSQLiteReopen() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(locked: true)
		let scanID = try XCTUnwrap(scan.id)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "remove persistent protection")
		try ScanPersistentProtection.remove(from: scan, grant: grant, access: access, context: context)
		let reopened = database.reopen()
		defer {
			let coordinator = reopened.container.persistentStoreCoordinator
			for store in coordinator.persistentStores { try? coordinator.remove(store) }
		}
		let request = Scan.fetchRequest()
		request.predicate = NSPredicate(format: "id == %@", scanID as CVarArg)
		XCTAssertFalse(try XCTUnwrap(reopened.container.viewContext.fetch(request).first).locked)
	}

	func testFirstTimeProtectionPersistsAndClearsAccessAfterTheGrantBecomesStale() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(locked: false)
		let scanID = try XCTUnwrap(scan.id)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "enable persistent protection")
		let generationBeforeCleanup = access.generation
		var cleanupCount = 0

		XCTAssertNoThrow(try ScanPersistentProtection.enable(from: scan, grant: grant, access: access, context: context) {
			cleanupCount += 1
			access.invalidate()
		}, "The production first-lock seam must not validate the old unlocked-state grant after saving locked=true.")
		XCTAssertTrue(scan.locked)
		XCTAssertEqual(cleanupCount, 1, "Successful first lock must clear local presentation and close exactly once.")
		XCTAssertEqual(access.generation, generationBeforeCleanup + 1, "Successful cleanup must revoke the grant session.")
		XCTAssertThrowsError(try access.validate(grant, scans: [scan]), "The old grant is expected to be stale after the lock transition.")

		let reopened = database.reopen()
		defer {
			for store in reopened.container.persistentStoreCoordinator.persistentStores {
				try? reopened.container.persistentStoreCoordinator.remove(store)
			}
		}
		let request = Scan.fetchRequest()
		request.predicate = NSPredicate(format: "id == %@", scanID as CVarArg)
		XCTAssertTrue(try XCTUnwrap(reopened.container.viewContext.fetch(request).first).locked)
	}

	func testFirstTimeProtectionSaveFailureRetainsUnlockedStateAndDoesNotCleanup() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(locked: false)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "first-lock save failure")
		var cleanupCount = 0
		ScanPageTransaction.beforeSaveForTesting = { throw CocoaError(.fileWriteUnknown) }
		defer { ScanPageTransaction.beforeSaveForTesting = nil }

		XCTAssertThrowsError(try ScanPersistentProtection.enable(from: scan, grant: grant, access: access, context: context) {
			cleanupCount += 1
			access.invalidate()
		})
		XCTAssertFalse(scan.locked)
		XCTAssertEqual(cleanupCount, 0, "Failed durable locking must not revoke the still-valid open-state grant or close the detail.")
		XCTAssertNoThrow(try access.validate(grant, scans: [scan]))
	}

	func testRemovingPersistentProtectionRejectsDeniedOrStaleAuthorization() async throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let scan = try ScanTestFixture(context: persistence.container.viewContext).makeScan(locked: true)
		let denied = ScanAccessSession(authenticate: { _ in false }, isLibraryUnlocked: { true })
		await XCTAssertThrowsErrorAsync { try await denied.authorize(scans: [scan], reason: "denied") }
		XCTAssertTrue(scan.locked)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "stale")
		access.invalidate()
		XCTAssertThrowsError(try ScanPersistentProtection.remove(from: scan, grant: grant, access: access, context: persistence.container.viewContext))
		XCTAssertTrue(scan.locked)
	}

	func testRemovingPersistentProtectionPreservesLockWhenDurableSaveFails() async throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let scan = try ScanTestFixture(context: persistence.container.viewContext).makeScan(locked: true)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "save failure")
		ScanPageTransaction.beforeSaveForTesting = { throw CocoaError(.fileWriteUnknown) }
		defer { ScanPageTransaction.beforeSaveForTesting = nil }
		XCTAssertThrowsError(try ScanPersistentProtection.remove(from: scan, grant: grant, access: access, context: persistence.container.viewContext))
		let fetch = Scan.fetchRequest()
		XCTAssertTrue(try XCTUnwrap(persistence.container.viewContext.fetch(fetch).first).locked)
	}

	func testBackgroundRevokesGrant() async throws {
		let (persistence, scan) = try makeScan(locked: true)
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "测试")
		session.sceneDidChange(.background)
		session.sceneDidChange(.active)
		XCTAssertThrowsError(try session.validate(grant, scans: [scan]))
		XCTAssertTrue(scan.locked)
		withExtendedLifetime(persistence) {}
	}

	func testExportAccessPolicyRetainsAuthenticationInactiveButNeverBackground() {
		XCTAssertFalse(ScanAccessSession.shouldRevokeAccess(phase: .active, ignoringSceneLock: false))
		XCTAssertFalse(ScanAccessSession.shouldRevokeAccess(phase: .inactive, ignoringSceneLock: true), "A successful system authentication may return before the scene becomes active.")
		XCTAssertTrue(ScanAccessSession.shouldRevokeAccess(phase: .inactive, ignoringSceneLock: false))
		XCTAssertTrue(ScanAccessSession.shouldRevokeAccess(phase: .background, ignoringSceneLock: true), "Authentication grace must never preserve background access.")
	}

	func testAuthenticationResultDuringInactiveSurvivesActiveButNotBackground() async throws {
		ScanLockGate.resetForTests()
		defer { ScanLockGate.resetForTests() }
		let (persistence, scan) = try makeScan(locked: true)
		var authenticationCount = 0
		var session: ScanAccessSession!
		session = ScanAccessSession(authenticate: { _ in
			authenticationCount += 1
			XCTAssertTrue(ScanLockGate.beginUnlock(automatic: false))
			session.sceneDidChange(.inactive)
			ScanLockGate.finishUnlock(success: true)
			return true
		}, isLibraryUnlocked: { true })
		defer { session.invalidate(); session = nil }
		let grant = try await session.authorize(scans: [scan], reason: "system authentication completion")
		XCTAssertFalse(ScanAccessSession.shouldRevokeAccess(phase: .inactive, ignoringSceneLock: ScanAuth.shouldIgnoreSceneLock))
		session.sceneDidChange(.active)
		XCTAssertNoThrow(try session.validate(grant, scans: [scan]))
		XCTAssertEqual(authenticationCount, 1)
		session.sceneDidChange(.background)
		session.sceneDidChange(.active)
		XCTAssertThrowsError(try session.validate(grant, scans: [scan]))
		withExtendedLifetime(persistence) {}
	}

	func testPackagePickerHidesTitlesForRevokedExpandedOrBackgroundGrant() async throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let fixture = ScanTestFixture(context: persistence.container.viewContext)
		let first = try fixture.makeScan()
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [first], reason: "package picker test")
		XCTAssertTrue(ScanPackageSourceAccess.mayDisplayTitles(scans: [first], grant: grant, access: access, foreground: true))
		let expanded = try fixture.makeScan()
		XCTAssertFalse(ScanPackageSourceAccess.mayDisplayTitles(scans: [first, expanded], grant: grant, access: access, foreground: true))
		access.invalidate()
		XCTAssertFalse(ScanPackageSourceAccess.mayDisplayTitles(scans: [first], grant: grant, access: access, foreground: true))
		let refreshedGrant = try await access.authorize(scans: [first], reason: "package picker refresh")
		access.sceneDidChange(.background)
		XCTAssertFalse(ScanPackageSourceAccess.mayDisplayTitles(scans: [first], grant: refreshedGrant, access: access, foreground: true))
		XCTAssertFalse(ScanPackageSourceAccess.mayDisplayTitles(scans: [first], grant: refreshedGrant, access: access, foreground: false))
		withExtendedLifetime(persistence) {}
	}

	func testDeletedOrNewlyLockedSourceInvalidatesGrant() async throws {
		let (persistence, scan) = try makeScan()
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "测试")
		scan.locked = true
		XCTAssertThrowsError(try session.validate(grant, scans: [scan]))
		XCTAssertTrue(scan.locked)
		let deletedGrant = try await session.authorize(scans: [scan], reason: "测试")
		persistence.container.viewContext.delete(scan)
		XCTAssertThrowsError(try session.validate(deletedGrant, scans: [scan]))
		withExtendedLifetime(persistence) {}
	}

	func testGrantAllowsSubsetButRejectsExpansion() async throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let fixture = ScanTestFixture(context: persistence.container.viewContext)
		let first = try fixture.makeScan()
		let second = try fixture.makeScan()
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [first, second], reason: "测试")
		XCTAssertNoThrow(try session.validate(grant, scans: [first]))
		let third = try fixture.makeScan()
		XCTAssertThrowsError(try session.validate(grant, scans: [first, third]))
		withExtendedLifetime(persistence) {}
	}

	func testGrantCannotCrossSessions() async throws {
		let (persistence, scan) = try makeScan()
		let first = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let second = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await first.authorize(scans: [scan], reason: "测试")
		XCTAssertThrowsError(try second.validate(grant, scans: [scan]))
		withExtendedLifetime(persistence) {}
	}

	func testEmptyAuthorizationIsRejected() async throws {
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		await XCTAssertThrowsErrorAsync {
			try await session.authorize(scans: [], reason: "测试")
		}
	}

	func testGlobalLockRequiresAuthenticationAndUnlockedLibraryDoesNot() async throws {
		let (persistence, scan) = try makeScan()
		var libraryUnlocked = false
		var authenticationCount = 0
		let lockedSession = ScanAccessSession(authenticate: { _ in
			authenticationCount += 1
			libraryUnlocked = true
			return true
		}, isLibraryUnlocked: { libraryUnlocked })
		let grant = try await lockedSession.authorize(scans: [scan], reason: "测试")
		XCTAssertEqual(authenticationCount, 1)
		XCTAssertNoThrow(try lockedSession.validate(grant, scans: [scan]))

		let openSession = ScanAccessSession(authenticate: { _ in XCTFail("No authentication expected"); return false }, isLibraryUnlocked: { true })
		let openGrant = try await openSession.authorize(scans: [scan], reason: "测试")
		XCTAssertNoThrow(try openSession.validate(openGrant, scans: [scan]))
		withExtendedLifetime(persistence) {}
	}

	func testSecondRequestDuringAuthenticationFailsPromptly() async throws {
		let (persistence, scan) = try makeScan(locked: true)
		var continuation: CheckedContinuation<Bool, Never>?
		let authenticationStarted = expectation(description: "first authentication is actually in progress")
		let session = ScanAccessSession(authenticate: { _ in
			await withCheckedContinuation {
				continuation = $0
				authenticationStarted.fulfill()
			}
		}, isLibraryUnlocked: { true })
		let first = Task { try await session.authorize(scans: [scan], reason: "测试") }
		await fulfillment(of: [authenticationStarted], timeout: 3)
		do {
			_ = try await session.authorize(scans: [scan], reason: "第二次")
			XCTFail("Concurrent authentication should be rejected")
		} catch ScanAccessError.authenticationInProgress {
		} catch {
			XCTFail("Expected authenticationInProgress, got \(error)")
		}
		continuation?.resume(returning: true)
		_ = try await first.value
		withExtendedLifetime(persistence) {}
	}

	func testLateAuthenticationCannotMintGrantAfterInvalidation() async throws {
		let (persistence, scan) = try makeScan(locked: true)
		var continuation: CheckedContinuation<Bool, Never>?
		let authenticationStarted = expectation(description: "authentication reached the held continuation")
		let session = ScanAccessSession(authenticate: { _ in
			await withCheckedContinuation {
				continuation = $0
				authenticationStarted.fulfill()
			}
		}, isLibraryUnlocked: { true })
		let request = Task { try await session.authorize(scans: [scan], reason: "测试") }
		await fulfillment(of: [authenticationStarted], timeout: 3)
		session.invalidate()
		continuation?.resume(returning: true)
		await XCTAssertThrowsErrorAsync { try await request.value }
		XCTAssertTrue(scan.locked)
		withExtendedLifetime(persistence) {}
	}

	func testSystemAuthenticationSuccessAfterBackgroundIsRejected() {
		ScanLockGate.resetForTests()
		XCTAssertTrue(ScanLockGate.beginUnlock(automatic: false))
		let requestGeneration = ScanLockGate.generation
		ScanLockGate.markLocked()
		XCTAssertFalse(ScanLockGate.finishUnlock(success: true, expectedGeneration: requestGeneration))
		XCTAssertFalse(ScanLockGate.shouldIgnoreSceneLock)
	}

	func testBackgroundBlocksNewGrantsUntilSceneIsActive() async throws {
		let (persistence, scan) = try makeScan()
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		session.sceneDidChange(.background)
		await XCTAssertThrowsErrorAsync {
			try await session.authorize(scans: [scan], reason: "后台")
		}
		session.sceneDidChange(.active)
		let grant = try await session.authorize(scans: [scan], reason: "前台")
		XCTAssertNoThrow(try session.validate(grant, scans: [scan]))
		withExtendedLifetime(persistence) {}
	}

	func testAuthenticationInactiveDoesNotRevokeForegroundGrant() async throws {
		let (persistence, scan) = try makeScan()
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "测试")
		ScanLockGate.resetForTests()
		XCTAssertTrue(ScanLockGate.beginUnlock(automatic: false))
		session.sceneDidChange(.inactive)
		XCTAssertNoThrow(try session.validate(grant, scans: [scan]))
		ScanLockGate.finishUnlock(success: false)
		withExtendedLifetime(persistence) {}
	}

	func testOrdinaryInactiveRevokesForegroundGrant() async throws {
		let (persistence, scan) = try makeScan()
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "测试")
		session.sceneDidChange(.inactive)
		XCTAssertThrowsError(try session.validate(grant, scans: [scan]))
		session.sceneDidChange(.active)
		let refreshed = try await session.authorize(scans: [scan], reason: "返回前台")
		XCTAssertNoThrow(try session.validate(refreshed, scans: [scan]))
		withExtendedLifetime(persistence) {}
	}

	func testInactiveGrantReauthorizesOrdinaryScanEvenWhenRevealedIsTrue() async throws {
		let (persistence, scan) = try makeScan()
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		var grant = try await session.authorize(scans: [scan], reason: "打开")
		let revealed = true
		session.sceneDidChange(.inactive)
		let hasCurrentAccess = (try? session.validate(grant, scans: [scan])) != nil
		XCTAssertFalse(hasCurrentAccess)
		let shouldReauthorize = ScanDetailView.shouldAuthorizeOnForeground(phase: .active, hasCurrentAccess: hasCurrentAccess)
		XCTAssertTrue(shouldReauthorize, "过期 grant 不能由旧 revealed 状态拦住重新授权")
		if shouldReauthorize {
			session.sceneDidChange(.active)
			grant = try await session.authorize(scans: [scan], reason: "返回前台")
		}
		XCTAssertTrue(revealed)
		XCTAssertNoThrow(try session.validate(grant, scans: [scan]))
		withExtendedLifetime(persistence) {}
	}

	func testMixedLockedAndUnlockedBatchAuthorizesSelectedSourcesOnce() async throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let fixture = ScanTestFixture(context: persistence.container.viewContext)
		let ordinary = try fixture.makeScan()
		let locked = try fixture.makeScan(locked: true)
		var authenticationCount = 0
		let session = ScanAccessSession(authenticate: { _ in
			authenticationCount += 1
			return true
		}, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [ordinary, locked], reason: "批量读取")
		XCTAssertEqual(authenticationCount, 1)
		XCTAssertNoThrow(try session.validate(grant, scans: [ordinary, locked]))
		XCTAssertFalse(ordinary.locked)
		XCTAssertTrue(locked.locked)
		withExtendedLifetime(persistence) {}
	}

	func testModalDismissalCanResolveBackgroundAndInactiveScenes() {
		XCTAssertEqual(SharePresenter.dismissalPriority(for: .foregroundActive), 0)
		XCTAssertEqual(SharePresenter.dismissalPriority(for: .foregroundInactive), 1)
		XCTAssertEqual(SharePresenter.dismissalPriority(for: .background), 2)
		XCTAssertNil(SharePresenter.dismissalPriority(for: .unattached))
	}
}

private extension XCTestCase {
	func XCTAssertThrowsErrorAsync<T>(
		_ expression: () async throws -> T,
		file: StaticString = #filePath,
		line: UInt = #line
	) async {
		do {
			_ = try await expression()
			XCTFail("Expected async expression to throw", file: file, line: line)
		} catch {}
	}
}
