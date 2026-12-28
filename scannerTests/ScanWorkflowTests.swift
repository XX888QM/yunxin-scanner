import XCTest
import UIKit
import CoreData
import ImageIO
import PDFKit
import UniformTypeIdentifiers
@testable import scanner

@MainActor
final class ScanWorkflowTests: XCTestCase {
	func testClosingCameraInvalidatesOldPresenterBeforeAnotherSessionOpens() throws {
		let oldController = NSObject()
		let newController = NSObject()
		var presentation = ScanCameraPresentation()
		let oldToken = try XCTUnwrap(presentation.begin(.resumeImport(taskID: UUID(), selectionIndex: 0)))
		XCTAssertTrue(presentation.makeReadyToPresent(oldToken))
		XCTAssertTrue(presentation.setDisplayed(ObjectIdentifier(oldController), token: oldToken))
		XCTAssertNotNil(presentation.cancelPending())
		let newToken = try XCTUnwrap(presentation.begin(.resumeImport(taskID: UUID(), selectionIndex: 1)))
		XCTAssertFalse(presentation.makeReadyToPresent(oldToken))
		XCTAssertTrue(presentation.makeReadyToPresent(newToken))
		XCTAssertTrue(presentation.setDisplayed(ObjectIdentifier(newController), token: newToken))
		XCTAssertNil(presentation.claimDelegate(ObjectIdentifier(oldController), acceptingScan: true))
		XCTAssertEqual(presentation.claimDelegate(ObjectIdentifier(newController), acceptingScan: true)?.token, newToken)
	}

	func testDismissalCannotCancelAnAcceptedCaptureOrLetAnotherCallbackReclaimIt() throws {
		let controller = NSObject()
		let controllerID = ObjectIdentifier(controller)
		var presentation = ScanCameraPresentation()
		let token = try XCTUnwrap(presentation.begin(.resumeImport(taskID: UUID(), selectionIndex: 0)))
		XCTAssertTrue(presentation.makeReadyToPresent(token))
		XCTAssertFalse(presentation.makeReadyToPresent(token))
		XCTAssertTrue(presentation.setDisplayed(controllerID, token: token))
		XCTAssertEqual(presentation.claimDelegate(controllerID, acceptingScan: true)?.token, token)
		XCTAssertNil(presentation.cancelPending())
		XCTAssertNil(presentation.claimDelegate(controllerID, acceptingScan: false))
		XCTAssertNil(presentation.begin(.resumeImport(taskID: UUID(), selectionIndex: 1)))
		XCTAssertNotNil(presentation.finishAccepted(token))
		XCTAssertNil(presentation.finishAccepted(token))
		XCTAssertNotNil(presentation.begin(.resumeImport(taskID: UUID(), selectionIndex: 1)))
	}

	func testUntouchedTitleFollowsOCRWithoutProducingAnEditToSaveOnExit() {
		let draft = ScanTitleDraft()
		XCTAssertEqual(draft.displayedTitle(savedTitle: "Scanned 2026-11-29"), "Scanned 2026-11-29")
		XCTAssertEqual(draft.displayedTitle(savedTitle: "Quarterly invoice"), "Quarterly invoice")
		XCTAssertNil(draft.pendingValue)
	}

	func testExplicitTitleEditRemainsPendingAcrossModelChangesUntilSaved() {
		var draft = ScanTitleDraft()
		XCTAssertFalse(draft.edit("Scanned 2026-11-29", savedTitle: "Scanned 2026-11-29"))
		XCTAssertTrue(draft.edit("My title", savedTitle: "Scanned 2026-11-29"))
		XCTAssertEqual(draft.displayedTitle(savedTitle: "Quarterly invoice"), "My title")
		XCTAssertEqual(draft.pendingValue, "My title")
		draft.didSave()
		XCTAssertNil(draft.pendingValue)
		XCTAssertEqual(draft.displayedTitle(savedTitle: "My title"), "My title")
	}

	func testLocalSaveFailureCannotShowSaved() throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let context = persistence.container.viewContext
		let scan = Scan(context: context)
		scan.createDefaults()

