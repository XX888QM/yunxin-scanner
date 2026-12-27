import CoreData
import CoreSpotlight
import QuickLook
import XCTest
@testable import scanner

@MainActor
final class ScanAccessTests: XCTestCase {
	private func makeScan(locked: Bool = false) throws -> (PersistenceController, Scan) {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let scan = try ScanTestFixture(context: persistence.container.viewContext).makeScan(locked: locked)
		return (persistence, scan)
	}

	func testRootShowsLibraryOnlyAfterConsentAndUnlock() {
		XCTAssertEqual(ContentView.root(storeFailed: false, privacyAccepted: true, appLock: true, libraryUnlocked: false), .locked)
		XCTAssertEqual(ContentView.root(storeFailed: false, privacyAccepted: true, appLock: true, libraryUnlocked: true), .library)
		XCTAssertEqual(ContentView.root(storeFailed: false, privacyAccepted: true, appLock: false, libraryUnlocked: false), .library)
		XCTAssertEqual(ContentView.root(storeFailed: false, privacyAccepted: false, appLock: true, libraryUnlocked: true), .consent)
		XCTAssertEqual(ContentView.root(storeFailed: true, privacyAccepted: true, appLock: false, libraryUnlocked: true), .storeError)
		var libraryStates = 0
		for storeFailed in [false, true] {
			for privacyAccepted in [false, true] {
				for appLock in [false, true] {
					for libraryUnlocked in [false, true] where ContentView.root(storeFailed: storeFailed, privacyAccepted: privacyAccepted, appLock: appLock, libraryUnlocked: libraryUnlocked) == .library {
						libraryStates += 1
						XCTAssertFalse(storeFailed)
						XCTAssertTrue(privacyAccepted)
						XCTAssertTrue(!appLock || libraryUnlocked, "A locked library must never be the root view.")
					}
				}
			}
		}
		XCTAssertEqual(libraryStates, 3)
	}