		XCTAssertFalse(ScanSave.context(context), "a /dev/null store must not report a durable save")
		XCTAssertTrue(context.hasChanges, "a rejected save must leave the caller's edits available for retry")
	}

	func testLocalSaveStatusObservesActualSQLiteWritesWithoutCloudKit() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let status = ScanSyncStatus()
		status.start(container: database.persistence.container)
		defer { status.stop() }
		let context = database.persistence.container.viewContext
		let scan = Scan(context: context)
		scan.createDefaults()
		XCTAssertTrue(ScanSave.context(context))
		await Task.yield()
		XCTAssertNotNil(status.lastLocalSave)
		XCTAssertFalse(status.lastLocalSaveFailed)
		XCTAssertTrue(status.localStoreText.contains("可保存到本机"))
		database.closeCoordinator()
		let unavailableContext = database.persistence.container.newBackgroundContext()
		XCTAssertFalse(ScanSave.context(unavailableContext))
		await Task.yield()
		XCTAssertTrue(status.lastLocalSaveFailed)
	}

	func testCheckpointCannotEscapeTaskRoot() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-task-path-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		let created = try store.createImport(requestedSourceCount: 1)
		let source = try store.stageData(Data("safe source".utf8), for: created.id, selectionIndex: 0)
		var checkpoint = try store.checkpoint(id: created.id)
		checkpoint.sources[0].relativePath = "../outside.bin"
		XCTAssertThrowsError(try store.save(checkpoint), "unsafe paths must be rejected before a checkpoint can be written")
		XCTAssertEqual(try store.loadPending().first?.sources.first?.relativePath, source.relativePath, "a rejected manifest write must leave the last valid checkpoint intact")
		XCTAssertNoThrow(try store.sourceURL(for: source, taskID: created.id))
	}

	func testCameraTaskWithAliasedParentCanStageAndReopenAllPages() throws {
		let manager = FileManager.default
		let sandbox = manager.temporaryDirectory.appendingPathComponent("scanner-task-alias-\(UUID().uuidString)", isDirectory: true)
		defer { try? manager.removeItem(at: sandbox) }
		let actualParent = sandbox.appendingPathComponent("actual", isDirectory: true)
		let aliasParent = sandbox.appendingPathComponent("alias", isDirectory: true)
		try manager.createDirectory(at: actualParent, withIntermediateDirectories: true)
		try manager.createSymbolicLink(at: aliasParent, withDestinationURL: actualParent)
		let root = aliasParent.appendingPathComponent("ImportTasks", isDirectory: true)
		let store = ScanTaskStore(rootURL: root)
		var task = try store.createImport(requestedSourceCount: 3)
		task.acquisitionKind = "camera"
		try store.save(task)
		for index in 0..<3 {
			try store.stageData(Data("camera-page-\(index)".utf8), for: task.id, selectionIndex: index)
		}
		try store.finishAcquisition(task.id)
		let reopened = ScanTaskStore(rootURL: root)
		let pending = try XCTUnwrap(reopened.loadPending().first)
		XCTAssertEqual(pending.sources.count, 3)
		XCTAssertEqual(pending.acquisitionKind, "camera")
		XCTAssertFalse(pending.acquisitionIncomplete)
		for source in pending.sources {
			XCTAssertEqual(try Data(contentsOf: reopened.sourceURL(for: source, taskID: pending.id)), Data("camera-page-\(source.selectionIndex)".utf8))
		}
		try reopened.remove(id: pending.id)
		XCTAssertTrue(try reopened.loadPending().isEmpty)
	}

	func testSymlinkedTaskRootAndTaskDirectoryRemainRejected() throws {
		let manager = FileManager.default
		let sandbox = manager.temporaryDirectory.appendingPathComponent("scanner-task-symlinks-\(UUID().uuidString)", isDirectory: true)
		defer { try? manager.removeItem(at: sandbox) }
		let realRoot = sandbox.appendingPathComponent("actual", isDirectory: true)
		let linkedRoot = sandbox.appendingPathComponent("linked", isDirectory: true)
		try manager.createDirectory(at: realRoot, withIntermediateDirectories: true)
		try manager.createSymbolicLink(at: linkedRoot, withDestinationURL: realRoot)
		XCTAssertThrowsError(try ScanTaskStore(rootURL: linkedRoot).createImport(requestedSourceCount: 1))
		XCTAssertTrue(try manager.contentsOfDirectory(atPath: realRoot.path).isEmpty)
		let store = ScanTaskStore(rootURL: realRoot)
		let task = try store.createImport(requestedSourceCount: 1)
		let original = realRoot.appendingPathComponent(task.id.uuidString, isDirectory: true)
		let moved = sandbox.appendingPathComponent("moved-task", isDirectory: true)
		try manager.moveItem(at: original, to: moved)
		try manager.createSymbolicLink(at: original, withDestinationURL: moved)
		XCTAssertTrue(try store.loadPending().isEmpty)
		XCTAssertThrowsError(try store.checkpoint(id: task.id))
		XCTAssertTrue(manager.fileExists(atPath: moved.appendingPathComponent("manifest.json").path))
	}

	func testDamagedManifestAndSymlinkedSourcesReturnSpecificRecoveryErrors() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-task-invalid-storage-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(requestedSourceCount: 1)
		let source = try store.stageData(Data("source".utf8), for: task.id, selectionIndex: 0)
		let taskDirectory = root.appendingPathComponent(task.id.uuidString, isDirectory: true)
		let sourcePath = taskDirectory.appendingPathComponent(source.relativePath)
		let outside = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-outside-\(UUID().uuidString)")
		try Data("outside".utf8).write(to: outside)
		defer { try? FileManager.default.removeItem(at: outside) }
		try FileManager.default.removeItem(at: sourcePath)
		try FileManager.default.createSymbolicLink(at: sourcePath, withDestinationURL: outside)
		try FileManager.default.createDirectory(at: root.appendingPathComponent(".corrupt-\(task.id.uuidString)", isDirectory: true), withIntermediateDirectories: false)
		XCTAssertThrowsError(try store.loadPending()) { error in
			XCTAssertEqual((error as? ScanTaskError)?.errorDescription, ScanTaskError.invalidPath.errorDescription)
		}
		let manifest = taskDirectory.appendingPathComponent("manifest.json")
		try Data("not-json".utf8).write(to: manifest, options: .atomic)
		XCTAssertThrowsError(try store.loadPending()) { error in
			XCTAssertEqual((error as? ScanTaskError)?.errorDescription, ScanTaskError.invalidCheckpoint.errorDescription)
		}
	}

	func testMissingSourceRequiresMatchingContentBeforeResumingCursor() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-task-reselect-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(requestedSourceCount: 1)
		let bytes = Data("original PDF bytes".utf8)
		let source = try store.stageData(bytes, for: task.id, selectionIndex: 0, fileExtension: "pdf", pageCount: 8)
		try store.update(task.id) { $0.sources[0].nextPage = 5 }
		let stagedPath = root.appendingPathComponent(task.id.uuidString).appendingPathComponent(source.relativePath)
		try FileManager.default.removeItem(at: stagedPath)
		let reopened = ScanTaskStore(rootURL: root)
		let pending = try XCTUnwrap(reopened.loadPending().first)
		XCTAssertEqual(reopened.missingSources(in: pending).map(\.id), [source.id])
		XCTAssertThrowsError(try reopened.replaceMissingSource(source.id, in: task.id, withData: Data("different file".utf8)))
		try reopened.replaceMissingSource(source.id, in: task.id, withData: bytes)
		let restored = try reopened.checkpoint(id: task.id)
		XCTAssertEqual(restored.sources.first?.nextPage, 5)
		XCTAssertEqual(try reopened.sourceURL(for: source, taskID: task.id).lastPathComponent, source.relativePath)
	}

	func testProviderAcquisitionGapSurvivesRestartAndCanBeFilledBeforeResume() async throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-provider-gap-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(category: .note, requestedSourceCount: 2)
		try store.update(task.id) { $0.acquisitionKind = "photos" }
		let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).image { context in
			UIColor.white.setFill()
			context.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
		}
		let bytes = try XCTUnwrap(image.pngData())
		try store.stageData(bytes, for: task.id, selectionIndex: 0, fileExtension: "png")
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		do {
			_ = try await ScanImport.runTask(id: task.id, store: ScanTaskStore(rootURL: root), context: database.persistence.container.viewContext, access: access) { _, _, _ in }
			XCTFail("an unfinished acquisition must pause until the missing provider item is selected")
		} catch ScanTaskError.acquisitionIncomplete { }
		let reopened = ScanTaskStore(rootURL: root)
		let pending = try XCTUnwrap(reopened.loadPending().first)
		XCTAssertEqual(pending.missingAcquisitionCount, 1)
		XCTAssertEqual(pending.missingSelectionIndices ?? [], [1])
		try reopened.stageRecoveredData(bytes, for: task.id, selectionIndex: 1)
		let recoveredSourceIDs = Set(try reopened.checkpoint(id: task.id).sources.map(\.id))
		let completed = try await ScanImport.runTask(id: task.id, store: reopened, context: database.persistence.container.viewContext, access: access) { _, _, _ in }
		XCTAssertEqual(completed.importedPages, 2)
		let pagesRequest = NSFetchRequest<ScanCapture>(entityName: "ScanCapture")
		pagesRequest.predicate = NSPredicate(format: "parent.id == %@ AND deletedAt == nil", try XCTUnwrap(completed.scanID) as NSUUID)
		let pages = try database.persistence.container.viewContext.fetch(pagesRequest)
		XCTAssertEqual(Set(pages.compactMap { $0.value(forKey: "importSourceID") as? UUID }), recoveredSourceIDs)
		XCTAssertTrue(pages.allSatisfy { ($0.value(forKey: "importPageIndex") as? NSNumber)?.intValue == 0 })
	}

	func testAcquisitionSlotsAreCheckpointedAsEachProviderItemArrives() async throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-acquisition-slots-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(category: .note, requestedSourceCount: 3)
		try store.update(task.id) { $0.acquisitionKind = "photos" }
		let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).image { renderer in
			UIColor.white.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
		}
		try store.stageData(try XCTUnwrap(image.pngData()), for: task.id, selectionIndex: 0, fileExtension: "png")
		let reopened = ScanTaskStore(rootURL: root)
		let pending = try XCTUnwrap(reopened.loadPending().first)
		XCTAssertEqual(pending.sources.map(\.selectionIndex), [0])
		XCTAssertEqual(pending.missingSelectionIndices ?? [], [1, 2], "all unreceived provider slots must survive process exit")
		XCTAssertEqual(pending.missingAcquisitionCount, 2)
		XCTAssertTrue(pending.acquisitionIncomplete)
	}

	func testFileAndCameraStagingKeepUnacquiredSlotsAcrossStoreReconstruction() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-file-camera-slots-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		let fileTask = try store.createImport(requestedSourceCount: 3)
		try store.update(fileTask.id) { $0.acquisitionKind = "files" }
		let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).image { renderer in
			UIColor.white.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
		}
		let imageData = try XCTUnwrap(image.pngData())
		let sourceURL = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-staged-file-\(UUID().uuidString).png")
		try imageData.write(to: sourceURL)
		defer { try? FileManager.default.removeItem(at: sourceURL) }
		let missingURL = sourceURL.appendingPathExtension("missing")
		XCTAssertThrowsError(try store.stageFile(missingURL, for: fileTask.id, selectionIndex: 0))
		try store.stageFile(sourceURL, for: fileTask.id, selectionIndex: 0)
		let filePending = try XCTUnwrap(ScanTaskStore(rootURL: root).loadPending().first(where: { $0.id == fileTask.id }))
		XCTAssertEqual(filePending.sources.map(\.selectionIndex), [0])
		XCTAssertEqual(filePending.missingSelectionIndices ?? [], [1, 2])

		let cameraTask = try store.createImport(category: .note, requestedSourceCount: 2)
		try store.update(cameraTask.id) { $0.acquisitionKind = "camera" }
		try store.stageImage(image, for: cameraTask.id, selectionIndex: 0)
		let cameraPending = try XCTUnwrap(ScanTaskStore(rootURL: root).loadPending().first(where: { $0.id == cameraTask.id }))
		XCTAssertEqual(cameraPending.sources.map(\.selectionIndex), [0])
		XCTAssertEqual(cameraPending.missingSelectionIndices ?? [], [1])
	}

	func testPermanentDeletionOfExistingAppendTargetNeverRecreatesItBeforeFirstPage() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let target = try ScanTestFixture(context: context).makeScan(pageCount: 0)
		let targetID = try XCTUnwrap(target.id)
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-deleted-append-before-first-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(existingDestinationID: targetID, requestedSourceCount: 1)
		let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).image { renderer in
			UIColor.white.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
		}
		try store.stageData(try XCTUnwrap(image.pngData()), for: task.id, selectionIndex: 0, fileExtension: "png")
		context.delete(target)
		try context.save()
		let reopenedStore = ScanTaskStore(rootURL: root)
		do {
			_ = try await ScanImport.runTask(id: task.id, store: reopenedStore, context: context, access: ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })) { _, _, _ in }
			XCTFail("a deleted append target must never be recreated with its old UUID")
		} catch ScanTaskError.missingDestination { }
		let request = NSFetchRequest<Scan>(entityName: "Scan")
		request.predicate = NSPredicate(format: "id == %@", targetID as NSUUID)
		XCTAssertTrue(try context.fetch(request).isEmpty)
	}

	func testPermanentDeletionAfterFirstCommitAndCheckpointFailureDoesNotRecreateTarget() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-deleted-first-target-after-commit-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(requestedSourceCount: 1)
		let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).image { renderer in
			UIColor.white.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
		}
		try store.stageData(try XCTUnwrap(image.pngData()), for: task.id, selectionIndex: 0, fileExtension: "png")
		let pageRequest = NSFetchRequest<ScanCapture>(entityName: "ScanCapture")
		store.beforeSaveForTesting = {
			if (try? context.count(for: pageRequest)) == 1 { throw CocoaError(.fileWriteUnknown) }
		}
		defer { store.beforeSaveForTesting = nil }
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		do {
			_ = try await ScanImport.runTask(id: task.id, store: store, context: context, access: access) { _, _, _ in }
			XCTFail("the checkpoint write after the durable first page must fail")
		} catch { }
		store.beforeSaveForTesting = nil
		let destination = try XCTUnwrap(task.destinationScanID)
		let scanRequest = NSFetchRequest<Scan>(entityName: "Scan")
		scanRequest.predicate = NSPredicate(format: "id == %@", destination as NSUUID)
		let committedScan = try XCTUnwrap(context.fetch(scanRequest).first)
		XCTAssertEqual(try context.fetch(pageRequest).count, 1)
		context.delete(committedScan)
		try context.save()
		let reopened = ScanTaskStore(rootURL: root)
		do {
			_ = try await ScanImport.runTask(id: task.id, store: reopened, context: context, access: access) { _, _, _ in }
			XCTFail("ambiguous first-write recovery must not recreate the deleted target")
		} catch ScanTaskError.destinationRecoveryUncertain { }
		XCTAssertTrue(try context.fetch(scanRequest).isEmpty)
		XCTAssertEqual(try reopened.loadPending().first?.id, task.id, "source checkpoint remains available for an explicit fresh import")
	}

	func testHomeEntryAllowsSafeFirstWriteReconciliationAndBlocksMissingDestination() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		var roots: [URL] = []
		defer { for root in roots { try? FileManager.default.removeItem(at: root) } }
		let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).image { renderer in
			UIColor.white.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
		}
		let bytes = try XCTUnwrap(image.pngData())
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })

		func makeFirstPageCommitGap() async throws -> (URL, ScanTaskCheckpoint) {
			let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-home-first-write-gap-\(UUID().uuidString)", isDirectory: true)
			roots.append(root)
			let store = ScanTaskStore(rootURL: root)
			let task = try store.createImport(requestedSourceCount: 1)
			try store.stageData(bytes, for: task.id, selectionIndex: 0, fileExtension: "png")
			let pageRequest = NSFetchRequest<ScanCapture>(entityName: "ScanCapture")
			pageRequest.predicate = NSPredicate(format: "importTaskID == %@", task.id as NSUUID)
			store.beforeSaveForTesting = {
				if (try? context.count(for: pageRequest)) == 1 { throw CocoaError(.fileWriteUnknown) }
			}
			do {
				_ = try await ScanImport.runTask(id: task.id, store: store, context: context, access: access) { _, _, _ in }
				XCTFail("the first durable page commit must outlive a failed manifest checkpoint")
			} catch { }
			store.beforeSaveForTesting = nil
			XCTAssertEqual(try context.count(for: pageRequest), 1)
			let reopened = ScanTaskStore(rootURL: root)
			let pending = try XCTUnwrap(reopened.loadPending().first)
			XCTAssertTrue(pending.firstPageCommitInFlight)
			XCTAssertTrue(pending.orderedPageReferences.isEmpty, "the manifest deliberately has no page reference for the committed row")
			return (root, pending)
		}

		let (recoverableRoot, recoverable) = try await makeFirstPageCommitGap()
		let destinationID = try XCTUnwrap(recoverable.destinationScanID)
		let scanRequest = NSFetchRequest<Scan>(entityName: "Scan")
		scanRequest.predicate = NSPredicate(format: "id == %@", destinationID as NSUUID)
		XCTAssertTrue(recoverable.canContinueImportFromHome(destinationExists: try context.count(for: scanRequest) == 1), "Home must expose Continue so the existing runner can reconcile a first-page commit gap")
		let reopenedStore = ScanTaskStore(rootURL: recoverableRoot)
		let recovered = try await ScanImport.runTask(id: recoverable.id, store: reopenedStore, context: context, access: access) { _, _, _ in }
		XCTAssertEqual(recovered.importedPages, 1)
		XCTAssertTrue(try reopenedStore.loadPending().isEmpty, "the runner must complete and remove the reconciled task")
		let taskPageRequest = NSFetchRequest<ScanCapture>(entityName: "ScanCapture")
		taskPageRequest.predicate = NSPredicate(format: "importTaskID == %@", recoverable.id as NSUUID)
		XCTAssertEqual(try context.count(for: taskPageRequest), 1, "reconciliation must not duplicate the first page")

		let (deletedRoot, deletedPending) = try await makeFirstPageCommitGap()
		let deletedID = try XCTUnwrap(deletedPending.destinationScanID)
		let deletedRequest = NSFetchRequest<Scan>(entityName: "Scan")
		deletedRequest.predicate = NSPredicate(format: "id == %@", deletedID as NSUUID)
		let deletedTarget = try XCTUnwrap(context.fetch(deletedRequest).first)
		context.delete(deletedTarget)
		try context.save()
		XCTAssertFalse(deletedPending.canContinueImportFromHome(destinationExists: try context.count(for: deletedRequest) == 1), "Home must not offer a recovery action for a missing destination")
		do {
			_ = try await ScanImport.runTask(id: deletedPending.id, store: ScanTaskStore(rootURL: deletedRoot), context: context, access: access) { _, _, _ in }
			XCTFail("the protected runner must still refuse to recreate a permanently deleted destination")
		} catch ScanTaskError.destinationRecoveryUncertain { }
		XCTAssertEqual(try context.count(for: deletedRequest), 0)
	}

	func testKnownFirstDestinationSaveRollbackCanBeRetried() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-first-destination-rollback-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(requestedSourceCount: 1)
		let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).image { renderer in
			UIColor.white.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
		}
		try store.stageData(try XCTUnwrap(image.pngData()), for: task.id, selectionIndex: 0, fileExtension: "png")
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		defer { ScanPageTransaction.beforeSaveForTesting = nil }
		ScanPageTransaction.beforeSaveForTesting = { throw CocoaError(.fileWriteUnknown) }
		do {
			_ = try await ScanImport.runTask(id: task.id, store: store, context: context, access: access) { _, _, _ in }
			XCTFail("the first save transaction must fail and roll back")
		} catch { }
		ScanPageTransaction.beforeSaveForTesting = nil
		XCTAssertFalse(try store.checkpoint(id: task.id).firstPageCommitInFlight)
		let result = try await ScanImport.runTask(id: task.id, store: store, context: context, access: access) { _, _, _ in }
		XCTAssertEqual(result.importedPages, 1)
	}

	func testExplicitPartialAcquisitionFinishPreservesSelectionOrderAndCancelState() async throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-partial-acquisition-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(category: .note, requestedSourceCount: 3)
		try store.update(task.id) { $0.acquisitionKind = "photos" }
		let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).image { renderer in
			UIColor.white.setFill()
			renderer.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
		}
		let bytes = try XCTUnwrap(image.pngData())
		try store.stageData(bytes, for: task.id, selectionIndex: 0, fileExtension: "png")
		try store.stageData(bytes, for: task.id, selectionIndex: 2, fileExtension: "png")
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		do {
			_ = try await ScanImport.runTask(id: task.id, store: store, context: database.persistence.container.viewContext, access: access) { _, _, _ in }
			XCTFail("an unfinished task must not silently import a partial selection")
		} catch ScanTaskError.acquisitionIncomplete { }
		let unchanged = try store.checkpoint(id: task.id)
		XCTAssertEqual(unchanged.missingSelectionIndices ?? [], [1], "cancel leaves the pending task unchanged")
		XCTAssertEqual(unchanged.skippedAcquisitionIndices ?? [], [])

		try store.finishWithAvailableSources(task.id)
		let confirmed = try store.checkpoint(id: task.id)
		XCTAssertEqual(confirmed.missingSelectionIndices ?? [], [])
		XCTAssertEqual(confirmed.skippedAcquisitionIndices ?? [], [1])
		XCTAssertFalse(confirmed.acquisitionIncomplete)
		XCTAssertEqual(confirmed.sources.map(\.selectionIndex), [0, 2])
		let result = try await ScanImport.runTask(id: task.id, store: store, context: database.persistence.container.viewContext, access: access) { _, _, _ in }
		XCTAssertEqual(result.importedPages, 2)
		XCTAssertEqual(result.missingAcquisitionCount, 1)
		let request = NSFetchRequest<ScanCapture>(entityName: "ScanCapture")
		request.predicate = NSPredicate(format: "parent.id == %@ AND deletedAt == nil", try XCTUnwrap(result.scanID) as NSUUID)
		let pages = try database.persistence.container.viewContext.fetch(request).sorted { $0.order < $1.order }
		let importedSourceIDs = pages.compactMap { $0.value(forKey: "importSourceID") as? UUID }
		XCTAssertEqual(importedSourceIDs, confirmed.sources.map(\.id), "pages must follow their original source-selection order")
	}

	func testRawEXIFSourceBytesAndCameraPNGOrientationStayConsistent() async throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-orientation-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(requestedSourceCount: 2)
		let image = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 900)).image { context in
			UIColor.white.setFill()
			context.fill(CGRect(x: 0, y: 0, width: 600, height: 900))
			UIColor.black.setFill()
			context.fill(CGRect(x: 0, y: 0, width: 60, height: 900))
		}
		let cgImage = try XCTUnwrap(image.cgImage)
		let jpegData = NSMutableData()
		let destination = try XCTUnwrap(CGImageDestinationCreateWithData(jpegData, UTType.jpeg.identifier as CFString, 1, nil))
		CGImageDestinationAddImage(destination, cgImage, [kCGImagePropertyOrientation: 6] as CFDictionary)
		XCTAssertTrue(CGImageDestinationFinalize(destination))
		let rawJPEG = jpegData as Data
		let rawSource = try store.stageData(rawJPEG, for: task.id, selectionIndex: 0, fileExtension: "jpg")
		XCTAssertEqual(try Data(contentsOf: store.sourceURL(for: rawSource, taskID: task.id)), rawJPEG)
		let orientedImage = UIImage(cgImage: cgImage, scale: 1, orientation: .right)
		let cameraSource = try store.stageImage(orientedImage, for: task.id, selectionIndex: 1)
		let stagedCameraData = try Data(contentsOf: store.sourceURL(for: cameraSource, taskID: task.id))
		let stagedCameraImage = try XCTUnwrap(UIImage(data: stagedCameraData))
		XCTAssertEqual(stagedCameraImage.imageOrientation, .up)
		XCTAssertGreaterThan(stagedCameraImage.size.width, stagedCameraImage.size.height)
		attach(stagedCameraData, name: "Camera staged PNG", type: "public.png")
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let result = try await ScanImport.runTask(id: task.id, store: store, context: database.persistence.container.viewContext, access: access) { _, _, _ in }
		let request = NSFetchRequest<ScanCapture>(entityName: "ScanCapture")
		request.predicate = NSPredicate(format: "parent.id == %@ AND deletedAt == nil", try XCTUnwrap(result.scanID) as NSUUID)
		let pages = try database.persistence.container.viewContext.fetch(request).sorted { $0.order < $1.order }
		XCTAssertEqual(pages.count, 2)
		for (index, page) in pages.enumerated() {
			let full = try XCTUnwrap(UIImage(data: XCTUnwrap(page.imageData)))
			let thumbnail = try XCTUnwrap(UIImage(data: XCTUnwrap(page.thumbnailData)))
			XCTAssertGreaterThan(full.size.width, full.size.height)
			XCTAssertEqual(full.size.width / full.size.height, thumbnail.size.width / thumbnail.size.height, accuracy: 0.05)
			if index == 0 {
				assertClockwiseOrientation(full, file: #filePath, line: #line)
				assertClockwiseOrientation(thumbnail, file: #filePath, line: #line)
				attach(try XCTUnwrap(page.imageData), name: "EXIF imported full", type: "public.jpeg")
				attach(try XCTUnwrap(page.thumbnailData), name: "EXIF imported thumbnail", type: "public.jpeg")
			} else if index == 1 {
				assertClockwiseOrientation(full, file: #filePath, line: #line)
				assertClockwiseOrientation(thumbnail, file: #filePath, line: #line)
				attach(try XCTUnwrap(page.imageData), name: "Camera imported full", type: "public.jpeg")
				attach(try XCTUnwrap(page.thumbnailData), name: "Camera imported thumbnail", type: "public.jpeg")
			}
		}
	}

	private func assertClockwiseOrientation(_ image: UIImage, file: StaticString, line: UInt) {
		guard let cgImage = image.cgImage else {
			XCTFail("Expected decoded image pixels", file: file, line: line)
			return
		}
		let bytesPerPixel = 4
		let bytesPerRow = cgImage.width * bytesPerPixel
		var bytes = [UInt8](repeating: 0, count: bytesPerRow * cgImage.height)
		let context = bytes.withUnsafeMutableBytes { buffer -> Bool in
			guard let context = CGContext(
				data: buffer.baseAddress,
				width: cgImage.width,
				height: cgImage.height,
				bitsPerComponent: 8,
				bytesPerRow: bytesPerRow,
				space: CGColorSpaceCreateDeviceRGB(),
				bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
			) else { return false }
			context.translateBy(x: 0, y: CGFloat(cgImage.height))
			context.scaleBy(x: 1, y: -1)
			context.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
			return true
		}
		guard context else {
			XCTFail("Could not render image pixels", file: file, line: line)
			return
		}
		let x = cgImage.width / 2
		// Bitmap storage is bottom-up even though the input CGImage is displayed upright.
		let topIndex = ((cgImage.height - 9) * bytesPerRow) + x * bytesPerPixel
		let bottomIndex = (8 * bytesPerRow) + x * bytesPerPixel
		let topLuma = Int(bytes[topIndex]) + Int(bytes[topIndex + 1]) + Int(bytes[topIndex + 2])
		let bottomLuma = Int(bytes[bottomIndex]) + Int(bytes[bottomIndex + 1]) + Int(bytes[bottomIndex + 2])
		XCTAssertLessThan(topLuma, 240, "the original left black edge must rotate to the top", file: file, line: line)
		XCTAssertGreaterThan(bottomLuma, 600, "the opposite edge must remain white", file: file, line: line)
	}

	private func attach(_ data: Data, name: String, type: String) {
		let attachment = XCTAttachment(data: data, uniformTypeIdentifier: type)
		attachment.name = name
		attachment.lifetime = .keepAlways
		add(attachment)
	}

	func testTwoFortyOnePagePDFSourcesEachImportFirstFortyAndReportOverflow() async throws {
		let image = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 96)).image { context in
			UIColor.white.setFill()
			context.fill(CGRect(x: 0, y: 0, width: 64, height: 96))
		}
		let document = PDFDocument()
		for index in 0..<41 {
			let page = try XCTUnwrap(PDFPage(image: image))
			document.insert(page, at: index)
		}
		let pdfData = try XCTUnwrap(document.dataRepresentation())
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-pdf-limit-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(requestedSourceCount: 2)
		try store.stageData(pdfData, for: task.id, selectionIndex: 0, fileExtension: "pdf", pageCount: nil)
		try store.stageData(pdfData, for: task.id, selectionIndex: 1, fileExtension: "pdf", pageCount: nil)
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let result = try await ScanImport.runTask(id: task.id, store: store, context: database.persistence.container.viewContext, access: access) { _, _, _ in }
		XCTAssertEqual(result.importedPages, 80)
		XCTAssertEqual(result.skippedOverLimit, 2)
		let request = NSFetchRequest<ScanCapture>(entityName: "ScanCapture")
		request.predicate = NSPredicate(format: "parent.id == %@ AND deletedAt == nil", try XCTUnwrap(result.scanID) as NSUUID)
		let pages = try database.persistence.container.viewContext.fetch(request)
		XCTAssertEqual(pages.count, 80)
		XCTAssertEqual(Set(pages.compactMap { $0.value(forKey: "importSourceID") as? UUID }).count, 2)
		XCTAssertTrue(pages.allSatisfy { (($0.value(forKey: "importPageIndex") as? NSNumber)?.intValue ?? 40) < 40 })
	}

	func testImportResumeDoesNotRestoreSoftDeletedPage() async throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-import-soft-delete-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(requestedSourceCount: 1)
		let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).image { context in
			UIColor.white.setFill(); context.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
		}
		try store.stageData(try XCTUnwrap(image.pngData()), for: task.id, selectionIndex: 0, fileExtension: "png")
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		var writeCount = 0
		store.beforeSaveForTesting = { writeCount += 1; if writeCount == 5 { throw CocoaError(.fileWriteUnknown) } }
		defer { store.beforeSaveForTesting = nil }
		do {
			_ = try await ScanImport.runTask(id: task.id, store: store, context: database.persistence.container.viewContext, access: access) { _, _, _ in }
			XCTFail("the checkpoint write after first page commit should fail")
		} catch { }
		store.beforeSaveForTesting = nil
		let destination = try XCTUnwrap(task.destinationScanID)
		let context = database.persistence.container.viewContext
		let request = NSFetchRequest<ScanCapture>(entityName: "ScanCapture")
		request.predicate = NSPredicate(format: "parent.id == %@ AND importTaskID == %@", destination as NSUUID, task.id as NSUUID)
		let imported = try XCTUnwrap(context.fetch(request).first)
		imported.deletedAt = Date()
		imported.contentRevision += 1
		try context.save()
		let reopened = ScanTaskStore(rootURL: root)
		do {
			_ = try await ScanImport.runTask(id: task.id, store: reopened, context: context, access: access) { _, _, _ in }
			XCTFail("a soft-deleted page must not be restored by resume")
		} catch ScanTaskError.editedPage { }
		XCTAssertEqual(try context.fetch(request).count, 1)
		XCTAssertNotNil(imported.deletedAt)
	}

	func testImportResumeDoesNotRecreateSoftDeletedDestinationScan() async throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-import-deleted-target-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(requestedSourceCount: 2)
		let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).image { context in
			UIColor.white.setFill(); context.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
		}
		let bytes = try XCTUnwrap(image.pngData())
		try store.stageData(bytes, for: task.id, selectionIndex: 0, fileExtension: "png")
		try store.stageData(bytes, for: task.id, selectionIndex: 1, fileExtension: "png")
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		var writeCount = 0
		store.beforeSaveForTesting = { writeCount += 1; if writeCount == 6 { throw CocoaError(.fileWriteUnknown) } }
		defer { store.beforeSaveForTesting = nil }
		do {
			_ = try await ScanImport.runTask(id: task.id, store: store, context: database.persistence.container.viewContext, access: access) { _, _, _ in }
			XCTFail("the checkpoint write after first page commit should fail")
		} catch { }
		store.beforeSaveForTesting = nil
		let destination = try XCTUnwrap(task.destinationScanID)
		let context = database.persistence.container.viewContext
		let request = NSFetchRequest<Scan>(entityName: "Scan")
		request.predicate = NSPredicate(format: "id == %@", destination as NSUUID)
		let scan = try XCTUnwrap(context.fetch(request).first)
		scan.deletedAt = Date()
		try context.save()
		let resumed = ScanTaskStore(rootURL: root)
		do {
			_ = try await ScanImport.runTask(id: task.id, store: resumed, context: context, access: access) { _, _, _ in }
			XCTFail("resume must not recreate a deleted destination scan")
		} catch ScanTaskError.missingDestination { }
		XCTAssertNotNil(scan.deletedAt)
		XCTAssertEqual(scan.capturesArray.count, 1)
	}

	func testImportCancellationKeepsActualSavedPageCountAndResumesRemainingSource() async throws {
		try await assertCancelledImportRecovery(.noOCR)
	}

	func testImportResumesAfterOCRCommitBeforeProgressUpdate() async throws {
		try await assertCancelledImportRecovery(.legacyOCR)
	}

	func testImportResumesAfterRetryingEmptyOCR() async throws {
		try await assertCancelledImportRecovery(.retryAfterFirstGap)
	}

	func testSecondOCRCommitGapRecoversInEitherOrder() async throws {
		try await assertCancelledImportRecovery(.resumeOCRFirst)
		try await assertCancelledImportRecovery(.resumeImportFirst)
	}

	func testImportDoesNotReconcileManualEditsOrReplacementsAsOCR() async throws {
		try await assertCancelledImportRecovery(.corrected)
		try await assertCancelledImportRecovery(.replaced)
	}

	private enum PausedImportScenario {
		case noOCR, legacyOCR, retryAfterFirstGap, resumeOCRFirst, resumeImportFirst, corrected, replaced
	}

	private func assertCancelledImportRecovery(_ scenario: PausedImportScenario) async throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-import-cancel-resume-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(requestedSourceCount: 2)
		let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).image { context in
			UIColor.white.setFill(); context.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
		}
		let bytes = try XCTUnwrap(image.pngData())
		try store.stageData(bytes, for: task.id, selectionIndex: 0, fileExtension: "png")
		try store.stageData(bytes, for: task.id, selectionIndex: 1, fileExtension: "png")
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		var commits = 0
		ScanImport.beforeCommitForTesting = { commits += 1; if commits == 2 { withUnsafeCurrentTask { $0?.cancel() } } }
		defer { ScanImport.beforeCommitForTesting = nil }
		do {
			let runner = Task {
				try await ScanImport.runTask(id: task.id, store: store, context: database.persistence.container.viewContext, access: access) { _, _, _ in }
			}
			_ = try await runner.value
			XCTFail("cancel at the second page commit boundary")
		} catch is CancellationError { }
		let destination = try XCTUnwrap(task.destinationScanID)
		let context = database.persistence.container.viewContext
		let request = NSFetchRequest<ScanCapture>(entityName: "ScanCapture")
		request.predicate = NSPredicate(format: "parent.id == %@ AND deletedAt == nil", destination as NSUUID)
		XCTAssertEqual(try context.fetch(request).count, 1, "cancel preserves the actual database count")
		let resumedStore = ScanTaskStore(rootURL: root)
		let pending = try XCTUnwrap(resumedStore.loadPending().first)
		XCTAssertEqual(pending.orderedPageReferences.count, 1)
		XCTAssertEqual(pending.sources.first?.nextPage, 1)
		let page = try XCTUnwrap(context.fetch(request).first)
		let scan = try XCTUnwrap(page.parent)
		if scenario == .legacyOCR {
			try OcrQueue.commit([], to: page.objectID, expectedImageRevision: page.imageRevision, expectedContentRevision: page.contentRevision,
				coordinator: database.persistence.container.persistentStoreCoordinator, mergingInto: [context],
				access: access.ocrAccess(for: scan, grant: nil), save: { try $0.save() })
			XCTAssertEqual(page.contentRevision, 1)
		} else if scenario != .noOCR {
			let queue = OcrQueue(container: database.persistence.container, taskStore: resumedStore)
			let pageID = try XCTUnwrap(page.id)
			let failedPass = scenario == .retryAfterFirstGap ? 1 : 2
			for pass in 1...2 {
				let finished = expectation(description: "OCR pass \(pass) exited")
				var failNextWrite = false
				queue.recognizeForTesting = { _ in
					pass == 1 ? [] : [ScanOCRValue(order: 0, text: "重试结果", box: CGRect(x: 0.1, y: 0.2, width: 0.4, height: 0.1))]
				}
				queue.afterPageCommitBeforeCheckpointForTesting = { failNextWrite = pass == failedPass }
				resumedStore.beforeSaveForTesting = {
					if failNextWrite { failNextWrite = false; throw CocoaError(.fileWriteUnknown) }
				}
				queue.runDidFinishForTesting = { DispatchQueue.main.async { finished.fulfill() } }
				queue.enqueue(scan, access: access, retryEmptyResults: pass == 2)
				await fulfillment(of: [finished], timeout: 8)
				resumedStore.beforeSaveForTesting = nil
				queue.afterPageCommitBeforeCheckpointForTesting = nil
				queue.runDidFinishForTesting = nil
				XCTAssertEqual(page.contentRevision, Int32(pass))
				let importTask = try resumedStore.checkpoint(id: task.id)
				XCTAssertEqual(importTask.expectedContentRevisions[pageID], Int32(pass == failedPass ? pass - 1 : pass))
				if pass == failedPass {
					let ocr = try XCTUnwrap(resumedStore.loadPending().first(where: { $0.kind == .ocr }))
					let intent = try XCTUnwrap(ocr.pendingOCRCommit)
					XCTAssertNotNil(intent.commitID)
					XCTAssertTrue(OcrQueue.matchesCommittedOCR(intent, page: page))
					if scenario == .resumeOCRFirst {
						let recovered = expectation(forNotification: .scanOcrDidFinish, object: scan.objectID)
						XCTAssertTrue(queue.continueRecognition(ocr, for: scan, access: access, grant: nil))
						await fulfillment(of: [recovered], timeout: 8)
						XCTAssertEqual(try resumedStore.checkpoint(id: task.id).expectedContentRevisions[pageID], 2)
						XCTAssertEqual(page.contentRevision, 2)
					}
				}
			}
			if scenario == .corrected || scenario == .replaced {
				let grant = try await access.authorize(scans: [scan], reason: "Edit a paused import")
				if scenario == .corrected {
					let item = try XCTUnwrap(page.currentOCRItems.first)
					try ScanPageEdits(access: access).correct(item, text: "手工更正", suppressed: true, grant: grant)
				} else {
					try ScanImport.replace(page, with: image, grant: grant, access: access, expectedContentRevision: page.contentRevision)
				}
				do {
					_ = try await ScanImport.runTask(id: task.id, store: resumedStore, context: context, access: access) { _, _, _ in }
					XCTFail("A user edit must not be accepted as an OCR commit.")
				} catch ScanTaskError.editedPage { }
				XCTAssertEqual(try context.fetch(request).count, 1)
				XCTAssertEqual(page.contentRevision, 3)
				XCTAssertEqual(try resumedStore.checkpoint(id: task.id).expectedContentRevisions[pageID], 1)
				return
			}
		}
		let result = try await ScanImport.runTask(id: task.id, store: resumedStore, context: context, access: access) { _, _, _ in }
		XCTAssertEqual(result.importedPages, 2)
		XCTAssertEqual(try context.fetch(request).count, 2)
		XCTAssertEqual(Set(try context.fetch(request).compactMap(\.id)).count, 2)
	}

	func testCheckpointResumeDoesNotDuplicateCompletedPages() async throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-task-restart-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		var store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(requestedSourceCount: 4)
		let image = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 64)).image { renderer in
			UIColor.white.setFill()
			renderer.fill(CGRect(x: 0, y: 0, width: 48, height: 64))
		}
		let sourceData = try XCTUnwrap(image.pngData())
		for index in 0..<3 { try store.stageData(sourceData, for: task.id, selectionIndex: index, fileExtension: "png") }
		try store.stageData(Data("corrupt PDF".utf8), for: task.id, selectionIndex: 3, fileExtension: "pdf", pageCount: nil)
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let pageRequest = NSFetchRequest<ScanCapture>(entityName: "ScanCapture")
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		store.beforeSaveForTesting = { if (try? database.persistence.container.viewContext.count(for: pageRequest)) == 1 { throw CocoaError(.fileWriteUnknown) } }
		defer { store.beforeSaveForTesting = nil }
		do {
			_ = try await ScanImport.runTask(id: task.id, store: store, context: database.persistence.container.viewContext, access: access) { _, _, _ in }
			XCTFail("the checkpoint write after the first committed page should fail")
		} catch { }
		store.beforeSaveForTesting = nil
		let reopenedPersistence = database.reopen()
		defer {
			for attachedStore in reopenedPersistence.container.persistentStoreCoordinator.persistentStores {
				try? reopenedPersistence.container.persistentStoreCoordinator.remove(attachedStore)
			}
		}
		XCTAssertEqual(reopenedPersistence.localStoreState, .durable)
		store = ScanTaskStore(rootURL: root)
		let pending = try store.loadPending()
		XCTAssertEqual(pending.first?.state, .paused)
		var progress: [(Int, Int?, Int)] = []
		let resumed = try await ScanImport.runTask(id: task.id, store: store, context: reopenedPersistence.container.viewContext, access: access) { handled, total, saved in
			progress.append((handled, total, saved))
		}
		let request = NSFetchRequest<ScanCapture>(entityName: "ScanCapture")
		request.predicate = NSPredicate(format: "parent.id == %@ AND deletedAt == nil", try XCTUnwrap(resumed.scanID) as NSUUID)
		let pages = try reopenedPersistence.container.viewContext.fetch(request)
		XCTAssertEqual(resumed.importedPages, 3)
		XCTAssertEqual(resumed.droppedSources, 1, "the invalid source is reported separately from a page decode failure")
		XCTAssertEqual(resumed.droppedPages, 0)
		XCTAssertEqual(resumed.missingAcquisitionCount, 0)
		XCTAssertEqual(progress.first?.0, 2, "restored progress includes one committed page and one already-skipped source")
		XCTAssertEqual(progress.first?.1, 4)
		XCTAssertEqual(progress.first?.2, 1)
		XCTAssertEqual(progress.last?.0, 4)
		XCTAssertEqual(progress.last?.1, 4)
		XCTAssertEqual(progress.last?.2, 3)
		XCTAssertEqual(pages.count, 3)
		XCTAssertEqual(Set(pages.compactMap(\.id)).count, 3)
		XCTAssertEqual(pages.filter { ($0.value(forKey: "importTaskID") as? UUID) == task.id }.count, 3)
	}

	func testCancellationAtCommitBoundaryDoesNotInsertPage() async throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-task-cancel-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(requestedSourceCount: 1)
		let image = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 32)).image { context in
			UIColor.white.setFill()
			context.fill(CGRect(x: 0, y: 0, width: 24, height: 32))
		}
		try store.stageData(try XCTUnwrap(image.pngData()), for: task.id, selectionIndex: 0, fileExtension: "png")
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		ScanImport.beforeCommitForTesting = { withUnsafeCurrentTask { $0?.cancel() } }
		defer { ScanImport.beforeCommitForTesting = nil }
		do {
			_ = try await ScanImport.runTask(id: task.id, store: store, context: database.persistence.container.viewContext, access: access) { _, _, _ in }
			XCTFail("cancellation before the transaction must abort the page commit")
		} catch is CancellationError { }
		let request = NSFetchRequest<ScanCapture>(entityName: "ScanCapture")
		XCTAssertTrue(try database.persistence.container.viewContext.fetch(request).isEmpty)
		XCTAssertEqual(try store.checkpoint(id: task.id).sources.first?.nextPage, 0)
	}

	func testExportEventDoesNotClaimAllDevicesSynced() {
		var reducer = ScanSyncReducer()
		let now = Date(timeIntervalSince1970: 1_800_000_000)
		let export = ScanCloudEventSnapshot(id: UUID(), storeID: "store", kind: .exportData, startDate: now.addingTimeInterval(-4), endDate: now, succeeded: true)
		reducer.record(export)

		XCTAssertEqual(reducer.lastSuccessfulExport, now)
		XCTAssertNil(reducer.lastSuccessfulImport)
		XCTAssertTrue(reducer.observationText(accountStatus: "iCloud 账户可用").contains("本次观察期间"))
		XCTAssertFalse(reducer.observationText(accountStatus: "iCloud 账户可用").contains("全部设备已同步"))
	}

	func testSyncReducerKeepsOverlappingEventsAndTerminalState() {
		var reducer = ScanSyncReducer()
		let start = Date(timeIntervalSince1970: 1_800_000_000)
		let exportID = UUID()
		let importID = UUID()
		reducer.record(ScanCloudEventSnapshot(id: exportID, storeID: "store", kind: .exportData, startDate: start, endDate: nil, succeeded: false))
		reducer.record(ScanCloudEventSnapshot(id: importID, storeID: "store", kind: .importData, startDate: start, endDate: nil, succeeded: false))
		reducer.record(ScanCloudEventSnapshot(id: exportID, storeID: "store", kind: .exportData, startDate: start, endDate: start.addingTimeInterval(3), succeeded: true))
		reducer.record(ScanCloudEventSnapshot(id: exportID, storeID: "store", kind: .exportData, startDate: start, endDate: nil, succeeded: false))

		XCTAssertEqual(Set(reducer.activeEvents.map(\.id)), Set([importID]))
		XCTAssertEqual(reducer.lastSuccessfulExport, start.addingTimeInterval(3))
	}

	func testSyncAdapterRejectsQueuedOldCallbackAfterRestartOnSameContainer() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let status = ScanSyncStatus()
		let container = database.persistence.container
		status.bindForTesting(container: container, storeID: "store")
		let oldGeneration = status.observationGenerationForTesting
		let stale = ScanCloudEventSnapshot(id: UUID(), storeID: "store", kind: .exportData, startDate: Date(), endDate: Date(), succeeded: true)
		status.enqueueObserverSnapshot(stale, from: container, generation: oldGeneration)
		status.stop()
		status.bindForTesting(container: container, storeID: "store")
		await Task.yield(); await Task.yield()
		XCTAssertNil(status.lastSuccessfulExport, "a queued system callback from the previous observer generation must not leak through the same container identity")
		status.stop()
	}

	func testSyncAdapterRejectsUnseenPreEpochEventAndPublishesSetupFailure() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let status = ScanSyncStatus()
		let container = database.persistence.container
		status.bindForTesting(container: container, storeID: "store")
		let oldGeneration = status.observationGenerationForTesting
		let boundary = Date(timeIntervalSince1970: 1_800_000_100)
		status.enqueueAccountChange(from: container, generation: oldGeneration, boundary: boundary)
		await Task.yield(); await Task.yield()
		let oldEvent = ScanCloudEventSnapshot(id: UUID(), storeID: "store", kind: .importData, startDate: boundary.addingTimeInterval(-10), endDate: boundary.addingTimeInterval(1), succeeded: true)
		status.enqueueObserverSnapshot(oldEvent, from: container, generation: oldGeneration)
		let setupFailure = ScanCloudEventSnapshot(id: UUID(), storeID: "store", kind: .setup, startDate: boundary.addingTimeInterval(2), endDate: boundary.addingTimeInterval(3), succeeded: false, errorDomain: "CKErrorDomain", errorCode: 4)
		status.enqueueObserverSnapshot(setupFailure, from: container, generation: status.observationGenerationForTesting)
		await Task.yield(); await Task.yield(); await Task.yield()
		XCTAssertNil(status.lastSuccessfulImport, "an unseen event started before the account epoch must be ignored")
		XCTAssertTrue(status.latestSetupText.contains("准备失败"), status.latestSetupText)
		let currentImport = ScanCloudEventSnapshot(id: UUID(), storeID: "store", kind: .importData, startDate: boundary.addingTimeInterval(4), endDate: boundary.addingTimeInterval(5), succeeded: true)
		status.enqueueObserverSnapshot(currentImport, from: container, generation: status.observationGenerationForTesting)
		await Task.yield(); await Task.yield()
		XCTAssertEqual(status.lastSuccessfulImport, currentImport.endDate)
		status.stop()
	}

	func testQueuedOldAccountNotificationCannotResetNewSameContainerObservation() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let status = ScanSyncStatus()
		let container = database.persistence.container
		status.bindForTesting(container: container, storeID: "store")
		let staleGeneration = status.observationGenerationForTesting
		status.stop()
		status.bindForTesting(container: container, storeID: "store")
		let currentGeneration = status.observationGenerationForTesting
		let eventStart = Date(timeIntervalSince1970: 1_700_000_000)
		let currentEvent = ScanCloudEventSnapshot(id: UUID(), storeID: "store", kind: .exportData, startDate: eventStart, endDate: eventStart.addingTimeInterval(1), succeeded: true)
		status.enqueueObserverSnapshot(currentEvent, from: container, generation: currentGeneration)
		status.enqueueAccountChange(from: container, generation: staleGeneration, boundary: eventStart.addingTimeInterval(2))
		await Task.yield(); await Task.yield(); await Task.yield()
		XCTAssertEqual(status.lastSuccessfulExport, currentEvent.endDate, "an old queued CKAccountChanged callback must not clear the restarted observer's event")
		status.stop()
	}

	func testSyncStatusKeepsSuccessfulImportTimeVisibleAfterLaterFailure() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let status = ScanSyncStatus()
		let container = database.persistence.container
		status.bindForTesting(container: container, storeID: "store")
		let start = Date()
		let success = ScanCloudEventSnapshot(id: UUID(), storeID: "store", kind: .importData, startDate: start, endDate: start.addingTimeInterval(2), succeeded: true)
		status.enqueueObserverSnapshot(success, from: container, generation: status.observationGenerationForTesting)
		await Task.yield(); await Task.yield()
		let failure = ScanCloudEventSnapshot(id: UUID(), storeID: "store", kind: .importData, startDate: start.addingTimeInterval(3), endDate: start.addingTimeInterval(4), succeeded: false, errorDomain: "CKErrorDomain", errorCode: 2)
		status.enqueueObserverSnapshot(failure, from: container, generation: status.observationGenerationForTesting)
		await Task.yield(); await Task.yield()
		XCTAssertTrue(status.latestImportText.contains("导入失败"), status.latestImportText)
		XCTAssertTrue(status.latestImportText.contains("此前本次观察期间成功"), status.latestImportText)
		XCTAssertEqual(status.lastSuccessfulImport, success.endDate)
		status.stop()
	}

	func testPresetDoesNotPersistPrivacyChoices() throws {
		let reference = ScanPageReference(scanID: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!, pageID: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!)
		let preset = ScanExportPreset(
			name: "微信发送",
			kind: .jpeg,
			quality: .sharp,
			filter: .gray,
			paper: .a4,
			targetBytes: 2_000_000
		)
		let encoded = try JSONEncoder().encode(preset)
		let restoredPreset = try JSONDecoder().decode(ScanExportPreset.self, from: encoded)
		let request = restoredPreset.makeRequest(pages: [reference], displayName: "测试")

		XCTAssertEqual(restoredPreset.name, "微信发送")
		XCTAssertEqual(restoredPreset.kind.rawValue, "jpeg")
		XCTAssertEqual(restoredPreset.quality.rawValue, "sharp")
		XCTAssertEqual(restoredPreset.filter.rawValue, "gray")
		XCTAssertEqual(restoredPreset.paper.rawValue, "a4")
		XCTAssertEqual(restoredPreset.targetBytes, 2_000_000)
		XCTAssertEqual(request.pages.map(\.pageID), [reference.pageID])
		XCTAssertEqual(request.kind.rawValue, "jpeg")
		XCTAssertEqual(request.options.quality.rawValue, "sharp")
		XCTAssertEqual(request.options.filter.rawValue, "gray")
		XCTAssertEqual(request.options.paper.rawValue, "a4")
		XCTAssertEqual(request.displayName, "测试")
		XCTAssertNil(request.options.watermark)
		XCTAssertFalse(request.options.redactDigits)
		XCTAssertTrue(request.redactions.isEmpty)
		XCTAssertTrue(request.manualReviewRevisions.isEmpty)
		XCTAssertNil(request.identityLayout)
		XCTAssertTrue(request.additionalQuarterTurns.isEmpty)
		XCTAssertEqual(request.targetBytes, 2_000_000)
	}

	func testRestoredExportCheckpointRejectsChangedOrMissingPagesWithoutUpdatingSnapshot() throws {
		let store = ScanTaskStore(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("scanner-export-restore-\(UUID().uuidString)", isDirectory: true))
		defer { try? FileManager.default.removeItem(at: store.rootURL) }
		let scanID = UUID()
		let firstPage = UUID()
		let secondPage = UUID()
		var task = ScanTaskCheckpoint(kind: .export, destinationScanID: scanID)
		task.orderedPageReferences = [ScanPageReference(scanID: scanID, pageID: firstPage), ScanPageReference(scanID: scanID, pageID: secondPage)]
		task.expectedContentRevisions = [firstPage: 3, secondPage: 8]
		try store.save(task)
		let before = try store.checkpoint(id: task.id)
		XCTAssertThrowsError(try store.validateExportResume(before, liveContentRevisions: [firstPage: 4, secondPage: 8]), "changed pages must reject restoration before the stored revisions are overwritten")
		XCTAssertThrowsError(try store.validateExportResume(before, liveContentRevisions: [firstPage: 3]), "a deleted or unavailable page must reject restoration")
		XCTAssertEqual(try store.checkpoint(id: task.id).expectedContentRevisions, [firstPage: 3, secondPage: 8])
		XCTAssertNoThrow(try store.validateExportResume(before, liveContentRevisions: [firstPage: 3, secondPage: 8]))
	}

	func testOrdinaryExportCheckpointRestoresPresetButNotPrivacyConfirmation() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-export-task-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		let reference = ScanPageReference(scanID: UUID(), pageID: UUID())
		var task = ScanTaskCheckpoint(kind: .export, destinationScanID: reference.scanID)
		task.orderedPageReferences = [reference]
		task.preset = ScanExportPreset(name: "resume", kind: .jpeg, quality: .sharp, filter: .gray, paper: .a4, targetBytes: 2_000_000)
		task.state = .paused
		try store.save(task)
		let restored = try XCTUnwrap(store.loadPending().first)
		XCTAssertEqual(restored.preset?.kind, .jpeg)
		XCTAssertEqual(restored.preset?.quality, .sharp)
		XCTAssertEqual(restored.preset?.filter, .gray)
		XCTAssertEqual(restored.preset?.paper, .a4)
		XCTAssertEqual(restored.preset?.targetBytes, 2_000_000)
		let resumedRequest = try XCTUnwrap(restored.preset).makeRequest(pages: restored.orderedPageReferences, displayName: "恢复导出")
		XCTAssertEqual(resumedRequest.pages, [reference])
		XCTAssertEqual(resumedRequest.kind, .jpeg)
		XCTAssertEqual(resumedRequest.options.quality, .sharp)
		XCTAssertEqual(resumedRequest.options.filter, .gray)
		XCTAssertEqual(resumedRequest.options.paper, .a4)
		XCTAssertEqual(resumedRequest.targetBytes, 2_000_000)
		XCTAssertNil(resumedRequest.options.watermark)
		XCTAssertFalse(resumedRequest.options.redactDigits)
		XCTAssertTrue(resumedRequest.redactions.isEmpty)
		XCTAssertTrue(resumedRequest.manualReviewRevisions.isEmpty)
		XCTAssertNil(resumedRequest.identityLayout)
		let json = String(decoding: try JSONEncoder().encode(restored), as: UTF8.self)
		XCTAssertFalse(json.contains("privacyConfirmed"))
		XCTAssertFalse(json.contains("redactDigits"))
		XCTAssertFalse(json.contains("watermark"))
	}

	func testOCRCheckpointPausesAndResumesAfterFreshAuthorization() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		page.imageRevision = 1
		page.contentRevision = 1
		page.ocrRevision = 0
		try context.save()
		let taskRoot = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-ocr-resume-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: taskRoot) }
		let taskStore = ScanTaskStore(rootURL: taskRoot)
		let queue = OcrQueue(container: database.persistence.container, taskStore: taskStore)
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true }, ocrQueue: queue)
		let grant = try await session.authorize(scans: [scan], reason: "OCR checkpoint test")
		let reachedSave = expectation(description: "OCR pauses before its first durable save")
		let runFinished = expectation(description: "cancelled OCR exits")
		let releaseSave = DispatchSemaphore(value: 0)
		defer { ScanPageTransaction.beforeSaveForTesting = nil }
		ScanPageTransaction.beforeSaveForTesting = {
			reachedSave.fulfill()
			_ = releaseSave.wait(timeout: .now() + 5)
		}
		queue.recognizeForTesting = { _ in [ScanOCRValue(order: 0, text: "重试后识别", box: CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.2))] }
		queue.runDidFinishForTesting = { runFinished.fulfill() }
		queue.enqueue(scan, access: session, grant: grant)
		await fulfillment(of: [reachedSave], timeout: 8)
		XCTAssertEqual(queue.pageProgress[scan.objectID], ScanOCRPageProgress(processed: 1, committed: 0, total: 1), "OCR work is counted as processed before it is durably committed.")
		queue.cancel(scanID: scan.objectID)
		releaseSave.signal()
		await fulfillment(of: [runFinished], timeout: 8)
		ScanPageTransaction.beforeSaveForTesting = nil
		let pending = try XCTUnwrap(taskStore.loadPending().first)
		XCTAssertEqual(pending.kind, .ocr)
		XCTAssertEqual(pending.state, .paused)
		XCTAssertEqual(pending.completedPageIDs.count, 0)
		let freshGrant = try await session.authorize(scans: [scan], reason: "fresh OCR resume authorization")
		let resumed = expectation(description: "resumed OCR finishes")
		queue.runDidFinishForTesting = { resumed.fulfill() }
		XCTAssertTrue(queue.resume(pending, for: scan, access: session, grant: freshGrant))
		await fulfillment(of: [resumed], timeout: 8)
		XCTAssertTrue(try taskStore.loadPending().isEmpty)
		XCTAssertEqual(try XCTUnwrap(page.currentOCRItems.first).transcript, "重试后识别")
		queue.recognizeForTesting = nil
		queue.runDidFinishForTesting = nil
	}

	func testOCRAlreadyCurrentPageIsProcessedButNotCountedAsANewCommit() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 2)
		let pages = scan.capturesArray
		let alreadyCurrent = try XCTUnwrap(pages.first)
		let stale = try XCTUnwrap(pages.last)
		for page in pages { page.imageRevision = 1; page.contentRevision = 1; page.ocrRevision = 0 }
		try ScanTestFixture(context: context).setLines([("留存的现有文字", CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.2))], on: alreadyCurrent)
		stale.ocrRevision = 0
		try context.save()
		let existingText = try XCTUnwrap(alreadyCurrent.currentOCRItems.first?.transcript)
		let taskRoot = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-ocr-skipped-current-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: taskRoot) }
		let taskStore = ScanTaskStore(rootURL: taskRoot)
		let queue = OcrQueue(container: database.persistence.container, taskStore: taskStore)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "count already-current OCR separately")
		var recognitionCount = 0
		queue.recognizeForTesting = { _ in
			recognitionCount += 1
			return [ScanOCRValue(order: 0, text: "新保存的文字", box: CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.2))]
		}
		let expectedProgress = ScanOCRPageProgress(processed: 2, committed: 1, total: 2)
		let terminal = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
			queue.progress[scan.objectID] == nil && queue.pageProgress[scan.objectID] == expectedProgress
		}, object: nil)
		let settled = expectation(forNotification: .scanOcrDidFinish, object: scan.objectID)

		queue.enqueue(scan, access: access, grant: grant)
		await fulfillment(of: [terminal, settled], timeout: 8)
		XCTAssertEqual(recognitionCount, 1, "The already-current page is visited but does not need recognition or a new durable commit.")
		XCTAssertEqual(alreadyCurrent.currentOCRItems.first?.transcript, existingText, "Skipped current OCR remains untouched.")
		XCTAssertEqual(stale.currentOCRItems.first?.transcript, "新保存的文字")
		XCTAssertTrue(try taskStore.loadPending().isEmpty)
		queue.recognizeForTesting = nil
	}

	func testManualOCRRetriesOnlyEmptyResultsAndSurvivesPause() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(pageCount: 2)
		let emptyPage = try XCTUnwrap(scan.capturesArray.first)
		let editedPage = try XCTUnwrap(scan.capturesArray.last)
		let store = ScanTaskStore(rootURL: database.directoryURL.appendingPathComponent("tasks", isDirectory: true))
		let queue = OcrQueue(container: database.persistence.container, taskStore: store)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true }, ocrQueue: queue)
		let grant = try await access.authorize(scans: [scan], reason: "Retry empty OCR")
		try OcrQueue.commit([], to: emptyPage.objectID, expectedImageRevision: emptyPage.imageRevision, expectedContentRevision: emptyPage.contentRevision,
			coordinator: database.persistence.container.persistentStoreCoordinator, mergingInto: [context],
			access: access.ocrAccess(for: scan, grant: grant), save: { try $0.save() })
		let box = CGRect(x: 0.1, y: 0.2, width: 0.4, height: 0.1)
		try fixture.setLines([("原文", box)], on: editedPage)
		let corrected = try XCTUnwrap(editedPage.currentOCRItems.first)
		try ScanPageEdits(access: access).correct(corrected, text: "人工更正", suppressed: true, grant: grant)
		let editedRevision = editedPage.contentRevision
		var calls = 0
		let started = expectation(description: "empty page retry started")
		let release = DispatchSemaphore(value: 0)
		defer { release.signal() }
		queue.recognizeForTesting = { _ in
			calls += 1
			if calls == 1 {
				started.fulfill()
				_ = release.wait(timeout: .now() + 8)
			}
			return [ScanOCRValue(order: 0, text: "重试成功", box: box)]
		}
		let skipped = expectation(forNotification: .scanOcrDidFinish, object: scan.objectID)
		let skippedRun = expectation(description: "automatic OCR exited")
		queue.runDidFinishForTesting = { skippedRun.fulfill() }
		queue.enqueue(scan, access: access, grant: grant)
		await fulfillment(of: [skipped, skippedRun], timeout: 8)
		XCTAssertEqual(calls, 0)
		let paused = expectation(description: "cancelled retry exited")
		queue.runDidFinishForTesting = { paused.fulfill() }
		queue.enqueue(scan, access: access, grant: grant, retryEmptyResults: true)
		await fulfillment(of: [started], timeout: 8)
		let running = try XCTUnwrap(store.loadPending().first)
		XCTAssertFalse(queue.continueRecognition(running, for: scan, access: access, grant: grant))
		queue.cancel(scanID: scan.objectID)
		release.signal()
		await fulfillment(of: [paused], timeout: 8)
		queue.runDidFinishForTesting = nil
		let checkpoint = try XCTUnwrap(store.loadPending().first)
		XCTAssertEqual(checkpoint.retryEmptyOCRResults, true)
		let finished = expectation(forNotification: .scanOcrDidFinish, object: scan.objectID)
		XCTAssertTrue(queue.continueRecognition(checkpoint, for: scan, access: access, grant: grant))
		await fulfillment(of: [finished], timeout: 8)
		XCTAssertEqual(calls, 2)
		XCTAssertEqual(emptyPage.currentOCRItems.first?.transcript, "重试成功")
		XCTAssertEqual(editedPage.contentRevision, editedRevision)
		XCTAssertEqual(editedPage.currentOCRItems.first?.correctedText, "人工更正")
		XCTAssertEqual(editedPage.currentOCRItems.first?.isSuppressed, true)
		XCTAssertTrue(try store.loadPending().isEmpty)
	}

	func testOCRRejectsAmbiguousPageIDsWithoutReplacingCheckpoint() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 2)
		let pages = scan.capturesArray
		let store = ScanTaskStore(rootURL: database.directoryURL.appendingPathComponent("tasks", isDirectory: true))
		let queue = OcrQueue(container: database.persistence.container, taskStore: store)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true }, ocrQueue: queue)
		let grant = try await access.authorize(scans: [scan], reason: "Validate OCR page IDs")
		let scanID = try XCTUnwrap(scan.id)
		let pageID = try XCTUnwrap(pages[0].id)
		var checkpoint = ScanTaskCheckpoint(kind: .ocr, destinationScanID: scanID)
		checkpoint.orderedPageReferences = [ScanPageReference(scanID: scanID, pageID: pageID)]
		checkpoint.expectedContentRevisions = [pageID: pages[0].contentRevision]
		checkpoint.state = .paused
		try store.save(checkpoint)
		pages[1].id = pageID
		try context.save()
		queue.enqueue(scan, access: access, grant: grant)
		queue.enqueue(capture: pages[0], access: access, grant: grant)
		XCTAssertFalse(queue.enqueueConfirmedReRecognition(capture: pages[0], confirmedContentRevision: pages[0].contentRevision, access: access, grant: grant))
		XCTAssertFalse(queue.continueRecognition(checkpoint, for: scan, access: access, grant: grant))
		XCTAssertFalse(queue.isRunning(scan))
		XCTAssertEqual(try store.loadPending().map(\.id), [checkpoint.id])
		XCTAssertEqual(try store.checkpoint(id: checkpoint.id).state, .paused)
	}

	func testOCRStaleLastPageCommitPreservesNewerEditAndNeverReportsItCommitted() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		page.imageRevision = 1
		page.contentRevision = 1
		page.ocrRevision = 0
		try context.save()
		let sourceImage = try XCTUnwrap(page.imageData)
		let taskRoot = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-ocr-stale-final-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: taskRoot) }
		let taskStore = ScanTaskStore(rootURL: taskRoot)
		let queue = OcrQueue(container: database.persistence.container, taskStore: taskStore)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "preserve edit after OCR recognition")
		queue.recognizeForTesting = { _ in
			[ScanOCRValue(order: 0, text: "过期识别结果不得覆盖", box: CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.2))]
		}
		var newerEditSaved = false
		ScanPageTransaction.beforeSaveForTesting = {
			guard !newerEditSaved else { return }
			newerEditSaved = true
			context.performAndWait {
				guard let current = try? context.existingObject(with: page.objectID) as? ScanCapture else { return }
				current.rotationQuarterTurns = 1
				current.contentRevision += 1
				try? context.save()
			}
		}
		defer { ScanPageTransaction.beforeSaveForTesting = nil }
		let expectedProgress = ScanOCRPageProgress(processed: 1, committed: 0, total: 1)
		let terminal = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
			queue.progress[scan.objectID] == nil && queue.pageProgress[scan.objectID] == expectedProgress
		}, object: nil)
		let settled = expectation(forNotification: .scanOcrDidFinish, object: scan.objectID)

		queue.enqueue(scan, access: access, grant: grant)
		await fulfillment(of: [terminal, settled], timeout: 8)
		context.refresh(page, mergeChanges: true)
		XCTAssertTrue(newerEditSaved, "The SQLite edit must land after OCR recognition and before the real transaction commit.")
		XCTAssertEqual(page.rotationQuarterTurns, 1)
		XCTAssertEqual(page.contentRevision, 2)
		XCTAssertEqual(page.ocrRevision, 0, "Rejected stale OCR must not mark the newer page revision recognized.")
		XCTAssertEqual(page.imageData, sourceImage, "The concurrent page edit and stale OCR rejection preserve the original image bytes.")
		XCTAssertTrue(page.currentOCRItems.isEmpty, "The refused OCR result must not replace or create recognized text.")
		XCTAssertTrue(try taskStore.loadPending().isEmpty)
		queue.recognizeForTesting = nil
	}

	func testCanceledRecoveryPickerCannotHijackOrClearLaterSelection() {
		var state = ScanRecoverySelectionState()
		let taskID = UUID()
		let old = state.begin(taskID: taskID, target: .source(UUID()))
		state.dismiss(old.id, selectionAvailable: false)
		XCTAssertNil(state.active, "Canceling with no selected photo clears that recovery target.")
		state.begin(taskID: taskID, target: .source(UUID()))
		state.cancel()
		XCTAssertNil(state.active, "Beginning a normal import clears any stale recovery target.")

		let sourceID = UUID()
		let sourceSelection = state.begin(taskID: taskID, target: .source(sourceID))
		state.dismiss(sourceSelection.id, selectionAvailable: true)
		XCTAssertTrue(state.accept(sourceSelection.id), "A selection callback arriving after picker dismissal still belongs to the retained source-replacement operation.")
		XCTAssertEqual(sourceSelection.target, .source(sourceID), "Target identity is retained until acquisition finishes.")
		XCTAssertTrue(state.finish(sourceSelection.id))

		let slotSelection = state.begin(taskID: taskID, target: .selection(2))
		XCTAssertTrue(state.accept(slotSelection.id))
		state.dismiss(slotSelection.id, selectionAvailable: false)
		XCTAssertTrue(state.accepts(slotSelection.id), "A dismissal callback after a delivered selection cannot cancel that accepted missing-slot operation.")
		let newOperation = state.begin(taskID: UUID(), target: .source(UUID()))
		XCTAssertFalse(state.finish(slotSelection.id), "A late old callback cannot clear a newer source-replacement target.")
		XCTAssertTrue(state.accepts(newOperation.id))
		XCTAssertEqual(state.active?.target, newOperation.target)
	}

	func testOCRPartialCompletionResumeDoesNotRecognizeCommittedPageAgain() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 2)
		for page in scan.capturesArray { page.imageRevision = 1; page.contentRevision = 1; page.ocrRevision = 0 }
		try context.save()
		let taskRoot = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-ocr-reconcile-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: taskRoot) }
		let firstStore = ScanTaskStore(rootURL: taskRoot)
		let firstQueue = OcrQueue(container: database.persistence.container, taskStore: firstStore)
		let firstSession = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true }, ocrQueue: firstQueue)
		let firstGrant = try await firstSession.authorize(scans: [scan], reason: "OCR partial resume test")
		let secondSave = expectation(description: "second page reaches pre-commit point")
		let firstRunFinished = expectation(description: "first OCR queue run has settled")
		let releaseSecondSave = DispatchSemaphore(value: 0)
		var saveCount = 0
		defer { ScanPageTransaction.beforeSaveForTesting = nil }
		ScanPageTransaction.beforeSaveForTesting = {
			saveCount += 1
			if saveCount == 2 {
				secondSave.fulfill()
				_ = releaseSecondSave.wait(timeout: .now() + 5)
			}
		}
		var recognitionCount = 0
		firstQueue.recognizeForTesting = { _ in
			recognitionCount += 1
			return [ScanOCRValue(order: 0, text: "第\(recognitionCount)次识别", box: CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.2))]
		}
		firstQueue.runDidFinishForTesting = { firstRunFinished.fulfill() }
		firstQueue.enqueue(scan, access: firstSession, grant: firstGrant)
		await fulfillment(of: [secondSave], timeout: 8)
		XCTAssertEqual(firstQueue.pageProgress[scan.objectID], ScanOCRPageProgress(processed: 2, committed: 1, total: 2), "The UI counters distinguish recognized pages from pages already committed.")
		firstQueue.cancel(scanID: scan.objectID)
		releaseSecondSave.signal()
		await fulfillment(of: [firstRunFinished], timeout: 8)
		ScanPageTransaction.beforeSaveForTesting = nil
		let checkpoint = try XCTUnwrap(firstStore.loadPending().first)
		XCTAssertEqual(checkpoint.completedPageIDs.count, 1)
		let committedPageID = try XCTUnwrap(checkpoint.completedPageIDs.first)
		let secondStore = ScanTaskStore(rootURL: taskRoot)
		let secondQueue = OcrQueue(container: database.persistence.container, taskStore: secondStore)
		let secondSession = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true }, ocrQueue: secondQueue)
		let renewedGrant = try await secondSession.authorize(scans: [scan], reason: "reauthorize resumed OCR")
		let resumedFinished = expectation(description: "resumed OCR finishes")
		secondQueue.recognizeForTesting = { _ in
			recognitionCount += 1
			return [ScanOCRValue(order: 0, text: "恢复后识别", box: CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.2))]
		}
		secondQueue.runDidFinishForTesting = { resumedFinished.fulfill() }
		XCTAssertTrue(secondQueue.resume(checkpoint, for: scan, access: secondSession, grant: renewedGrant))
		await fulfillment(of: [resumedFinished], timeout: 8)
		let terminalProgress = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
			secondQueue.progress[scan.objectID] == nil
				&& secondQueue.pageProgress[scan.objectID] == ScanOCRPageProgress(processed: 2, committed: 2, total: 2)
		}, object: nil)
		await fulfillment(of: [terminalProgress], timeout: 8)
		XCTAssertEqual(recognitionCount, 3, "the already-completed first page must not be recognized twice")
		XCTAssertTrue(try secondStore.loadPending().isEmpty)
		let pages = scan.capturesArray
		XCTAssertEqual(pages.first(where: { $0.id == committedPageID })?.currentOCRItems.first?.transcript, "第1次识别")
		XCTAssertEqual(pages.filter { $0.id != committedPageID }.first?.currentOCRItems.first?.transcript, "恢复后识别")
		firstQueue.recognizeForTesting = nil
		firstQueue.runDidFinishForTesting = nil
		secondQueue.recognizeForTesting = nil
		secondQueue.runDidFinishForTesting = nil
	}

	func testOCRPendingResumeThenConfirmedReRecognitionRunsCompletedPrefixPage() async throws {
		try await assertPendingOCRMerge(.confirmLast)
	}

	func testOCRPendingConfirmedReRecognitionThenResumeKeepsLastRequestSemantics() async throws {
		try await assertPendingOCRMerge(.resumeLast)
	}

	func testOCRPendingResumeThenOrdinaryRequestReopensOnlyReplacedPage() async throws {
		try await assertPendingOCRMerge(.unchanged)
		try await assertPendingOCRMerge(.replaced)
	}

	private enum PendingPrefixRequest {
		case confirmLast, resumeLast, unchanged, replaced
	}

	private func assertPendingOCRMerge(_ request: PendingPrefixRequest) async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 2)
		let pages = scan.capturesArray
		let prefixPage = try XCTUnwrap(pages.first)
		let activePage = try XCTUnwrap(pages.last)
		for page in pages { page.imageRevision = 1; page.contentRevision = 1; page.ocrRevision = 0 }
		prefixPage.ocrRevision = 1
		try context.save()

		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-ocr-queue-merge-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		let queue = OcrQueue(container: database.persistence.container, taskStore: store)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true }, ocrQueue: queue)
		let grant = try await access.authorize(scans: [scan], reason: "OCR queue merge regression")
		let activeRecognitionReached = expectation(description: "active B recognition reaches bounded barrier")
		let releaseActiveRecognition = DispatchSemaphore(value: 0)
		var activeRecognitionCount = 0
		queue.recognizeForTesting = { _ in
			activeRecognitionCount += 1
			if activeRecognitionCount == 1 {
				activeRecognitionReached.fulfill()
				_ = releaseActiveRecognition.wait(timeout: .now() + 8)
			}
			return [ScanOCRValue(order: 0, text: "active-B", box: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.2))]
		}
		let runsFinished = expectation(description: "active and merged queue runs finish")
		var finishedRunCount = 0
		queue.runDidFinishForTesting = {
			finishedRunCount += 1
			if finishedRunCount == 2 { runsFinished.fulfill() }
		}
		queue.enqueue(capture: activePage, access: access, grant: grant)
		await fulfillment(of: [activeRecognitionReached], timeout: 8)

		var checkpoint = ScanTaskCheckpoint(kind: .ocr, destinationScanID: try XCTUnwrap(scan.id))
		checkpoint.orderedPageReferences = pages.map { ScanPageReference(scanID: scan.id!, pageID: $0.id!) }
		checkpoint.expectedContentRevisions = Dictionary(uniqueKeysWithValues: pages.map { ($0.id!, $0.contentRevision) })
		checkpoint.expectedImageRevisions = Dictionary(uniqueKeysWithValues: pages.map { ($0.id!, $0.imageRevision) })
		checkpoint.completedPageIDs = [try XCTUnwrap(prefixPage.id)]
		checkpoint.state = .paused
		try store.save(checkpoint)

		if request == .resumeLast {
			XCTAssertTrue(queue.enqueueConfirmedReRecognition(capture: prefixPage, confirmedContentRevision: prefixPage.contentRevision, access: access, grant: grant))
			XCTAssertTrue(queue.resume(checkpoint, for: scan, access: access, grant: grant))
		} else {
			XCTAssertTrue(queue.resume(checkpoint, for: scan, access: access, grant: grant))
			if request == .confirmLast {
				XCTAssertTrue(queue.enqueueConfirmedReRecognition(capture: prefixPage, confirmedContentRevision: prefixPage.contentRevision, access: access, grant: grant))
			} else {
				if request == .replaced {
					let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 48)).image { renderer in
						UIColor.black.setFill()
						renderer.fill(CGRect(x: 0, y: 0, width: 40, height: 48))
					}
					try ScanImport.replace(prefixPage, with: image, grant: grant, access: access, expectedContentRevision: prefixPage.contentRevision)
				}
				queue.enqueue(capture: prefixPage, access: access, grant: grant)
			}
		}
		let shouldRecognize = request == .confirmLast || request == .replaced
		let expectedRevision = prefixPage.contentRevision + (shouldRecognize ? 1 : 0)
		releaseActiveRecognition.signal()
		await fulfillment(of: [runsFinished], timeout: 15)
		let expectedPrefixText = shouldRecognize ? "active-B" : nil
		let commitsVisible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
			prefixPage.contentRevision == expectedRevision
				&& prefixPage.currentOCRItems.first?.transcript == expectedPrefixText
				&& activePage.currentOCRItems.first?.transcript == "active-B"
		}, object: nil)
		await fulfillment(of: [commitsVisible], timeout: 8)

		XCTAssertEqual(activeRecognitionCount, shouldRecognize ? 2 : 1)
		XCTAssertEqual(prefixPage.contentRevision, expectedRevision)
		XCTAssertEqual(prefixPage.ocrRevision, prefixPage.imageRevision)
		XCTAssertEqual(prefixPage.currentOCRItems.first?.transcript, expectedPrefixText)
		XCTAssertEqual(activePage.currentOCRItems.first?.transcript, "active-B")
		XCTAssertTrue(try store.loadPending().isEmpty, "completed merged tasks must be removed")
		XCTAssertEqual(queue.pageProgress[scan.objectID], ScanOCRPageProgress(processed: 2, committed: 1, total: 2))
		queue.recognizeForTesting = nil
		queue.runDidFinishForTesting = nil
	}

	func testOCRResumeManifestFailureKeepsOriginalTaskAndDoesNotRunRecognizer() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let scan = try ScanTestFixture(context: database.persistence.container.viewContext).makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		page.imageRevision = 1; page.contentRevision = 1; page.ocrRevision = 0
		try database.persistence.container.viewContext.save()
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-ocr-resume-write-failure-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		var checkpoint = ScanTaskCheckpoint(kind: .ocr, destinationScanID: try XCTUnwrap(scan.id))
		let pageID = try XCTUnwrap(page.id)
		checkpoint.orderedPageReferences = [ScanPageReference(scanID: try XCTUnwrap(scan.id), pageID: pageID)]
		checkpoint.expectedContentRevisions[pageID] = page.contentRevision
		checkpoint.state = .paused
		try store.save(checkpoint)
		let queue = OcrQueue(container: database.persistence.container, taskStore: store)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true }, ocrQueue: queue)
		let grant = try await access.authorize(scans: [scan], reason: "OCR task write failure")
		var recognizerCalls = 0
		queue.recognizeForTesting = { _ in recognizerCalls += 1; return [] }
		store.beforeSaveForTesting = { throw CocoaError(.fileWriteUnknown) }
		defer { store.beforeSaveForTesting = nil; queue.recognizeForTesting = nil }
		XCTAssertFalse(queue.resume(checkpoint, for: scan, access: access, grant: grant))
		XCTAssertFalse(queue.continueRecognition(checkpoint, for: scan, access: access, grant: grant))
		page.contentRevision += 1
		try database.persistence.container.viewContext.save()
		XCTAssertFalse(queue.continueRecognition(checkpoint, for: scan, access: access, grant: grant))
		XCTAssertFalse(queue.isRunning(scan))
		XCTAssertEqual(recognizerCalls, 0)
		let retained = try XCTUnwrap(store.loadPending().first)
		XCTAssertEqual(retained.id, checkpoint.id)
		XCTAssertEqual(retained.state, .paused)
		XCTAssertEqual(retained.expectedContentRevisions, checkpoint.expectedContentRevisions)
	}

	func testOCRDurableCommitWithFailedCheckpointReconcilesAfterSQLiteReopen() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 2)
		for page in scan.capturesArray { page.imageRevision = 1; page.contentRevision = 1; page.ocrRevision = 0 }
		try context.save()
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-ocr-commit-gap-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let firstStore = ScanTaskStore(rootURL: root)
		let firstQueue = OcrQueue(container: database.persistence.container, taskStore: firstStore)
		let firstAccess = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true }, ocrQueue: firstQueue)
		let firstGrant = try await firstAccess.authorize(scans: [scan], reason: "OCR durable commit gap")
		let failed = expectation(description: "checkpoint failure stops old runner")
		var recognitionCount = 0
		firstQueue.recognizeForTesting = { _ in
			recognitionCount += 1
			return [ScanOCRValue(order: 0, text: "durable-\(recognitionCount)", box: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1))]
		}
		var failNextManifestSave = false
		firstStore.beforeSaveForTesting = {
			if failNextManifestSave { failNextManifestSave = false; throw CocoaError(.fileWriteUnknown) }
		}
		firstQueue.afterPageCommitBeforeCheckpointForTesting = { failNextManifestSave = true }
		firstQueue.runDidFinishForTesting = { failed.fulfill() }
		firstQueue.enqueue(scan, access: firstAccess, grant: firstGrant)
		await fulfillment(of: [failed], timeout: 8)
		firstStore.beforeSaveForTesting = nil
		firstQueue.afterPageCommitBeforeCheckpointForTesting = nil
		let pending = try XCTUnwrap(firstStore.loadPending().first)
		XCTAssertNotNil(pending.pendingOCRCommit)
		XCTAssertEqual(pending.completedPageIDs.count, 0)
		let scanID = try XCTUnwrap(scan.id)
		let reopenedPersistence = database.reopen()
		defer { for attachedStore in reopenedPersistence.container.persistentStoreCoordinator.persistentStores { try? reopenedPersistence.container.persistentStoreCoordinator.remove(attachedStore) } }
		let reopenedContext = reopenedPersistence.container.viewContext
		let scanRequest = NSFetchRequest<Scan>(entityName: "Scan")
		scanRequest.predicate = NSPredicate(format: "id == %@", scanID as NSUUID)
		let reopenedScan = try XCTUnwrap(reopenedContext.fetch(scanRequest).first)
		let secondStore = ScanTaskStore(rootURL: root)
		let secondQueue = OcrQueue(container: reopenedPersistence.container, taskStore: secondStore)
		let secondAccess = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true }, ocrQueue: secondQueue)
		let secondGrant = try await secondAccess.authorize(scans: [reopenedScan], reason: "OCR resume after process restart")
		let finished = expectation(description: "resumed OCR completes remaining page")
		secondQueue.recognizeForTesting = { _ in
			recognitionCount += 1
			return [ScanOCRValue(order: 0, text: "resumed-\(recognitionCount)", box: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1))]
		}
		secondQueue.runDidFinishForTesting = { finished.fulfill() }
		XCTAssertTrue(secondQueue.resume(pending, for: reopenedScan, access: secondAccess, grant: secondGrant))
		await fulfillment(of: [finished], timeout: 8)
		XCTAssertEqual(recognitionCount, 2, "a durable first-page OCR result is reconciled, not recognized again")
		XCTAssertTrue(try secondStore.loadPending().isEmpty)
		XCTAssertEqual(reopenedScan.capturesArray.filter { $0.ocrRevision == $0.imageRevision }.count, 2)
	}

	func testOCRPendingCommitDoesNotOverrideLaterContentOrImageEdits() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 2)
		let editedPage = try XCTUnwrap(scan.capturesArray.first)
		let imageChangedPage = try XCTUnwrap(scan.capturesArray.last)
		for page in scan.capturesArray { page.imageRevision = 1; page.contentRevision = 1; page.ocrRevision = 0 }
		editedPage.contentRevision = 3
		imageChangedPage.contentRevision = 2
		imageChangedPage.imageRevision = 2
		try context.save()
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-ocr-edit-guard-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		let queue = OcrQueue(container: database.persistence.container, taskStore: store)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true }, ocrQueue: queue)
		let grant = try await access.authorize(scans: [scan], reason: "OCR edit guard")
		for (page, imageRevision) in [(editedPage, Int32(1)), (imageChangedPage, Int32(1))] {
			let pageID = try XCTUnwrap(page.id)
			var checkpoint = ScanTaskCheckpoint(kind: .ocr, destinationScanID: try XCTUnwrap(scan.id))
			checkpoint.orderedPageReferences = [ScanPageReference(scanID: try XCTUnwrap(scan.id), pageID: pageID)]
			checkpoint.expectedContentRevisions[pageID] = 1
			checkpoint.expectedImageRevisions = [pageID: imageRevision]
			checkpoint.pendingOCRCommit = ScanOCRCommitIntent(pageID: pageID, expectedContentRevision: 1, expectedImageRevision: imageRevision, resultDigest: String(repeating: "0", count: 64))
			try store.save(checkpoint)
			XCTAssertFalse(queue.resume(checkpoint, for: scan, access: access, grant: grant), "a later human content/image edit must not be reconciled as this task's OCR commit")
		}
		XCTAssertEqual(editedPage.contentRevision, 3)
		XCTAssertEqual(imageChangedPage.imageRevision, 2)
	}

	func testOCRCopyPreservesOrJoinsRecognizedLines() throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let scan = try ScanTestFixture(context: persistence.container.viewContext).makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		try ScanTestFixture(context: persistence.container.viewContext).setLines([
			("第一行", CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.1)),
			("第二行", CGRect(x: 0.1, y: 0.3, width: 0.4, height: 0.1))
		], on: page)
		let items = page.currentOCRItems
		XCTAssertEqual(ScanTextCopy.text(from: items, preserveLineBreaks: true), "第一行\n第二行")
		XCTAssertEqual(ScanTextCopy.text(from: items, preserveLineBreaks: false), "第一行 第二行")
		let ids = try items.map { try XCTUnwrap($0.id) }
		let drafts = ScanTextCopy.drafts(from: items, textOverrides: [ids[0]: "未保存修订", ids[1]: "被隐藏"], suppressedIDs: [ids[1]])
		XCTAssertEqual(ScanTextCopy.text(from: drafts, preserveLineBreaks: true), "未保存修订")
		XCTAssertEqual(ScanTextCopy.text(from: drafts, preserveLineBreaks: false), "未保存修订")
	}

	func testReceiptReOCRPreservesConfirmedFields() throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let scan = try ScanTestFixture(context: persistence.container.viewContext).makeScan(pageCount: 1)
		scan.scanCategory = .receipt
		scan.merchant = "用户已确认商户"
		scan.amountText = "12.30"
		scan.receiptCurrency = "CNY"
		scan.receiptDate = Date(timeIntervalSince1970: 1_700_000_000)
		scan.receiptConfirmedAt = Date()
		try ScanTestFixture(context: persistence.container.viewContext).setLines([
			("新商户", CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.1)),
			("合计 99.99", CGRect(x: 0.1, y: 0.3, width: 0.3, height: 0.1)),
			("2025-01-02", CGRect(x: 0.1, y: 0.5, width: 0.3, height: 0.1))
		], on: try XCTUnwrap(scan.capturesArray.first))

		ReceiptParser.apply(to: scan)
		let suggestions = ReceiptParser.suggestions(for: scan)

		XCTAssertEqual(scan.merchant, "用户已确认商户")
		XCTAssertEqual(scan.amountText, "12.30")
		XCTAssertEqual(scan.receiptCurrency, "CNY")
		XCTAssertEqual(scan.receiptDate, Date(timeIntervalSince1970: 1_700_000_000))
		XCTAssertEqual(suggestions.merchant, "新商户")
		XCTAssertEqual(suggestions.amountText, "99.99")
		XCTAssertNotNil(suggestions.date, "explicitly adopting OCR suggestions must be available without overwriting confirmed values")
	}

	func testReceiptMonthAndCurrencyTotals() async throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let context = persistence.container.viewContext
		let first = try ScanTestFixture(context: context).makeScan(pageCount: 0)
		let second = try ScanTestFixture(context: context).makeScan(pageCount: 0)
		let otherMonth = try ScanTestFixture(context: context).makeScan(pageCount: 0)
		let foreignCurrency = try ScanTestFixture(context: context).makeScan(pageCount: 0)
		let unknownDate = try ScanTestFixture(context: context).makeScan(pageCount: 0)
		let nextMonth = try ScanTestFixture(context: context).makeScan(pageCount: 0)
		for scan in [first, second, otherMonth, foreignCurrency, unknownDate, nextMonth] { scan.scanCategory = .receipt; scan.receiptConfirmedAt = Date() }
		first.amountText = "0.10"; first.receiptCurrency = "CNY"
		second.amountText = "0.20"; second.receiptCurrency = "CNY"
		otherMonth.amountText = "9.00"; otherMonth.receiptCurrency = "CNY"
		foreignCurrency.amountText = "0.50"; foreignCurrency.receiptCurrency = "EUR"
		unknownDate.amountText = "99.00"; unknownDate.receiptCurrency = "CNY"
		nextMonth.amountText = "7.00"; nextMonth.receiptCurrency = "CNY"; nextMonth.merchant = "下月收据"
		var calendar = Calendar(identifier: .gregorian)
		calendar.timeZone = TimeZone(secondsFromGMT: 0)!
		let month = calendar.date(from: DateComponents(year: 2025, month: 4, day: 15))!
		first.receiptDate = calendar.date(from: DateComponents(year: 2025, month: 4, day: 1))
		second.receiptDate = calendar.date(from: DateComponents(year: 2025, month: 4, day: 28))
		otherMonth.receiptDate = calendar.date(from: DateComponents(year: 2025, month: 3, day: 31))
		foreignCurrency.receiptDate = calendar.date(from: DateComponents(year: 2025, month: 4, day: 9))
		nextMonth.receiptDate = calendar.date(from: DateComponents(year: 2025, month: 5, day: 1))
		let scans = [first, second, otherMonth, foreignCurrency, unknownDate, nextMonth]
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: scans, reason: "receipt test")
		let receipts = ScanReceipts(access: access)
		let totals = try receipts.totals(scans: scans, month: month, calendar: calendar, grant: grant)

		XCTAssertEqual(totals["CNY"], Decimal(string: "0.30"))
		XCTAssertEqual(totals["EUR"], Decimal(string: "0.50"))
		XCTAssertEqual(try receipts.monthlyItems(scans: scans, month: month, calendar: calendar, grant: grant).count, 3, "the month starts inclusively and ends exclusively")
		XCTAssertEqual(try receipts.unknownDateItems(scans: scans, month: month, calendar: calendar, grant: grant).count, 1)
		let csv = String(decoding: try receipts.csv(scans: scans, month: month, calendar: calendar, grant: grant), as: UTF8.self)
		XCTAssertTrue(csv.contains("2025-04-01"), "the first instant of the selected month is included")
		XCTAssertFalse(csv.contains("下月收据"), "the first instant of next month is excluded")
	}

	func testReceiptCSVEscapesFormulaAndNewlines() async throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 0)
		scan.scanCategory = .receipt
		scan.merchant = "\u{0001}=HYPERLINK(\"x\",\"x\")\n商户,二号"
		scan.amountText = "0.30"
		scan.receiptCurrency = "CNY"
		scan.receiptConfirmedAt = Date()
		var calendar = Calendar(identifier: .gregorian)
		calendar.timeZone = TimeZone(secondsFromGMT: 0)!
		let date = calendar.date(from: DateComponents(year: 2025, month: 4, day: 2))!
		scan.receiptDate = date
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "receipt csv test")
		let csv = try ScanReceipts(access: access).csv(scans: [scan], month: date, calendar: calendar, grant: grant)
		let csvText = try XCTUnwrap(String(data: csv, encoding: .utf8))
		XCTAssertTrue(csvText.contains("'\u{0001}=HYPERLINK"))
		XCTAssertTrue(csvText.contains("\"'\u{0001}=HYPERLINK(\"\"x\"\",\"\"x\"\")\n商户,二号\""))
	}

	func testReceiptConfirmationValidatesAmountAndPersistsFields() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let persistence = database.persistence
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		scan.scanCategory = .receipt
		XCTAssertTrue(ScanSave.context(context))
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "receipt confirm test")
		let date = Date(timeIntervalSince1970: 1_700_000_000)
		try ScanReceipts(access: access).confirm(ScanReceiptDraft(merchant: "商户", date: date, amount: Decimal(string: "0.30"), currency: "cny", reimbursed: true), for: scan, grant: grant)
		XCTAssertEqual(scan.merchant, "商户")
		XCTAssertEqual(scan.amountText, "0.3")
		XCTAssertEqual(scan.receiptCurrency, "CNY")
		XCTAssertEqual(scan.receiptDate, date)
		XCTAssertEqual(scan.reimbursementRaw, "reimbursed")
		XCTAssertNotNil(scan.receiptConfirmedAt)
		let expectedDate = date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(SettingsStore.shared.locale))
		XCTAssertEqual(scan.title, "商户 0.3 \(expectedDate)", "the title belongs to the same durable confirmation transaction")
		try ScanReceipts(access: access).setReimbursed(false, for: scan, grant: grant)
		XCTAssertEqual(scan.reimbursementRaw, "pending")
		XCTAssertNil(ScanReceipts.decimal(from: "12.3garbage"))
		XCTAssertNil(ScanReceipts.decimal(from: "1e4"))
		XCTAssertNil(ScanReceipts.decimal(from: String(repeating: "9", count: 39)), "more than 38 significant digits must not be silently rounded")
		XCTAssertNil(ScanReceipts.decimal(from: String(repeating: "9", count: 300)))
		XCTAssertEqual(ScanReceipts.decimal(from: "000012.3400"), Decimal(string: "12.34"), "leading and trailing zeros are valid and exact")
		XCTAssertEqual(ScanReceipts.decimal(from: "1000000000000000000000000000000000000000"), Decimal(string: "1000000000000000000000000000000000000000"), "trailing integer zeros remain exactly representable")
		XCTAssertEqual(ScanReceipts.decimal(from: "0.10")! + ScanReceipts.decimal(from: "0.20")!, Decimal(string: "0.30"))
		access.invalidate()
		XCTAssertThrowsError(try ScanReceipts(access: access).confirm(ScanReceiptDraft(merchant: "另一个商户", date: nil, amount: nil, currency: "", reimbursed: false), for: scan, grant: grant))
	}

	func testReceiptConfirmationAndTitleRollBackTogetherWithoutSavingUnrelatedEdits() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 0)
		scan.scanCategory = .receipt
		scan.title = "原有标题"
		XCTAssertTrue(ScanSave.context(context))
		let unrelated = try ScanTestFixture(context: context).makeScan(pageCount: 0)
		unrelated.title = "仅在内存中的编辑"
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "receipt atomic save test")
		let service = ScanReceipts(access: access)
		let baseline = try service.confirmationBaseline(for: scan)
		defer { ScanPageTransaction.beforeSaveForTesting = nil }
		ScanPageTransaction.beforeSaveForTesting = { throw CocoaError(.fileWriteUnknown) }

		XCTAssertThrowsError(try service.confirm(ScanReceiptDraft(merchant: "新商户", date: nil, amount: Decimal(string: "12.30"), currency: "CNY", reimbursed: false), for: scan, baseline: baseline, grant: grant))
		XCTAssertTrue(context.hasChanges, "a failed private transaction must not consume unrelated view-context edits")
		XCTAssertEqual(scan.title, "原有标题")
		XCTAssertNil(scan.merchant)
		let verify = database.persistence.container.newBackgroundContext()
		let savedTitle = try verify.performAndWait {
			let local = try XCTUnwrap(verify.existingObject(with: scan.objectID) as? Scan)
			return local.title
		}
		XCTAssertEqual(savedTitle, "原有标题", "failed confirmation must not persist its derived title")
	}

	func testReceiptConfirmationRejectsDraftOpenedBeforeCompetingConfirmationOrReimbursementChange() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 0)
		scan.scanCategory = .receipt
		XCTAssertTrue(ScanSave.context(context))
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "receipt stale draft test")
		let service = ScanReceipts(access: access)
		let openBaseline = try service.confirmationBaseline(for: scan)
		try service.confirm(ScanReceiptDraft(merchant: "较新的商户", date: nil, amount: Decimal(string: "8.00"), currency: "CNY", reimbursed: false), for: scan, baseline: openBaseline, grant: grant)
		let oldDraft = ScanReceiptDraft(merchant: "旧草稿商户", date: nil, amount: Decimal(string: "3.00"), currency: "CNY", reimbursed: false)
		XCTAssertThrowsError(try service.confirm(oldDraft, for: scan, baseline: openBaseline, grant: grant), "a competing manual confirmation must make the opened draft stale")
		XCTAssertEqual(scan.merchant, "较新的商户")
		XCTAssertEqual(scan.amountText, "8")

		let confirmedBaseline = try service.confirmationBaseline(for: scan)
		try service.setReimbursed(true, for: scan, grant: grant)
		XCTAssertThrowsError(try service.confirm(oldDraft, for: scan, baseline: confirmedBaseline, grant: grant), "a reimbursement change must not be overwritten by an older editor draft")
		XCTAssertEqual(scan.reimbursementRaw, "reimbursed")
	}

	func testUnconfirmedReceiptAllowsManualConfirmationAfterOCRSuggestionsChange() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 0)
		scan.scanCategory = .receipt
		XCTAssertTrue(ScanSave.context(context))
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "receipt OCR suggestion test")
		let service = ScanReceipts(access: access)
		let openBaseline = try service.confirmationBaseline(for: scan)
		scan.merchant = "OCR 建议商户"
		scan.amountText = "99.99"
		scan.receiptDate = Date(timeIntervalSince1970: 1_700_000_000)
		XCTAssertTrue(ScanSave.context(context))

		XCTAssertNoThrow(try service.confirm(ScanReceiptDraft(merchant: "人工确认商户", date: nil, amount: Decimal(string: "12.30"), currency: "CNY", reimbursed: false), for: scan, baseline: openBaseline, grant: grant))
		XCTAssertEqual(scan.merchant, "人工确认商户")
		XCTAssertEqual(scan.amountText, "12.3")
		XCTAssertNotNil(scan.receiptConfirmedAt)
	}

	func testConfirmedRecoveryResumesInPlaceAndKeepsTheOriginalOnWriteFailure() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		let pageID = try XCTUnwrap(page.id)
		let scanID = try XCTUnwrap(scan.id)
		let store = ScanTaskStore(rootURL: database.directoryURL.appendingPathComponent("tasks", isDirectory: true))
		let queue = OcrQueue(container: database.persistence.container, taskStore: store)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true }, ocrQueue: queue)
		let grant = try await access.authorize(scans: [scan], reason: "test")
		var task = ScanTaskCheckpoint(kind: .ocr, destinationScanID: scanID)
		task.state = .paused
		task.requiresFreshOCRConfirmation = true
		task.orderedPageReferences = [ScanPageReference(scanID: scanID, pageID: pageID)]
		task.expectedContentRevisions = [pageID: page.contentRevision]
		task.expectedImageRevisions = [pageID: page.imageRevision]
		try store.save(task)
		let recovery = try XCTUnwrap(ScanOCRRecoveryIntent(scan: scan, checkpoint: task))
		func resume() -> Bool {
			queue.enqueueConfirmedReRecognition(capture: page, confirmedContentRevision: page.contentRevision, access: access, grant: grant, recovery: recovery)
		}
		store.beforeSaveForTesting = { throw CocoaError(.fileWriteOutOfSpace) }
		XCTAssertFalse(resume())
		XCTAssertEqual(try store.checkpoint(id: task.id), task)
		store.beforeSaveForTesting = nil
		queue.recognizeForTesting = { _ in [] }
		let finished = expectation(forNotification: .scanOcrDidFinish, object: scan.objectID)
		XCTAssertTrue(resume())
		await fulfillment(of: [finished], timeout: 8)
		XCTAssertTrue(try store.loadPending().isEmpty)
		XCTAssertEqual(page.ocrRevision, page.imageRevision)
	}

	func testOCRRecoveryIntentExcludesOrdinaryRoutesAndPreservesChangedCheckpoint() throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		let scanID = try XCTUnwrap(scan.id)
		let pageID = try XCTUnwrap(page.id)
		var checkpoint = ScanTaskCheckpoint(kind: .ocr, destinationScanID: scanID)
		checkpoint.orderedPageReferences = [ScanPageReference(scanID: scanID, pageID: pageID)]
		checkpoint.expectedContentRevisions = [pageID: page.contentRevision]
		checkpoint.expectedImageRevisions = [pageID: page.imageRevision]
		checkpoint.requiresFreshOCRConfirmation = true
		page.contentRevision += 1
		page.imageRevision += 1
		try context.save()
		let recovery = try XCTUnwrap(ScanOCRRecoveryIntent(scan: scan, checkpoint: checkpoint))
		XCTAssertTrue(recovery.matches(page, of: scan), "The same page may have newer content when opening a fresh confirmation.")
		let anotherScan = try fixture.makeScan(pageCount: 1)
		anotherScan.id = scanID
		XCTAssertFalse(recovery.matches(anotherScan), "Even a duplicated UUID must not receive the recovery route.")

		let state = AppState()
		state.openOCRRecovery(recovery, scan: scan)
		XCTAssertEqual(state.pendingOCRRecovery(for: scan)?.id, recovery.id)
		state.discardOCRRecovery(recovery)
		XCTAssertEqual(state.openScan?.objectID, scan.objectID)
		XCTAssertNil(state.pendingOCRRecovery(for: scan))
		let reopenedRecovery = try XCTUnwrap(ScanOCRRecoveryIntent(scan: scan, checkpoint: checkpoint))
		state.openOCRRecovery(reopenedRecovery, scan: scan)
		state.discardOCRRecovery(recovery)
		XCTAssertEqual(state.pendingOCRRecovery(for: scan)?.id, reopenedRecovery.id, "A late cancellation must not clear a newer opening of the same checkpoint.")
		state.openScan = nil
		state.openScan = scan
		XCTAssertNil(state.pendingOCRRecovery(for: scan), "Closing a recovery route and opening the same scan normally must not resume it.")

		let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		try store.save(checkpoint)
		try store.update(checkpoint.id) { $0.expectedContentRevisions[pageID] = page.contentRevision }
		XCTAssertThrowsError(try store.discardOCRRecovery(recovery))
		let updatedCheckpoint = try store.checkpoint(id: checkpoint.id)
		XCTAssertFalse(recovery.matches(updatedCheckpoint))
		XCTAssertEqual(updatedCheckpoint.expectedContentRevisions[pageID], page.contentRevision)
	}

	func testReceiptEditorBaselineRejectsConfirmationAfterOriginalPageChanges() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		scan.scanCategory = .receipt
		XCTAssertTrue(ScanSave.context(context))
		let page = try XCTUnwrap(scan.capturesArray.first)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "receipt editor original page test")
		let service = ScanReceipts(access: access)
		let openBaseline = try service.confirmationBaseline(for: scan, includeOriginalPages: true)

		page.imageRevision += 1
		page.contentRevision += 1
		XCTAssertTrue(ScanSave.context(context))
		let draft = ScanReceiptDraft(merchant: "Merchant", date: nil, amount: Decimal(12), currency: "USD", reimbursed: false)

		XCTAssertThrowsError(try service.confirm(draft, for: scan, baseline: openBaseline, grant: grant)) { error in
			guard case .stale? = error as? ScanExportError else { return XCTFail("Expected a stale receipt editor draft, got \(error)") }
		}
		XCTAssertNil(scan.receiptConfirmedAt)
		let newBaseline = try service.confirmationBaseline(for: scan, includeOriginalPages: true)
		try service.confirm(draft, for: scan, baseline: newBaseline, grant: grant)
		XCTAssertEqual(scan.merchant, "Merchant")
	}

	func testReceiptNoPageCSVStillRequiresLiveGrantAndMetadataSnapshot() async throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 0)
		scan.scanCategory = .receipt
		scan.merchant = "快照商户"
		scan.amountText = "0.30"
		scan.receiptCurrency = "CNY"
		scan.receiptConfirmedAt = Date()
		var calendar = Calendar(identifier: .gregorian)
		calendar.timeZone = TimeZone(secondsFromGMT: 0)!
		let month = calendar.date(from: DateComponents(year: 2025, month: 4, day: 1))!
		scan.receiptDate = month
		try context.save()
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "no page CSV test")
		let service = ScanExportService(access: access)
		let receipts = ScanReceipts(access: access)
		let snapshot = try receipts.businessSnapshot(scans: [scan], grant: grant)
		let validator = ScanReceipts.validator(for: snapshot, in: context)
		let data = try receipts.csv(scans: [scan], month: month, calendar: calendar, grant: grant)
		let artifact = try service.prepareCSV(data: data, displayName: "无页票据", scanIDs: [try XCTUnwrap(scan.id)], pages: [], grant: grant, context: context, validateMetadata: validator)
		defer { service.release(artifact) }
		try service.validate(artifact, grant: grant, context: context)
		scan.merchant = "编辑后的商户"
		XCTAssertThrowsError(try service.validate(artifact, grant: grant, context: context), "metadata values must be checked even when no page reference exists")
		try context.save()
		let replacement = try await access.authorize(scans: [scan], reason: "no page CSV revoke test")
		let secondSnapshot = try receipts.businessSnapshot(scans: [scan], grant: replacement)
		let second = try service.prepareCSV(data: data, displayName: "无页票据2", scanIDs: [try XCTUnwrap(scan.id)], pages: [], grant: replacement, context: context, validateMetadata: ScanReceipts.validator(for: secondSnapshot, in: context))
		access.invalidate()
		XCTAssertThrowsError(try service.validate(second, grant: replacement, context: context), "CSV rows without pages still require a live scan grant")
		service.release(second)
	}

	func testReceiptSnapshotValidationRejectsAnAmbiguousStoredScanUUID() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(pageCount: 1)
		scan.scanCategory = .receipt
		XCTAssertTrue(ScanSave.context(context))
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "duplicate receipt UUID test")
		let snapshot = try ScanReceipts(access: access).businessSnapshot(scans: [scan], grant: grant)

		let duplicate = try fixture.makeScan(pageCount: 1)
		duplicate.id = try XCTUnwrap(scan.id)
		duplicate.scanCategory = .receipt
		XCTAssertTrue(ScanSave.context(context))

		XCTAssertThrowsError(try ScanReceipts.validate(snapshot, in: context), "receipt metadata validation must reject an ambiguous stored Scan UUID")
	}

	func testExportSourceLookupRejectsAnAmbiguousStoredScanUUID() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(pageCount: 0)
		XCTAssertTrue(ScanSave.context(context))
		let scanID = try XCTUnwrap(scan.id)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "duplicate export UUID test")
		let service = ScanExportService(access: access)
		let duplicate = try fixture.makeScan(pageCount: 0)
		duplicate.id = scanID
		XCTAssertTrue(ScanSave.context(context))

		XCTAssertThrowsError(try service.prepareCSV(data: Data("标题\\n".utf8), displayName: "ambiguous", scanIDs: [scanID], pages: [], grant: grant, context: context, validateMetadata: {}), "CSV source lookup must reject an ambiguous stored Scan UUID")
	}

	func testReceiptExportsRejectActivePagesWithoutUniquePersistentIdentifiers() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 2)
		scan.scanCategory = .receipt
		scan.receiptConfirmedAt = Date()
		XCTAssertTrue(ScanSave.context(context))
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "receipt page identity validation")
		let receipts = ScanReceipts(access: access)
		let firstPage = scan.capturesArray[0]
		let firstID = try XCTUnwrap(firstPage.id)

		firstPage.id = nil
		XCTAssertThrowsError(try receipts.businessSnapshot(scans: [scan], grant: grant), "a live receipt page without UUID cannot silently vanish from export metadata")
		XCTAssertThrowsError(try receipts.csv(scans: [scan], month: Date(), calendar: .current, grant: grant))
		do {
			_ = try await receipts.prepareExport(scans: [scan], month: Date(), calendar: .current, grant: grant, context: context, service: ScanExportService(access: access))
			XCTFail("receipt batch preparation must reject invalid page identity before producing artifacts")
		} catch {}
		firstPage.id = firstID

		scan.capturesArray[1].id = firstID
		XCTAssertThrowsError(try receipts.businessSnapshot(scans: [scan], grant: grant), "duplicate active page UUIDs are ambiguous")
		XCTAssertThrowsError(try receipts.csv(scans: [scan], month: Date(), calendar: .current, grant: grant))
	}

	func testReceiptTotalsRejectAnUnapprovedLockedScan() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let persistence = database.persistence
		let context = persistence.container.viewContext
		let authorized = try ScanTestFixture(context: context).makeScan(pageCount: 0)
		let locked = try ScanTestFixture(context: context).makeScan(pageCount: 0)
		authorized.scanCategory = .receipt; authorized.merchant = "可见商户"; authorized.amountText = "1.00"; authorized.receiptCurrency = "CNY"; authorized.receiptConfirmedAt = Date()
		locked.scanCategory = .receipt; locked.locked = true; locked.merchant = "不应泄漏"; locked.amountText = "999.00"; locked.receiptCurrency = "CNY"; locked.receiptConfirmedAt = Date()
		XCTAssertTrue(ScanSave.context(context))
		let access = ScanAccessSession(authenticate: { _ in false }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [authorized], reason: "receipt privacy test")
		XCTAssertThrowsError(try ScanReceipts(access: access).totals(scans: [authorized, locked], month: Date(), calendar: .current, grant: grant))
	}

	func testRealSmartDocFramesOrderByVisibleSharpness() throws {
		let names = ["datasheet001_t0.000_xml-frame-0001", "datasheet001_t2.000_xml-frame-0045", "datasheet001_t4.000_xml-frame-0089"]
		let frames = try names.map { name -> UIImage in
			let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "png", subdirectory: "Fixtures"))
			return try XCTUnwrap(UIImage(contentsOfFile: url.path))
		}
		let recognized = try frames.map(qualityTextValues)
		for (index, rows) in recognized.enumerated() { print("SmartDoc frame \(index) OCR: \(rows.map { ($0.text, $0.box) })") }
		// Manually inspected text-block regions, measured per frame because the handheld camera moves; not XML annotations.
		let textROIs = [
			CGRect(x: 0.40, y: 0.49, width: 0.23, height: 0.30),
			CGRect(x: 0.43, y: 0.51, width: 0.22, height: 0.29),
			CGRect(x: 0.32, y: 0.54, width: 0.22, height: 0.29)
		]
		print("SmartDoc calibration sample: clear frame 0, manually measured datasheet text ROI")
		let clear = ScanQuality.assess(image: frames[0], textRects: [textROIs[0]])
		print("SmartDoc calibration sample: visibly softer frame 2, manually measured datasheet text ROI")
		let blurred = ScanQuality.assess(image: frames[2], textRects: [textROIs[2]])
		XCTAssertFalse(clear.contains(.possibleBlur), "the clearer inspected frame should not be called blurred")
		XCTAssertFalse(clear.contains(.possibleGlare), "the clear inspected frame should not be mistaken for glare")
		XCTAssertTrue(blurred.contains(.possibleBlur), "the visibly blurrier inspected frame should be flagged")
		print("SmartDoc calibration sample: clear frame 1, manually measured datasheet text ROI")
		let middle = ScanQuality.assess(image: frames[1], textRects: [textROIs[1]])
		XCTAssertFalse(middle.contains(.possibleBlur), "one clear real frame must remain a usable control")
	}

	func testQualityDistinguishesBlurGlareCropAndInsufficientEvidence() throws {
		let clear = makeQualityPage()
		let blurred = makeBlurred(clear, sigma: 5)
		let glare = makeWhitePatch(clear, rect: CGRect(x: 0.4, y: 0.35, width: 0.2, height: 0.18))
		let blank = UIGraphicsImageRenderer(size: clear.size).image { ctx in UIColor.white.setFill(); ctx.fill(CGRect(origin: .zero, size: clear.size)) }
		let textRects = try qualityTextValues(clear).map(\.box)
		XCTAssertFalse(ScanQuality.assess(image: clear, textRects: textRects).contains(.possibleBlur))
		XCTAssertFalse(ScanQuality.assess(image: clear, textRects: textRects).contains(.possibleGlare))
		XCTAssertTrue(ScanQuality.assess(image: blurred, textRects: textRects).contains(.possibleBlur))
		XCTAssertTrue(ScanQuality.assess(image: glare, textRects: textRects).contains(.possibleGlare))
		XCTAssertTrue(ScanQuality.assess(image: clear, textRects: [CGRect(x: 0.0, y: 0.4, width: 0.2, height: 0.2)]).contains(.possibleCrop))
		XCTAssertEqual(ScanQuality.assess(image: blank, textRects: []), [.insufficientEvidence])
		XCTAssertFalse(ScanQuality.assess(image: blank, textRects: [CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)]).contains(.possibleGlare))
		XCTAssertTrue(ScanQuality.assess(image: clear, textRects: [CGRect(x: 0.3, y: 0.3, width: 0.001, height: 0.001)]).contains(.insufficientEvidence))
		XCTAssertTrue(ScanQuality.assess(image: clear, textRects: [CGRect(x: .greatestFiniteMagnitude, y: 0.1, width: 0.8, height: 0.2)]).contains(.insufficientEvidence))
	}

	private func makeQualityPage() -> UIImage {
		UIGraphicsImageRenderer(size: CGSize(width: 360, height: 480)).image { renderer in
			UIColor.white.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 360, height: 480))
			let paragraph = NSMutableParagraphStyle(); paragraph.lineSpacing = 14
			let text = (0..<18).map { "Document text row \($0)  ABCDEFGH 0123456789" }.joined(separator: "\n")
			(text as NSString).draw(in: CGRect(x: 48, y: 48, width: 264, height: 384), withAttributes: [.font: UIFont.systemFont(ofSize: 13), .foregroundColor: UIColor.black, .paragraphStyle: paragraph])
		}
	}

	private func makeBlurred(_ image: UIImage, sigma: Double) -> UIImage {
		let input = CIImage(image: image)!
		let filter = CIFilter(name: "CIGaussianBlur")!
		filter.setValue(input, forKey: kCIInputImageKey)
		filter.setValue(sigma, forKey: kCIInputRadiusKey)
		let output = filter.outputImage!.cropped(to: input.extent)
		return UIImage(cgImage: CIContext().createCGImage(output, from: input.extent)!)
	}

	private func qualityTextValues(_ image: UIImage) throws -> [ScanOCRValue] {
		let data = try XCTUnwrap(image.jpegData(compressionQuality: 0.95))
		return try OcrQueue.recognize(imageData: data)
	}

	private func makeWhitePatch(_ image: UIImage, rect: CGRect) -> UIImage {
		UIGraphicsImageRenderer(size: image.size).image { _ in
			image.draw(in: CGRect(origin: .zero, size: image.size))
			let pixelRect = CGRect(x: rect.minX * image.size.width, y: (1 - rect.maxY) * image.size.height, width: rect.width * image.size.width, height: rect.height * image.size.height)
			UIColor.white.setFill(); UIRectFill(pixelRect)
		}
	}

	func testExportConsumerIsExclusiveAndRetainsArtifactUntilItsOwnCompletion() {
		let first = makeArtifact()
		let second = makeArtifact()
		var state = ScanExportWorkflowState()
		_ = state.publish(first)

		XCTAssertTrue(state.beginConsumer(first))
		XCTAssertFalse(state.beginConsumer(first), "one URL set cannot be consumed twice concurrently")
		XCTAssertNil(state.invalidateCurrent(), "the active consumer still owns its artifact")
		XCTAssertNil(state.currentArtifact)
		XCTAssertEqual(state.activeArtifact?.id, first.id)

		_ = state.publish(second)
		XCTAssertNil(state.finishConsumer(second.id), "a stale callback cannot finish another consumer")
		XCTAssertEqual(state.activeArtifact?.id, first.id)
		XCTAssertEqual(state.finishConsumer(first.id)?.id, first.id)
		XCTAssertEqual(state.currentArtifact?.id, second.id, "finishing the older consumer must preserve a newer preview")

		XCTAssertTrue(state.beginConsumer(second))
		XCTAssertNil(state.finishConsumer(first.id), "an old callback cannot clear the newer consumer's busy state")
		XCTAssertEqual(state.activeArtifact?.id, second.id)
	}

	func testExportBatchGenerationAndConsumerLifecycle() {
		var state = ScanExportBatchState()
		let old = makeExportBatch()
		let firstGeneration = state.beginGeneration()
		let oldToken = firstGeneration.token
		XCTAssertNil(firstGeneration.released)
		XCTAssertNil(state.publish(old, token: oldToken))
		XCTAssertTrue(state.beginConsumer(old.id))
		XCTAssertNil(state.invalidate(), "invalidating an active consumer hides its batch but keeps its files alive")

		let nextGeneration = state.beginGeneration()
		let newToken = nextGeneration.token
		let current = makeExportBatch()
		XCTAssertNil(state.publish(current, token: newToken))
		let late = makeExportBatch()
		XCTAssertEqual(state.publish(late, token: oldToken)?.id, late.id, "a cancelled generation returns stale output for release")
		XCTAssertEqual(state.currentBatch?.id, current.id)
		XCTAssertEqual(state.finishConsumer(old.id)?.id, old.id, "the old consumer releases only its own group")
		XCTAssertEqual(state.currentBatch?.id, current.id, "an old callback cannot clear a newer batch")

		XCTAssertTrue(state.beginConsumer(current.id))
		XCTAssertNil(state.dismiss(current.id), "swipe dismissal must defer an active group's cleanup")
		XCTAssertEqual(state.cancelConsumer(current.id)?.id, current.id, "the dismissed consumer releases when QuickLook stops using its files")
		XCTAssertNil(state.currentBatch)

		let swipe = makeExportBatch()
		let swipeToken = state.beginGeneration().token
		XCTAssertNil(state.publish(swipe, token: swipeToken))
		XCTAssertEqual(state.dismiss(swipe.id)?.id, swipe.id, "swipe dismissal releases an inactive batch")
	}

	func testCustomTargetUsesDecimalMegabytesAndRejectsInvalidEdits() throws {
		var state = ScanExportWorkflowState()
		state.editCustomTarget("1")
		XCTAssertFalse(state.hasAppliedCustomTarget(nil), "unapplied custom target cannot be used")
		XCTAssertEqual(try state.applyCustomTarget(), 1_000_000)
		XCTAssertTrue(state.hasAppliedCustomTarget(1_000_000), "1 MB is a valid applied custom target")
		state.editCustomTarget("2.5")
		XCTAssertEqual(try state.applyCustomTarget(), 2_500_000)
		state.editCustomTarget("10")
		XCTAssertEqual(try state.applyCustomTarget(), 10_000_000)
		XCTAssertThrowsError(try ScanExportRequest.byteTarget(megabytes: .nan))
		XCTAssertThrowsError(try ScanExportRequest.byteTarget(megabytes: 0))
		XCTAssertThrowsError(try ScanExportRequest.byteTarget(megabytes: -1))
		XCTAssertThrowsError(try ScanExportRequest.byteTarget(megabytes: .infinity))
	}

	func testIdentityCanvasUsesOrientedDimensionsForAsymmetricImage() throws {
		let format = UIGraphicsImageRendererFormat(); format.scale = 1
		let source = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 600), format: format).image { context in
			UIColor.white.setFill(); context.fill(CGRect(x: 0, y: 0, width: 1200, height: 600))
		}
		let data = try XCTUnwrap(source.pngData())
		let right = try XCTUnwrap(ScanIdentityMaskGeometry.orientedImage(data, quarterTurns: 1))
		let left = try XCTUnwrap(ScanIdentityMaskGeometry.orientedImage(data, quarterTurns: 3))
		XCTAssertEqual(right.size.width, 600, accuracy: 0.1)
		XCTAssertEqual(right.size.height, 1200, accuracy: 0.1)
		XCTAssertEqual(left.size.width, 600, accuracy: 0.1)
		XCTAssertEqual(left.size.height, 1200, accuracy: 0.1)
		XCTAssertEqual(ScanIdentityMaskGeometry.fittedSize(imageSize: right.size, in: CGSize(width: 300, height: 300)), CGSize(width: 150, height: 300))
	}

	func testInvalidCustomTargetEditInvalidatesPreviousArtifact() throws {
		var state = ScanExportWorkflowState()
		for input in ["", "NaN", "0", "-1", "inf"] {
			let artifact = makeArtifact()
			_ = state.publish(artifact)

			let toRelease = state.editCustomTarget(input)
			XCTAssertEqual(toRelease?.id, artifact.id, "editing \(input) must invalidate the current artifact")
			XCTAssertNil(state.currentArtifact)
			XCTAssertThrowsError(try state.applyCustomTarget(), "\(input) is not a valid MB target")
			XCTAssertNil(state.currentArtifact, "invalid draft text cannot make the previous artifact shareable again")
		}

		let replacement = makeArtifact()
		_ = state.publish(replacement)
		XCTAssertEqual(state.currentArtifact?.id, replacement.id)
	}

	func testIdentityMaskResizeUsesBottomRightOriginForEveryTurnAndDragDirection() {
		let source = CGRect(x: 0.2, y: 0.35, width: 0.4, height: 0.3)
		let displayed = [
			CGRect(x: 0.2, y: 0.35, width: 0.4, height: 0.3),
			CGRect(x: 0.35, y: 0.4, width: 0.3, height: 0.4),
			CGRect(x: 0.4, y: 0.35, width: 0.4, height: 0.3),
			CGRect(x: 0.35, y: 0.2, width: 0.3, height: 0.4)
		]
		let translations = [
			CGSize(width: 20, height: 10), CGSize(width: -20, height: -10),
			CGSize(width: 20, height: -10), CGSize(width: -20, height: 10)
		]
		for turns in Int16(0)...3 {
			for direction in translations.indices {
				let actualSource = ScanIdentityMaskGeometry.resizeBottomRight(sourceRect: source, translation: translations[direction], canvasSize: CGSize(width: 200, height: 100), quarterTurns: turns)
				let actual = ScanPageGeometry.rotated(actualSource, clockwiseQuarterTurns: turns)
				let originalDisplay = displayed[Int(turns)]
				let expectedWidth = originalDisplay.width + translations[direction].width / 200
				let expectedHeight = originalDisplay.height + translations[direction].height / 100
				let expected = CGRect(x: originalDisplay.minX, y: originalDisplay.maxY - expectedHeight, width: expectedWidth, height: expectedHeight)
				assertRect(actual, equals: expected, message: "resize direction \(direction), quarter-turns \(turns)")
			}
			let movedSource = ScanIdentityMaskGeometry.move(sourceRect: source, translation: CGSize(width: 20, height: 10), canvasSize: CGSize(width: 200, height: 100), quarterTurns: turns)
			let moved = ScanPageGeometry.rotated(movedSource, clockwiseQuarterTurns: turns)
			let expectedMove = displayed[Int(turns)].offsetBy(dx: 0.1, dy: -0.1)
			assertRect(moved, equals: expectedMove, message: "move quarter-turns \(turns)")
		}
	}

	func testExcludedAutomaticMasksAreHiddenFromBothPreviewConsumers() {
		let kept = UUID(), excluded = UUID()
		let first = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1)
		let second = CGRect(x: 0.6, y: 0.7, width: 0.2, height: 0.08)
		let visible = ScanIdentityMaskGeometry.visibleAutomaticBoxes([(kept, first), (excluded, second)], excluding: [excluded])
		XCTAssertEqual(visible, [first])
	}

	func testIdentityMaskCanvasUsesActualQuarterTurnImageSizeWhenFitting() throws {
		let format = UIGraphicsImageRendererFormat(); format.scale = 1
		let image = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 600), format: format).image { renderer in
			UIColor.white.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 1200, height: 600))
		}
		let data = try XCTUnwrap(image.jpegData(compressionQuality: 1))
		let expectedImageSizes = [CGSize(width: 1200, height: 600), CGSize(width: 600, height: 1200), CGSize(width: 1200, height: 600), CGSize(width: 600, height: 1200)]
		let expectedCanvasSizes = [CGSize(width: 300, height: 150), CGSize(width: 150, height: 300), CGSize(width: 300, height: 150), CGSize(width: 150, height: 300)]
		for turns in Int16(0)...3 {
			let oriented = try XCTUnwrap(ScanIdentityMaskGeometry.orientedImage(data, quarterTurns: turns))
			XCTAssertEqual(oriented.size, expectedImageSizes[Int(turns)], "UIImage orientation must expose its actual displayed aspect ratio")
			XCTAssertEqual(ScanIdentityMaskGeometry.fittedSize(imageSize: oriented.size, in: CGSize(width: 300, height: 300)), expectedCanvasSizes[Int(turns)])
		}
	}

	func testIdentityResultDismissalInvalidatesPurposeAndPageReviews() {
		let pageID = UUID()
		var state = ScanIdentityReviewState()
		state.confirmPurpose()
		state.recordReviewedPages([(pageID, 17)])
		XCTAssertTrue(state.watermarkConfirmed)
		XCTAssertEqual(state.manualReviewRevisions[pageID], 17)

		state.invalidate()

		XCTAssertFalse(state.watermarkConfirmed)
		XCTAssertTrue(state.manualReviewRevisions.isEmpty)
	}

	func testZoomSnapshotClearsWhenRealAccessGrantIsInvalidated() async throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let scan = try ScanTestFixture(context: persistence.container.viewContext).makeScan(pageCount: 1)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "zoom review test")
		try access.validate(grant, scans: [scan])
		let image = try XCTUnwrap(UIImage(data: try XCTUnwrap(scan.capturesArray.first?.imageData)))
		var snapshot = ScanIdentityZoomState(image: image, rotation: 1, masks: [CGRect(x: 0.2, y: 0.3, width: 0.1, height: 0.1)], automatic: [CGRect(x: 0.5, y: 0.5, width: 0.2, height: 0.1)])
		access.invalidate()
		XCTAssertThrowsError(try access.validate(grant, scans: [scan]), "the original immutable zoom image is no longer authorized")
		snapshot.clear()
		XCTAssertNil(snapshot.image)
		XCTAssertEqual(snapshot.rotation, 0)
		XCTAssertTrue(snapshot.masks.isEmpty)
		XCTAssertTrue(snapshot.automatic.isEmpty)
	}

	func testSystemPermissionPromptSuspendsSceneLockOnlyWhileItIsOpen() {
		ScanLockGate.resetForTests()
		defer { ScanLockGate.resetForTests() }
		XCTAssertFalse(ScanLockGate.shouldIgnoreSceneLock)
		ScanLockGate.beginPermissionPrompt()
		XCTAssertTrue(ScanAuth.shouldIgnoreSceneLock)
		XCTAssertFalse(ScanAccessSession.shouldRevokeAccess(phase: .inactive, ignoringSceneLock: ScanAuth.shouldIgnoreSceneLock))
		XCTAssertTrue(ScanAccessSession.shouldRevokeAccess(phase: .background, ignoringSceneLock: ScanAuth.shouldIgnoreSceneLock))
		ScanLockGate.endPermissionPrompt()
		XCTAssertFalse(ScanLockGate.shouldIgnoreSceneLock)
		XCTAssertTrue(ScanAccessSession.shouldRevokeAccess(phase: .inactive, ignoringSceneLock: ScanAuth.shouldIgnoreSceneLock))
		ScanLockGate.endPermissionPrompt()
		ScanLockGate.beginPermissionPrompt()
		XCTAssertTrue(ScanLockGate.shouldIgnoreSceneLock)
	}

	func testStaleCameraGrantRenewsSilentlyForOpenScansAndAuthenticatesForLockedOnes() async throws {
		ScanLockGate.resetForTests()
		defer { ScanLockGate.resetForTests() }
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let fixture = ScanTestFixture(context: persistence.container.viewContext)
		let open = try fixture.makeScan(pageCount: 1)
		let locked = try fixture.makeScan(pageCount: 1, locked: true)
		var prompts = 0
		var allow = true
		let access = ScanAccessSession(authenticate: { _ in
			prompts += 1
			return allow
		}, isLibraryUnlocked: { true })
		let openGrant = try await access.authorize(scans: [open], reason: "add page")
		let lockedGrant = try await access.authorize(scans: [locked], reason: "add page")
		XCTAssertEqual(prompts, 1)
		let unchanged = try await access.renew(lockedGrant, scans: [locked], reason: "save pages")
		XCTAssertNoThrow(try access.validate(unchanged, scans: [locked]))
		XCTAssertEqual(prompts, 1)

		access.sceneDidChange(.inactive)
		access.sceneDidChange(.active)
		XCTAssertThrowsError(try access.validate(openGrant, scans: [open]))
		let renewedOpen = try await access.renew(openGrant, scans: [open], reason: "save pages")
		XCTAssertNoThrow(try access.validate(renewedOpen, scans: [open]))
		XCTAssertEqual(prompts, 1)
		let renewedLocked = try await access.renew(lockedGrant, scans: [locked], reason: "save pages")
		XCTAssertNoThrow(try access.validate(renewedLocked, scans: [locked]))
		XCTAssertEqual(prompts, 2)

		access.sceneDidChange(.inactive)
		access.sceneDidChange(.active)
		allow = false
		do {
			_ = try await access.renew(renewedLocked, scans: [locked], reason: "save pages")
			XCTFail("A locked scan must not be written without authentication")
		} catch {}
		XCTAssertEqual(prompts, 3)
		withExtendedLifetime(persistence) {}
	}

	func testCameraClosesOnLeaveOnlyWhenTheAppOrTargetScanIsLocked() async throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let fixture = ScanTestFixture(context: persistence.container.viewContext)
		let open = try fixture.makeScan(pageCount: 1)
		let locked = try fixture.makeScan(pageCount: 1, locked: true)
		let lockedPage = try XCTUnwrap(locked.capturesArray.first)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [open, locked], reason: "camera")
		XCTAssertTrue(ScanCameraPresentation().closesOnLeave(appLock: false))
		let cases: [(ScanCameraIntent, Bool)] = [
			(.create(.office, packageOperation: nil, onSaved: nil, onCancelled: nil), false),
			(.append(open, grant), false),
			(.append(locked, grant), true),
			(.replace(lockedPage, grant), true),
			(.resumeImport(taskID: UUID(), selectionIndex: 0), true)
		]
		for (intent, closes) in cases {
			var presentation = ScanCameraPresentation()
			XCTAssertNotNil(presentation.begin(intent))
			XCTAssertEqual(presentation.closesOnLeave(appLock: false), closes)
			XCTAssertTrue(presentation.closesOnLeave(appLock: true))
		}
		withExtendedLifetime(persistence) {}
	}

	func testCameraSurvivesBackgroundWhenNothingIsLockedAndOpensAgainAfterCancel() throws {
		let firstCamera = NSObject()
		let secondCamera = NSObject()
		let newScan = ScanCameraIntent.create(.office, packageOperation: nil, onSaved: nil, onCancelled: nil)
		var presentation = ScanCameraPresentation()
		let firstToken = try XCTUnwrap(presentation.begin(newScan))
		XCTAssertTrue(presentation.makeReadyToPresent(firstToken))
		XCTAssertTrue(presentation.setDisplayed(ObjectIdentifier(firstCamera), token: firstToken))

		XCTAssertFalse(presentation.closesOnLeave(appLock: false), "With nothing locked, a background trip must leave the open camera alone.")
		XCTAssertEqual(presentation.current?.token, firstToken)
		XCTAssertNil(presentation.begin(newScan), "The camera that stayed open still owns the session after the app returns.")

		XCTAssertEqual(presentation.claimDelegate(ObjectIdentifier(firstCamera), acceptingScan: false)?.token, firstToken)
		XCTAssertEqual(presentation.cancelPending()?.token, firstToken)
		let secondToken = try XCTUnwrap(presentation.begin(newScan), "Cancel must free the session so the camera can open again.")
		XCTAssertTrue(presentation.makeReadyToPresent(secondToken))
		XCTAssertTrue(presentation.setDisplayed(ObjectIdentifier(secondCamera), token: secondToken))
		XCTAssertNil(presentation.claimDelegate(ObjectIdentifier(firstCamera), acceptingScan: false), "The first camera must not be able to end the second session.")
		XCTAssertEqual(presentation.claimDelegate(ObjectIdentifier(secondCamera), acceptingScan: false)?.token, secondToken)
		XCTAssertEqual(presentation.cancelPending()?.token, secondToken)
		XCTAssertNil(presentation.current)
	}

	func testNewScanRequestTakesOverCameraKeptOpenForAnotherDocument() async throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let scan = try ScanTestFixture(context: persistence.container.viewContext).makeScan(pageCount: 1)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "camera")
		let newScan = ScanCameraIntent.create(.office, packageOperation: nil, onSaved: nil, onCancelled: nil)
		let appendCamera = NSObject()
		let newCamera = NSObject()
		var presentation = ScanCameraPresentation()
		let appendToken = try XCTUnwrap(presentation.begin(.append(scan, grant)))
		XCTAssertFalse(presentation.canSupersede(with: newScan))
		XCTAssertNil(presentation.supersede(with: newScan), "A camera that is not on screen yet has nothing to take over.")
		XCTAssertTrue(presentation.makeReadyToPresent(appendToken))
		XCTAssertTrue(presentation.setDisplayed(ObjectIdentifier(appendCamera), token: appendToken))
		XCTAssertNil(presentation.supersede(with: .resumeImport(taskID: UUID(), selectionIndex: 0)), "Only a new-scan request may take over an open camera.")
		XCTAssertNil(presentation.begin(newScan))

		XCTAssertFalse(presentation.canSupersede(with: .resumeImport(taskID: UUID(), selectionIndex: 0)))
		XCTAssertTrue(presentation.canSupersede(with: newScan), "A scan link that arrives under an open camera must be able to take it over without waiting for the screen below.")
		XCTAssertEqual(presentation.current?.token, appendToken, "Asking must not end the open session.")
		XCTAssertEqual(presentation.supersede(with: newScan)?.token, appendToken)
		let newToken = try XCTUnwrap(presentation.begin(newScan))
		XCTAssertTrue(presentation.makeReadyToPresent(newToken))
		XCTAssertTrue(presentation.setDisplayed(ObjectIdentifier(newCamera), token: newToken))
		XCTAssertNil(presentation.claimDelegate(ObjectIdentifier(appendCamera), acceptingScan: true), "Pages for the new scan must never reach the document the old camera was opened for.")
		XCTAssertFalse(presentation.canSupersede(with: newScan))
		XCTAssertNil(presentation.supersede(with: newScan), "A new-scan camera keeps its session when another new-scan request arrives.")
		let accepted = try XCTUnwrap(presentation.claimDelegate(ObjectIdentifier(newCamera), acceptingScan: true))
		XCTAssertEqual(accepted.token, newToken)
		XCTAssertTrue(accepted.intent.startsNewScan)
		XCTAssertNotNil(presentation.finishAccepted(newToken))

		let savingCamera = NSObject()
		let savingToken = try XCTUnwrap(presentation.begin(.append(scan, grant)))
		XCTAssertTrue(presentation.makeReadyToPresent(savingToken))
		XCTAssertTrue(presentation.setDisplayed(ObjectIdentifier(savingCamera), token: savingToken))
		XCTAssertNotNil(presentation.claimDelegate(ObjectIdentifier(savingCamera), acceptingScan: true))
		XCTAssertFalse(presentation.canSupersede(with: newScan))
		XCTAssertNil(presentation.supersede(with: newScan), "Pages already handed over for saving must not be dropped by a new-scan request.")
		XCTAssertEqual(presentation.current?.token, savingToken)
		withExtendedLifetime(persistence) {}
	}

	func testScanCompletionRaisesOneAlertThatStatesTheRealCause() {
		XCTAssertNil(CameraScanViewModel.completionAlert(error: nil, missingPages: 0, savedPages: 0, keptForResume: false))
		guard case .partialImport(2)? = CameraScanViewModel.completionAlert(error: nil, missingPages: 2, savedPages: 0, keptForResume: false) else {
			return XCTFail("Missing pages after a successful import are reported as a partial import")
		}
		guard case .importPaused(3)? = CameraScanViewModel.completionAlert(error: CancellationError(), missingPages: 2, savedPages: 3, keptForResume: true) else {
			return XCTFail("A paused import must not be replaced by the partial import alert")
		}
		guard case .cameraFailed(let reason)? = CameraScanViewModel.completionAlert(error: ScanAccessError.denied, missingPages: 4, savedPages: 0, keptForResume: false) else {
			return XCTFail("A failed import must not claim that the rest was imported")
		}
		XCTAssertEqual(reason, ScanAccessError.denied.errorDescription)
		XCTAssertEqual(ScanUserError.cameraFailed(reason).message, reason)
		XCTAssertFalse(ScanUserError.cameraFailed("").message.isEmpty)
		let diskFull = ScanTaskError.insufficientDiskSpace.localizedDescription
		guard case .cameraFailed(let kept)? = CameraScanViewModel.completionAlert(error: ScanTaskError.insufficientDiskSpace, missingPages: 0, savedPages: 0, keptForResume: true) else {
			return XCTFail("A storage failure is reported with its own reason")
		}
		XCTAssertTrue(kept.hasPrefix(diskFull))
		XCTAssertGreaterThan(kept.count, diskFull.count)
		XCTAssertEqual(ScanPageEditError.lastPage.localizedDescription, ScanPageEditError.lastPage.errorDescription)
		XCTAssertNotNil(ScanPageEditError.stale.errorDescription)
	}

	private func assertRect(_ actual: CGRect, equals expected: CGRect, message: String, file: StaticString = #filePath, line: UInt = #line) {
		XCTAssertEqual(actual.minX, expected.minX, accuracy: 0.000_001, message, file: file, line: line)
		XCTAssertEqual(actual.minY, expected.minY, accuracy: 0.000_001, message, file: file, line: line)
		XCTAssertEqual(actual.width, expected.width, accuracy: 0.000_001, message, file: file, line: line)
		XCTAssertEqual(actual.height, expected.height, accuracy: 0.000_001, message, file: file, line: line)
	}

	private func makeArtifact() -> ScanExportArtifact {
		ScanExportArtifact(
			id: UUID(), kind: .jpeg, urls: [URL(fileURLWithPath: "/tmp/export.jpg")],
			pageCount: 1, byteCount: 100, targetMet: true, sourceRevisions: [:], sourcePages: []
		)
	}

	private func makeExportBatch() -> ScanExportBatch {
		ScanExportBatch(artifacts: [makeArtifact()], constituentPDFs: [], manifest: [], summary: "")
	}
}
extension ScanWorkflowTests {
	func testReceiptReplacementKeepsManualDraftOutOfExportsAfterOCR() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		scan.scanCategory = .receipt
		try context.save()
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "receipt replacement")
		let ledger = ScanReceipts(access: access)
		let ticket = Date()
		let draft = ScanReceiptDraft(merchant: "Merch1", date: ticket, amount: 12, currency: "CNY", reimbursed: true)
		try ledger.confirm(draft, for: scan, grant: grant)
		let baseline = try ledger.confirmationBaseline(for: scan, includeOriginalPages: true)
		let page = try XCTUnwrap(scan.capturesArray.first)
		let image = UIGraphicsImageRenderer(size: CGSize(width: 180, height: 80)).image { renderer in
			UIColor.white.setFill()
			renderer.fill(CGRect(x: 0, y: 0, width: 180, height: 80))
			("Merch2 total 49.99" as NSString).draw(at: CGPoint(x: 10, y: 12))
		}
		XCTAssertThrowsError(try ScanImport.replace(page, with: image, grant: grant, access: access, expectedContentRevision: page.contentRevision + 1))
		XCTAssertNotNil(scan.receiptConfirmedAt)
		try ScanImport.replace(page, with: image, grant: grant, access: access, expectedContentRevision: page.contentRevision)
		XCTAssertNil(scan.receiptConfirmedAt)
		XCTAssertThrowsError(try ledger.confirm(draft, for: scan, baseline: baseline, grant: grant))
		let box = CGRect(x: 0.1, y: 0.3, width: 0.5, height: 0.1)
		try OcrQueue.commit([
			ScanOCRValue(order: 0, text: "Total 49.99", box: box),
			ScanOCRValue(order: 1, text: "2020-02-29", box: box)
		], to: page.objectID, expectedImageRevision: page.imageRevision, expectedContentRevision: page.contentRevision,
			coordinator: try XCTUnwrap(context.persistentStoreCoordinator), mergingInto: [context],
			access: try access.ocrAccess(for: scan, grant: grant), save: { try $0.save() })
		XCTAssertEqual(ReceiptParser.suggestions(for: scan).amountText, "49.99")
		XCTAssertEqual(scan.merchant, "Merch1")
		XCTAssertEqual(scan.amountText, "12")
		XCTAssertEqual(scan.receiptDate, ticket)
		XCTAssertEqual(scan.receiptCurrency, "CNY")
		XCTAssertEqual(scan.reimbursementRaw, "pending")
		XCTAssertFalse(try XCTUnwrap(ScanReceiptEditorDraft(scan: scan)).reimbursed)
		XCTAssertNil(scan.receiptConfirmedAt)
		let csv = try ledger.csv(scans: [scan], month: ticket, calendar: .current, grant: grant)
		XCTAssertFalse(String(decoding: csv, as: UTF8.self).contains("Merch1"))
		XCTAssertTrue(try ledger.totals(scans: [scan], month: ticket, calendar: .current, grant: grant).isEmpty)
		try ledger.confirm(draft, for: scan, grant: grant)
		XCTAssertEqual(try ledger.totals(scans: [scan], month: ticket, calendar: .current, grant: grant)["CNY"], 12)
	}

	func testReceiptPageRemovalAndRestoreEachRequireConfirmation() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 2)
		scan.scanCategory = .receipt
		try context.save()
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "receipt pages")
		let edits = ScanPageEdits(access: access)
		let ledger = ScanReceipts(access: access)
		let page = try XCTUnwrap(scan.capturesArray.last)
		let draft = ScanReceiptDraft(merchant: "Market", date: Date(), amount: 12, currency: "CNY", reimbursed: true)
		try ledger.confirm(draft, for: scan, grant: grant)
		try edits.trash(page, grant: grant)
		XCTAssertNil(scan.receiptConfirmedAt)
		XCTAssertEqual(scan.reimbursementRaw, "pending")
		try ledger.confirm(draft, for: scan, grant: grant)
		try edits.restore(page, grant: grant)
		XCTAssertNil(scan.receiptConfirmedAt)
		XCTAssertEqual(scan.reimbursementRaw, "pending")
		XCTAssertEqual(scan.merchant, draft.merchant)
	}

	func testReceiptDaySurvivesTimeZoneChangesAndInvalidatesOldSnapshots() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		scan.scanCategory = .receipt
		var calendar = Calendar(identifier: .gregorian)
		calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
		let ticket = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 5, day: 1)))
		let may = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 5, day: 18)))
		let april = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 4, day: 18)))
		scan.receiptDate = ticket
		try context.save()
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "receipt date")
		let ledger = ScanReceipts(access: access)
		XCTAssertEqual(scan.receiptDisplayDate(calendar: calendar), ticket)
		XCTAssertNil(scan.receiptDay)
		let draft = ScanReceiptDraft(merchant: "Market", date: ticket, amount: 12, currency: "CNY", reimbursed: false, calendar: calendar)
		try ledger.confirm(draft, for: scan, grant: grant)
		context.refresh(scan, mergeChanges: false)
		XCTAssertEqual(scan.receiptDate, ticket)
		let savedDay = try XCTUnwrap(scan.receiptDay)
		XCTAssertEqual(ScanReceipts.matchedDay(savedDay, date: ticket), "2026-05-01")
		for hours in [8, 0, -12, 14] {
			calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: hours * 3600))
			XCTAssertEqual(try ledger.monthlyItems(scans: [scan], month: may, calendar: calendar, grant: grant).count, 1)
			XCTAssertTrue(try ledger.monthlyItems(scans: [scan], month: april, calendar: calendar, grant: grant).isEmpty)
			let csv = try ledger.csv(scans: [scan], month: may, calendar: calendar, grant: grant)
			XCTAssertTrue(String(decoding: csv, as: UTF8.self).contains("Market,2026-05-01,12,CNY"))
			let editor = try XCTUnwrap(ScanReceiptEditorDraft(scan: scan, calendar: calendar))
			XCTAssertEqual(ScanReceipts.dateString(editor.receiptDate, calendar: calendar), "2026-05-01")
		}
		let snapshot = try ledger.businessSnapshot(scans: [scan], grant: grant)
		let baseline = try ledger.confirmationBaseline(for: scan)
		scan.receiptDay = "2026-04-30"
		try context.save()
		XCTAssertThrowsError(try ScanReceipts.validate(snapshot, in: context))
		XCTAssertThrowsError(try ledger.confirm(draft, for: scan, baseline: baseline, grant: grant))
		calendar = draft.calendar
		XCTAssertEqual(scan.receiptDisplayDate(calendar: calendar), ticket)
		let previousDay = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 4, day: 30)))
		scan.setReceiptDate(previousDay, calendar: calendar)
		try context.save()
		let aprilDay = try XCTUnwrap(scan.receiptDay)
		XCTAssertEqual(ScanReceipts.matchedDay(aprilDay, date: previousDay), "2026-04-30")
		scan.receiptDate = ticket
		try context.save()
		context.refresh(scan, mergeChanges: false)
		XCTAssertEqual(scan.receiptDay, aprilDay)
		XCTAssertEqual(scan.receiptDisplayDate(calendar: calendar), ticket)
		XCTAssertTrue(try ledger.monthlyItems(scans: [scan], month: april, calendar: calendar, grant: grant).isEmpty)
		let updatedCSV = try ledger.csv(scans: [scan], month: may, calendar: calendar, grant: grant)
		XCTAssertTrue(String(decoding: updatedCSV, as: UTF8.self).contains("Market,2026-05-01,12,CNY"))
		let updatedEditor = try XCTUnwrap(ScanReceiptEditorDraft(scan: scan, calendar: calendar))
		XCTAssertEqual(updatedEditor.receiptDate, ticket)
		try ledger.confirm(draft, for: scan, baseline: updatedEditor.confirmationBaseline, grant: grant)
		XCTAssertEqual(scan.receiptDay, savedDay)
		calendar.timeZone = .gmt
		XCTAssertEqual(try ledger.monthlyItems(scans: [scan], month: may, calendar: calendar, grant: grant).count, 1)
		scan.setReceiptDate(ticket.addingTimeInterval(0.0008), calendar: draft.calendar)
		scan.receiptDate = ticket
		XCTAssertEqual(try ledger.monthlyItems(scans: [scan], month: may, calendar: calendar, grant: grant).count, 1)
		scan.receiptDate = april
		XCTAssertEqual(scan.receiptDisplayDate(calendar: calendar), april)
		scan.setReceiptDate(nil)
		XCTAssertNil(scan.receiptDay)
		XCTAssertNil(scan.receiptDisplayDate(calendar: calendar))
	}

	func testReceiptOCRStoresThePrintedDayAndAccessKeyTracksLockAndMembership() async throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let fixture = ScanTestFixture(context: persistence.container.viewContext)
		let first = try fixture.makeScan(pageCount: 1)
		first.scanCategory = .receipt
		try fixture.setLines([("2020-02-29", CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.1))], on: try XCTUnwrap(first.capturesArray.first))
		ReceiptParser.apply(to: first)
		XCTAssertEqual(ScanReceipts.matchedDay(first.receiptDay, date: first.receiptDate), "2020-02-29")
		var allowAuthentication = false
		let access = ScanAccessSession(authenticate: { _ in allowAuthentication }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [first], reason: "initial ledger")
		let oldKey = Set([ScanReceiptAccessKey(first)])
		let second = try fixture.makeScan(pageCount: 1)
		second.scanCategory = .receipt
		let scans = [first, second]
		let newKey = Set(scans.map(ScanReceiptAccessKey.init))
		XCTAssertNotEqual(oldKey, newKey)
		XCTAssertThrowsError(try access.validate(grant, scans: scans))
		let expanded = try await access.renew(grant, scans: scans, reason: "new receipt")
		first.locked = true
		XCTAssertNotEqual(newKey, Set(scans.map(ScanReceiptAccessKey.init)))
		XCTAssertThrowsError(try access.validate(expanded, scans: scans))
		do {
			_ = try await access.renew(expanded, scans: scans, reason: "locked receipt")
			XCTFail("A rejected authentication must not grant ledger access.")
		} catch ScanAccessError.denied {}
		allowAuthentication = true
		let renewed = try await access.renew(expanded, scans: scans, reason: "retry ledger")
		XCTAssertNoThrow(try access.validate(renewed, scans: scans))
	}
}


extension ScanWorkflowTests {
	func testImportRejectsDuplicateDestinationAndPageIdentifiers() async throws {
		for duplicateScan in [true, false] {
			let database = try ScanTestDatabase.makeTemporarySQLite()
			defer { database.close() }
			let context = database.persistence.container.viewContext
			let fixture = ScanTestFixture(context: context)
			let target = try fixture.makeScan(pageCount: 2)
			let store = ScanTaskStore(rootURL: database.directoryURL.appendingPathComponent("tasks", isDirectory: true))
			let task = try store.createImport(existingDestinationID: XCTUnwrap(target.id), requestedSourceCount: 1)
			try store.stageData(XCTUnwrap(target.capturesArray[0].imageData), for: task.id, selectionIndex: 0)
			if duplicateScan {
				let other = try fixture.makeScan(pageCount: 0)
				other.id = target.id
			} else {
				target.capturesArray[1].id = target.capturesArray[0].id
			}
			try context.save()
			let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
			do {
				_ = try await ScanImport.runTask(id: task.id, store: store, context: context, access: access) { _, _, _ in }
				XCTFail("Ambiguous identifiers must stop the append")
			} catch ScanTaskError.duplicatePage {}
			XCTAssertEqual(try context.count(for: ScanCapture.fetchRequest()), 2)
			XCTAssertEqual(try store.checkpoint(id: task.id).sources.first?.nextPage, 0)
		}
	}