	func testSpotlightActivityResolvesOnlyVisibleScansOfThisStore() throws {
		let (persistence, scan) = try makeScan()
		let page = try XCTUnwrap(scan.capturesArray.first)
		try ScanTestFixture(context: persistence.container.viewContext).setLines([("spotlight routed line", .zero)], on: page)
		let line = try XCTUnwrap(page.currentOCRItems.first)
		let (otherPersistence, otherScan) = try makeScan()
		func activity(_ identifier: String?) -> NSUserActivity {
			let activity = NSUserActivity(activityType: CSSearchableItemActionType)
			if let identifier { activity.userInfo = [CSSearchableItemActivityIdentifier: identifier] }
			return activity
		}
		let scanURI = scan.objectID.uriRepresentation().absoluteString
		let lineURI = line.objectID.uriRepresentation().absoluteString
		XCTAssertEqual(scannerApp.spotlightScan(for: activity(scanURI), in: persistence), scan)
		XCTAssertEqual(scannerApp.spotlightScan(for: activity(lineURI), in: persistence), scan, "A recognized-line result must open its parent scan.")
		XCTAssertNil(scannerApp.spotlightScan(for: activity(nil), in: persistence))
		XCTAssertNil(scannerApp.spotlightScan(for: activity("not a core data uri"), in: persistence), "A foreign identifier must be ignored, not handed to Core Data.")
		XCTAssertNil(scannerApp.spotlightScan(for: activity("x-coredata://\(UUID().uuidString)/Scan/p1"), in: persistence))
		XCTAssertNil(scannerApp.spotlightScan(for: activity(otherScan.objectID.uriRepresentation().absoluteString), in: persistence), "A result from another store must not resolve.")

		scan.scanCategory = .identity
		XCTAssertNil(scannerApp.spotlightScan(for: activity(scanURI), in: persistence), "An identity scan must not open from system search.")
		XCTAssertNil(scannerApp.spotlightScan(for: activity(lineURI), in: persistence))
		scan.scanCategory = .office
		scan.deletedAt = Date()
		XCTAssertNil(scannerApp.spotlightScan(for: activity(scanURI), in: persistence), "A trashed scan must not open from system search.")
		XCTAssertNil(scannerApp.spotlightScan(for: activity(lineURI), in: persistence))
		withExtendedLifetime(otherPersistence) {}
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

	func testCancelledProtectedTrashActionsLeaveTheScanAndItsPagesIntact() async throws {
		let (persistence, scan) = try makeScan(locked: true)
		let context = persistence.container.viewContext
		let access = ScanAccessSession(authenticate: { _ in false }, isLibraryUnlocked: { true })
		let pageIDs = scan.activeCaptures.map(\.objectID)
		let move = try XCTUnwrap(ScanTrashRequest(.moveToTrash, scan: scan))
		await XCTAssertThrowsErrorAsync { try await access.authorizeTrash(move) }
		XCTAssertNil(scan.deletedAt)

		scan.moveToTrash()
		try context.save()
		let deletedAt = scan.deletedAt
		for action in [ScanTrashAction.restore, .permanentlyDelete] {
			let request = try XCTUnwrap(ScanTrashRequest(action, scan: scan))
			await XCTAssertThrowsErrorAsync { try await access.authorizeTrash(request) }
			XCTAssertEqual(scan.deletedAt, deletedAt)
			XCTAssertEqual(scan.activeCaptures.map(\.objectID), pageIDs)
		}
	}

	func testDetailAuthorizationCannotTrashAnotherObjectWithTheSameUUID() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(locked: true)
		let other = try fixture.makeScan(locked: true)
		other.id = scan.id
		try context.save()
		var prompts = 0
		let access = ScanAccessSession(authenticate: { _ in
			prompts += 1
			return true
		}, isLibraryUnlocked: { true })
		let detailGrant = try await access.authorize(scans: [scan], reason: "open detail")
		XCTAssertThrowsError(try access.validate(detailGrant, scans: [other]))
		XCTAssertThrowsError(try access.ocrAccess(for: other, grant: detailGrant))
		let otherRequest = try XCTUnwrap(ScanTrashRequest(.moveToTrash, scan: other))
		await XCTAssertThrowsErrorAsync { try await access.authorizeTrash(otherRequest, using: detailGrant) }
		let request = try XCTUnwrap(ScanTrashRequest(.moveToTrash, scan: scan))
		let grant = try await access.authorizeTrash(request, using: detailGrant)
		try access.applyTrash(grant, in: context)
		XCTAssertEqual(prompts, 1, "Moving to trash from the authenticated detail uses its existing grant.")
		XCTAssertNotNil(scan.deletedAt)
		XCTAssertNil(other.deletedAt)
		XCTAssertTrue(scan.locked)
		let restore = try XCTUnwrap(ScanTrashRequest(.restore, scan: scan))
		await XCTAssertThrowsErrorAsync { try await access.authorizeTrash(restore, using: detailGrant) }
		XCTAssertThrowsError(try access.validate(detailGrant, scans: [scan]))
	}