	func testImportAfterFirstSaveGapKeepsRecognizedPageWithoutItsStagedSource() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let original = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let data = try XCTUnwrap(original.capturesArray.first?.imageData)
		let store = ScanTaskStore(rootURL: database.directoryURL.appendingPathComponent("tasks", isDirectory: true))
		let task = try store.createImport(requestedSourceCount: 2)
		let first = try store.stageData(data, for: task.id, selectionIndex: 0)
		try store.stageData(data, for: task.id, selectionIndex: 1)
		let request = NSFetchRequest<ScanCapture>(entityName: "ScanCapture")
		request.predicate = NSPredicate(format: "importTaskID == %@", task.id as NSUUID)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		store.beforeSaveForTesting = {
			if try context.count(for: request) == 1 { throw CocoaError(.fileWriteUnknown) }
		}
		defer { store.beforeSaveForTesting = nil }
		do {
			_ = try await ScanImport.runTask(id: task.id, store: store, context: context, access: access) { _, _, _ in }
			XCTFail("Expected the post-save checkpoint write to fail")
		} catch let error as CocoaError { XCTAssertEqual(error.code, .fileWriteUnknown) }
		store.beforeSaveForTesting = nil
		XCTAssertTrue(try store.checkpoint(id: task.id).firstPageCommitInFlight)
		let page = try XCTUnwrap(context.fetch(request).first)
		let scan = try XCTUnwrap(page.parent)
		let text = ScanOCRValue(order: 0, text: "Recognition", box: .zero)
		try OcrQueue.commit([text], to: page.objectID, expectedImageRevision: 0, expectedContentRevision: 0,
			coordinator: database.persistence.container.persistentStoreCoordinator, mergingInto: [context],
			access: access.ocrAccess(for: scan, grant: nil), save: { try $0.save() })
		try FileManager.default.removeItem(at: store.sourceURL(for: first, taskID: task.id))
		let result = try await ScanImport.runTask(id: task.id, store: store, context: context, access: access) { _, _, _ in }
		XCTAssertEqual(result.importedPages, 2)
		XCTAssertEqual(try context.count(for: request), 2)
		XCTAssertEqual(scan.capturesArray.first?.objectID, page.objectID)
		XCTAssertEqual(page.recognizedItemsArray.first?.transcript, "Recognition")
	}

	func testRetryAfterPackageFailureRejectsLaterUserEdits() async throws {
		for edit in ["reorder", "replace", "correct"] {
			let database = try ScanTestDatabase.makeTemporarySQLite()
			defer { database.close() }
			let context = database.persistence.container.viewContext
			let target = try ScanTestFixture(context: context).makeScan(pageCount: 1)
			let data = try XCTUnwrap(target.capturesArray.first?.imageData)
			let store = ScanTaskStore(rootURL: database.directoryURL.appendingPathComponent("tasks", isDirectory: true))
			let task = try store.createImport(packageItemID: UUID(), existingDestinationID: XCTUnwrap(target.id), requestedSourceCount: 1)
			try store.stageData(data, for: task.id, selectionIndex: 0)
			let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
			let result = try await ScanImport.runTask(id: task.id, store: store, context: context, access: access) { _, _, _ in }
			XCTAssertEqual(result.packageAssociationSucceeded, false)
			let grant = try XCTUnwrap(result.grant)
			let page = try XCTUnwrap(target.capturesArray.last)
			let edits = ScanPageEdits(access: access)
			switch edit {
			case "reorder":
				try edits.reorder(Array(target.capturesArray.reversed()), in: target, grant: grant)
			case "replace":
				try ScanImport.replace(page, with: XCTUnwrap(UIImage(data: data)), grant: grant, access: access)
			default:
				let text = ScanOCRValue(order: 0, text: "Original", box: .zero)
				try OcrQueue.commit([text], to: page.objectID, expectedImageRevision: 0, expectedContentRevision: 0,
					coordinator: database.persistence.container.persistentStoreCoordinator, mergingInto: [context],
					access: access.ocrAccess(for: target, grant: grant), save: { try $0.save() })
				try store.recordImportOCR(for: page, previousContentRevision: 0)
				try edits.correct(XCTUnwrap(page.recognizedItemsArray.first), text: "Corrected", suppressed: false, grant: grant)
			}
			let checkpoint = try store.checkpoint(id: task.id)
			do {
				_ = try await ScanImport.runTask(id: task.id, store: store, context: context, access: access) { _, _, _ in }
				XCTFail("An edit must not count as an OCR commit")
			} catch ScanTaskError.editedPage {}
			XCTAssertEqual(try store.checkpoint(id: task.id), checkpoint)
			XCTAssertEqual(target.capturesArray.count, 2)
		}
	}

	func testPendingOCRDiscardProtectsChangedLiveAndReusedTasks() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		var expected = ScanTaskCheckpoint(kind: .ocr, destinationScanID: UUID())
		expected.state = .paused
		try store.save(expected)
		ScanTaskStore.setLive([expected.id], true)
		XCTAssertThrowsError(try store.discardPendingOCR(expected))
		ScanTaskStore.setLive([expected.id], false)
		try store.update(expected.id) { $0.retryEmptyOCRResults = true }
		XCTAssertThrowsError(try store.discardPendingOCR(expected))
		let changed = try store.checkpoint(id: expected.id)
		try store.discardPendingOCR(changed)
		let replacement = try store.createImport(requestedSourceCount: 1, id: expected.id)
		XCTAssertThrowsError(try store.discardPendingOCR(changed))
		XCTAssertEqual(try store.checkpoint(id: replacement.id), replacement)
	}
}

extension ScanWorkflowTests {
	func testPendingEmptyOCRRetryCannotExplainAnUncommittedReorder() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let target = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let scanID = try XCTUnwrap(target.id)
		let store = ScanTaskStore(rootURL: database.directoryURL.appendingPathComponent("tasks", isDirectory: true))
		let task = try store.createImport(packageItemID: UUID(), existingDestinationID: scanID, requestedSourceCount: 1)
		try store.stageData(XCTUnwrap(target.capturesArray.first?.imageData), for: task.id, selectionIndex: 0)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let result = try await ScanImport.runTask(id: task.id, store: store, context: context, access: access) { _, _, _ in }
		XCTAssertEqual(result.packageAssociationSucceeded, false)
		let page = try XCTUnwrap(target.capturesArray.last)
		let pageID = try XCTUnwrap(page.id)
		let grant = try XCTUnwrap(result.grant)
		let firstCommit = UUID()
		try OcrQueue.commit([], to: page.objectID, expectedImageRevision: 0, expectedContentRevision: 0,
			coordinator: database.persistence.container.persistentStoreCoordinator, mergingInto: [context],
			access: access.ocrAccess(for: target, grant: grant), commitID: firstCommit, save: { try $0.save() })
		try store.reconcileImportBeforeOCR(for: page)
		XCTAssertEqual(try store.checkpoint(id: task.id).expectedContentRevisions[pageID], 1)
		var retry = ScanTaskCheckpoint(kind: .ocr, destinationScanID: scanID)
		retry.orderedPageReferences = [ScanPageReference(scanID: scanID, pageID: pageID)]
		retry.expectedContentRevisions[pageID] = 1
		retry.expectedImageRevisions?[pageID] = 0
		retry.retryEmptyOCRResults = true
		retry.pendingOCRCommit = ScanOCRCommitIntent(pageID: pageID, expectedContentRevision: 1, expectedImageRevision: 0,
			resultDigest: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", commitID: UUID())
		try store.save(retry)
		XCTAssertThrowsError(try store.discardPendingOCR(retry)) { error in
			XCTAssertEqual(error as? ScanTaskError, .pendingImportOCR)
		}
		try ScanPageEdits(access: access).reorder(Array(target.capturesArray.reversed()), in: target, grant: grant)
		XCTAssertEqual(page.contentRevision, 2)
		XCTAssertEqual(page.ocrStateRaw, firstCommit.uuidString)
		try store.reconcileImportBeforeOCR(for: page)
		do {
			_ = try await ScanImport.runTask(id: task.id, store: store, context: context, access: access) { _, _, _ in }
			XCTFail("The empty result belongs to the previous commit")
		} catch ScanTaskError.editedPage {}
		XCTAssertEqual(try store.checkpoint(id: task.id).expectedContentRevisions[pageID], 1)
		try store.remove(id: task.id)
		try store.discardPendingOCR(retry)
		XCTAssertTrue(try store.loadPending().isEmpty)
	}