	func testLockProtectsFirstLineInListsAndSearch() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "test")
		let text = "SYNTHETIC PRIVATE FIRST LINE"
		try OcrQueue.commit([ScanOCRValue(order: 0, text: text, box: CGRect(x: 0.1, y: 0.3, width: 0.5, height: 0.1))],
			to: page.objectID, expectedImageRevision: page.imageRevision, expectedContentRevision: page.contentRevision,
			coordinator: persistence.container.persistentStoreCoordinator, mergingInto: [context], setTitleFromFirstPage: true,
			access: access.ocrAccess(for: scan, grant: grant), save: { try $0.save() })
		XCTAssertEqual(scan.libraryTitle, text)
		try ScanPersistentProtection.enable(from: scan, grant: grant, access: access, context: context) { access.invalidate() }
		XCTAssertEqual(scan.title, text)
		XCTAssertNotEqual(scan.libraryTitle, text)
		XCTAssertNil(scan.searchHit(for: text))
		XCTAssertFalse(ScanLibraryFilter(query: text, textMatches: [scan.objectID]).matches(scan))
	}

	func testMarkupDoesNotOverwritePreviewBeforeAcceptingCorrectionLoss() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		try fixture.setLines([("Draft", CGRect(x: 0, y: 0, width: 1, height: 0.5))], on: page)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "test")
		try ScanPageEdits(access: access).correct(XCTUnwrap(page.currentOCRItems.first), text: "Corrected", suppressed: false, grant: grant)
		let coordinator = QuickLookController(scanCapture: page, grant: grant, accessSession: access, ocrQueue: .shared).makeCoordinator()
		defer { coordinator.cleanup() }
		let controller = QLPreviewController()
		let preview = coordinator.previewController(controller, previewItemAt: 0)
		XCTAssertEqual(coordinator.previewController(controller, editingModeFor: preview), .createCopy)
		let url = try XCTUnwrap(preview.previewItemURL)
		let original = try Data(contentsOf: url)
		let copy = url.appendingPathExtension("edited.jpg")
		defer { try? FileManager.default.removeItem(at: copy) }
		let image = UIGraphicsImageRenderer(size: CGSize(width: 60, height: 80)).image { renderer in
			UIColor.blue.setFill()
			renderer.fill(CGRect(x: 0, y: 0, width: 60, height: 80))
		}
		try XCTUnwrap(image.jpegData(compressionQuality: 0.9)).write(to: copy)
		coordinator.previewController(controller, didSaveEditedCopyOf: preview, at: copy)
		XCTAssertEqual(try Data(contentsOf: url), original)
		XCTAssertEqual(page.imageRevision, 0)
		XCTAssertEqual(page.currentOCRItems.first?.correctedText, "Corrected")
	}

	func testRestoringATrashedScanKeepsItsLockAndCannotReplayTheOldDeleteGrant() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(locked: true)
		let pageIDs = scan.activeCaptures.map(\.objectID)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let move = try XCTUnwrap(ScanTrashRequest(.moveToTrash, scan: scan))
		let moveGrant = try await access.authorizeTrash(move)
		try access.applyTrash(moveGrant, in: context)

		let restore = try XCTUnwrap(ScanTrashRequest(.restore, scan: scan))
		let restoreGrant = try await access.authorizeTrash(restore)
		try access.applyTrash(restoreGrant, in: context)
		XCTAssertNil(scan.deletedAt)
		XCTAssertTrue(scan.locked)
		XCTAssertEqual(scan.activeCaptures.map(\.objectID), pageIDs)
		XCTAssertThrowsError(try access.applyTrash(moveGrant, in: context)) { error in
			guard case ScanAccessError.denied = error else { return XCTFail("Expected access denial, got \(error)") }
		}
		XCTAssertNil(scan.deletedAt)
	}

	func testTrashAuthorizationExpiresAfterForegroundLossAndTrashTimestampChanges() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(locked: true)
		scan.moveToTrash()
		try context.save()
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let request = try XCTUnwrap(ScanTrashRequest(.permanentlyDelete, scan: scan))
		let grant = try await access.authorizeTrash(request)
		access.sceneDidChange(.background)
		access.sceneDidChange(.active)
		XCTAssertThrowsError(try access.applyTrash(grant, in: context)) { error in
			guard case ScanAccessError.denied = error else { return XCTFail("Expected access denial, got \(error)") }
		}

		let currentGrant = try await access.authorizeTrash(request)
		let updatedDeletedAt = try XCTUnwrap(scan.deletedAt).addingTimeInterval(1)
		scan.deletedAt = updatedDeletedAt
		try context.save()
		XCTAssertThrowsError(try access.applyTrash(currentGrant, in: context)) { error in
			guard case ScanAccessError.denied = error else { return XCTFail("Expected access denial, got \(error)") }
		}
		XCTAssertEqual(scan.deletedAt, updatedDeletedAt)
	}

	func testTrashAuthorizationRevalidatesLockStateInThePersistentStoreBeforeChangingIt() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan()
		context.automaticallyMergesChangesFromParent = false
		let access = ScanAccessSession(authenticate: { _ in
			XCTFail("An active unlocked scan needs no prompt")
			return false
		}, isLibraryUnlocked: { true })
		let request = try XCTUnwrap(ScanTrashRequest(.moveToTrash, scan: scan))
		let grant = try await access.authorizeTrash(request)
		let writer = persistence.container.newBackgroundContext()
		let objectID = scan.objectID
		try writer.performAndWait {
			let persisted = try XCTUnwrap(writer.existingObject(with: objectID) as? Scan)
			persisted.locked = true
			try writer.save()
		}
		XCTAssertFalse(scan.locked, "The transaction must catch a change the view context has not merged.")
		XCTAssertThrowsError(try access.applyTrash(grant, in: context)) { error in
			guard case ScanAccessError.denied = error else { return XCTFail("Expected access denial, got \(error)") }
		}
		context.refresh(scan, mergeChanges: false)
		XCTAssertTrue(scan.locked)
		XCTAssertNil(scan.deletedAt)
	}

	func testPermanentDeleteSaveFailurePreservesScanPagesAndAllowsRetry() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(locked: true)
		scan.moveToTrash()
		try context.save()
		let deletedAt = scan.deletedAt
		let lastUpdate = scan.lastUpdate
		let pageIDs = scan.activeCaptures.map(\.objectID)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let request = try XCTUnwrap(ScanTrashRequest(.permanentlyDelete, scan: scan))
		let grant = try await access.authorizeTrash(request)
		ScanPageTransaction.beforeSaveForTesting = { throw CocoaError(.fileWriteUnknown) }
		defer { ScanPageTransaction.beforeSaveForTesting = nil }
		XCTAssertThrowsError(try access.applyTrash(grant, in: context)) { error in
			XCTAssertEqual((error as? CocoaError)?.code, .fileWriteUnknown)
		}
		XCTAssertEqual(scan.deletedAt, deletedAt)
		XCTAssertEqual(scan.lastUpdate, lastUpdate)
		XCTAssertEqual(scan.activeCaptures.map(\.objectID), pageIDs)

		ScanPageTransaction.beforeSaveForTesting = nil
		try access.applyTrash(grant, in: context)
		XCTAssertTrue(try context.fetch(Scan.fetchRequest()).isEmpty)
		XCTAssertTrue(try context.fetch(ScanCapture.fetchRequest()).isEmpty)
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

	func testEditorRenewsAccessOnNativeActivationAndRetainsOnlyTransientDrafts() async throws {
		ScanLockGate.resetForTests()
		defer { ScanLockGate.resetForTests() }
		let (persistence, scan) = try makeScan()
		scan.scanCategory = .receipt
		try persistence.container.viewContext.save()
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let presentation = ScanEditorPresentation(access: access)
		XCTAssertTrue(presentation.applicationDidChange(.active))
		XCTAssertFalse(presentation.applicationDidChange(.active), "The app and its window can both report the native activation.")
		let grant = try await access.authorize(scans: [scan], reason: "Open the receipt editor")
		presentation.openReceipt(scan, grant: grant)
		let item = try XCTUnwrap(presentation.item)
		guard case let .receipt(draft, _) = item.target else { return XCTFail("Expected a receipt draft") }
		draft.merchant = "Unsaved merchant"

		XCTAssertTrue(presentation.applicationDidChange(.inactive))
		let inactiveGeneration = access.generation
		XCTAssertFalse(presentation.applicationDidChange(.inactive))
		XCTAssertEqual(access.generation, inactiveGeneration)
		XCTAssertEqual(presentation.item?.id, item.id)
		XCTAssertFalse(presentation.canDisplay(item, grant: grant))
		await XCTAssertThrowsErrorAsync { try await presentation.renewGrant(for: item) }

		// The root's UIKit event is sufficient even when the sheet's SwiftUI scene phase has not changed.
		XCTAssertTrue(presentation.applicationDidChange(.active))
		XCTAssertFalse(presentation.canDisplay(item, grant: grant))
		let renewed = try await presentation.renewGrant(for: item)
		XCTAssertTrue(presentation.canDisplay(item, grant: renewed))
		XCTAssertEqual(draft.merchant, "Unsaved merchant")
		XCTAssertNotEqual(scan.merchant, draft.merchant)

		XCTAssertTrue(presentation.applicationDidChange(.background))
		XCTAssertFalse(presentation.applicationDidChange(.background))
		XCTAssertTrue(presentation.applicationDidChange(.active))
		XCTAssertNil(presentation.item)
		XCTAssertFalse(presentation.canDisplay(item, grant: renewed))
		await XCTAssertThrowsErrorAsync { try await presentation.renewGrant(for: item) }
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

	func testPageToolsKeepProtectedStateDuringTheirOwnAuthenticationPrompt() {
		XCTAssertFalse(ScanPageEditorView.shouldClearProtectedState(phase: .inactive, ignoringSceneLock: true), "The app’s own Face ID prompt must not close the export sheet or drop the source grants.")
		XCTAssertFalse(ScanPageEditorView.shouldClearProtectedState(phase: .active, ignoringSceneLock: false))
		XCTAssertTrue(ScanPageEditorView.shouldClearProtectedState(phase: .inactive, ignoringSceneLock: false))
		XCTAssertTrue(ScanPageEditorView.shouldClearProtectedState(phase: .background, ignoringSceneLock: true))
		XCTAssertTrue(ScanPageEditorView.shouldClearProtectedState(phase: nil, ignoringSceneLock: true))
	}

	func testReauthenticationAlwaysPromptsAndFailsClosed() async throws {
		var results = [false, true]
		var prompts = 0
		let session = ScanAccessSession(authenticate: { _ in
			prompts += 1
			return results.removeFirst()
		}, isLibraryUnlocked: { true })
		await XCTAssertThrowsErrorAsync {
			try await session.reauthenticate(reason: "关闭 App 锁")
		}
		try await session.reauthenticate(reason: "关闭 App 锁")
		XCTAssertEqual(prompts, 2, "An unlocked library must not skip the prompt.")
		session.sceneDidChange(.background)
		await XCTAssertThrowsErrorAsync {
			try await session.reauthenticate(reason: "后台")
		}
		XCTAssertEqual(prompts, 2)
	}

	func testLockedScanFlagsChangeOnlyAfterAuthentication() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let fixture = ScanTestFixture(context: persistence.container.viewContext)
		let scan = try fixture.makeScan(locked: true)
		var results = [false, true]
		let session = ScanAccessSession(authenticate: { _ in results.removeFirst() }, isLibraryUnlocked: { true })
		await XCTAssertThrowsErrorAsync {
			try await session.toggle(\.fave, of: scan, reason: "收藏")
		}
		XCTAssertFalse(scan.fave)
		try await session.toggle(\.pinned, of: scan, reason: "置顶")
		XCTAssertTrue(scan.pinned)
		XCTAssertTrue(scan.locked)

		let openScan = try fixture.makeScan()
		let openSession = ScanAccessSession(authenticate: { _ in XCTFail("No authentication expected"); return false }, isLibraryUnlocked: { true })
		try await openSession.toggle(\.fave, of: openScan, reason: "收藏")
		XCTAssertTrue(openScan.fave)
		let staleAccess = try await openSession.authorize(scans: [openScan], reason: "test")
		persistence.container.viewContext.automaticallyMergesChangesFromParent = false
		let objectID = openScan.objectID
		let writer = persistence.container.newBackgroundContext()
		try writer.performAndWait {
			let remote = try XCTUnwrap(try writer.existingObject(with: objectID) as? Scan)
			remote.locked = true
			try writer.save()
		}
		await XCTAssertThrowsErrorAsync {
			try await openSession.toggle(\.fave, of: openScan, reason: "test", using: staleAccess)
		}
		persistence.container.viewContext.refresh(openScan, mergeChanges: false)
		XCTAssertTrue(openScan.locked)
		XCTAssertTrue(openScan.fave)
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