	func testPendingOCRDoesNotDiscardUnrelatedStagedFilesOnReload() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let store = ScanTaskStore(rootURL: root)
		let task = ScanTaskCheckpoint(kind: .ocr, destinationScanID: UUID())
		try store.save(task)
		let source = root.appendingPathComponent(task.id.uuidString).appendingPathComponent("\(UUID().uuidString).bin")
		let bytes = Data("retained".utf8)
		try bytes.write(to: source)
		XCTAssertEqual(try store.loadPending(), [task])
		XCTAssertThrowsError(try store.discardPendingOCR(task))
		XCTAssertEqual(try Data(contentsOf: source), bytes)
	}
}

extension ScanWorkflowTests {
	func testPendingImportRechecksPersistedEditsAndLocksBeforeRetry() async throws {
		for locked in [true, false] {
			let database = try ScanTestDatabase.makeTemporarySQLite()
			defer { database.close() }
			let context = database.persistence.container.viewContext
			context.automaticallyMergesChangesFromParent = false
			let target = try ScanTestFixture(context: context).makeScan(pageCount: 1)
			let store = ScanTaskStore(rootURL: database.directoryURL.appendingPathComponent("tasks", isDirectory: true))
			let task = try store.createImport(packageItemID: UUID(), existingDestinationID: XCTUnwrap(target.id), requestedSourceCount: 1)
			try store.stageData(XCTUnwrap(target.capturesArray.first?.imageData), for: task.id, selectionIndex: 0)
			let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
			let result = try await ScanImport.runTask(id: task.id, store: store, context: context, access: access) { _, _, _ in }
			XCTAssertEqual(result.packageAssociationSucceeded, false)
			let checkpoint = try store.checkpoint(id: task.id)
			let page = try XCTUnwrap(target.capturesArray.last)
			let pageObjectID = page.objectID
			let writer = database.persistence.container.newBackgroundContext()
			try writer.performAndWait {
				let saved = try XCTUnwrap(try writer.existingObject(with: pageObjectID) as? ScanCapture)
				if locked {
					saved.parent?.locked = true
				} else {
					saved.rotationQuarterTurns = 1
					saved.contentRevision += 1
				}
				try writer.save()
			}
			XCTAssertFalse(target.locked)
			XCTAssertEqual(page.contentRevision, 0)
			do {
				_ = try await ScanImport.runTask(id: task.id, store: store, context: context, access: access) { _, _, _ in }
				XCTFail("A stale library view must not complete a changed import")
			} catch ScanAccessError.denied { XCTAssertTrue(locked) }
			catch ScanTaskError.editedPage { XCTAssertFalse(locked) }
			XCTAssertEqual(try store.checkpoint(id: task.id), checkpoint)
		}
	}
}

extension ScanWorkflowTests {
	func testReceiptHandoffRejectsSavedAmountBeforeViewContextMerges() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		context.automaticallyMergesChangesFromParent = false
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let ledger = ScanReceipts(access: access)
		let service = ScanExportService(access: access)
		let ticket = Date()
		for pageCount in [0, 1] {
			let scan = try ScanTestFixture(context: context).makeScan(pageCount: pageCount)
			scan.scanCategory = .receipt
			try context.save()
			let grant = try await access.authorize(scans: [scan], reason: "receipt handoff")
			try ledger.confirm(.init(merchant: "Market", date: ticket, amount: 12, currency: "CNY", reimbursed: false), for: scan, grant: grant)
			let batch = try await ledger.prepareExport(scans: [scan], month: ticket, calendar: .current, grant: grant, context: context, service: service)
			defer { service.releaseGroup(batch.artifacts) }
			let artifacts = batch.artifacts + batch.constituentPDFs
			XCTAssertEqual(artifacts.map(\.kind), pageCount == 0 ? [.csv] : [.csv, .zip, .pdf])
			for artifact in artifacts { try service.validate(artifact, grant: grant, context: context) }

			let writer = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
			writer.persistentStoreCoordinator = context.persistentStoreCoordinator
			let stored = try XCTUnwrap(writer.existingObject(with: scan.objectID) as? Scan)
			stored.amountText = "53"
			try writer.save()
			XCTAssertEqual(scan.amountText, "12")
			for artifact in artifacts {
				XCTAssertThrowsError(try service.validate(artifact, grant: grant, context: context)) { error in
					guard case .stale? = error as? ScanExportError else { return XCTFail("Expected stale receipt metadata, got \(error)") }
				}
			}
		}
	}
}

extension ScanWorkflowTests {
	func testSuccessfulAndCompletedOCRQuarantineUnexpectedFiles() async throws {
		for resume in [true, false] {
			let database = try ScanTestDatabase.makeTemporarySQLite()
			defer { database.close() }
			let context = database.persistence.container.viewContext
			let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
			let scanID = try XCTUnwrap(scan.id)
			let page = try XCTUnwrap(scan.capturesArray.first)
			let pageID = try XCTUnwrap(page.id)
			let root = database.directoryURL.appendingPathComponent("tasks", isDirectory: true)
			let store = ScanTaskStore(rootURL: root)
			var task = ScanTaskCheckpoint(kind: .ocr, destinationScanID: scanID)
			task.orderedPageReferences = [ScanPageReference(scanID: scanID, pageID: pageID)]
			task.expectedContentRevisions[pageID] = page.contentRevision
			task.expectedImageRevisions?[pageID] = page.imageRevision
			task.state = resume ? .paused : .completed
			try store.save(task)
			let filename = "\(UUID().uuidString).bin"
			let bytes = Data("retained".utf8)
			let directory = root.appendingPathComponent(task.id.uuidString, isDirectory: true)
			try bytes.write(to: directory.appendingPathComponent(filename))
			if resume {
				let queue = OcrQueue(container: database.persistence.container, taskStore: store)
				let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true }, ocrQueue: queue)
				queue.recognizeForTesting = { _ in [] }
				let finished = expectation(forNotification: .scanOcrDidFinish, object: scan.objectID)
				XCTAssertTrue(queue.resume(task, for: scan, access: access, grant: nil))
				await fulfillment(of: [finished], timeout: 8)
				XCTAssertEqual(page.ocrRevision, page.imageRevision)
			}
			XCTAssertTrue(try store.loadPending().isEmpty)
			XCTAssertEqual(try store.quarantinedTaskIDs(), [task.id])
			let saved = root.appendingPathComponent(".corrupt-\(task.id.uuidString)", isDirectory: true)
			XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: saved.path), [filename])
			XCTAssertEqual(try Data(contentsOf: saved.appendingPathComponent(filename)), bytes)
		}
	}
}
