//
//  scannerTests.swift
//  scannerTests
//

import CoreData
import PDFKit
import SwiftUI
import XCTest
@testable import scanner

private final class AssociationFailingContext: NSManagedObjectContext {
	var failAssociationSave = false
	override func save() throws {
		if failAssociationSave && insertedObjects.contains(where: { $0.entity.name == "ScanPackageSource" }) {
			throw CocoaError(.fileWriteUnknown)
		}
		try super.save()
	}
}

private final class NonFiniteOriginPDFPage: PDFPage {
	override func bounds(for box: PDFDisplayBox) -> CGRect {
		CGRect(x: CGFloat.infinity, y: 0, width: 612, height: 792)
	}
}

@MainActor
final class ScanTaskStorageRecoveryTests: XCTestCase {
	private func temporaryRoot() throws -> URL {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("task-storage-recovery-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		addTeardownBlock { try FileManager.default.removeItem(at: root) }
		return root
	}

	func testReopenRemovesCompletedTaskButPreservesPendingSource() throws {
		let root = try temporaryRoot()
		let store = ScanTaskStore(rootURL: root)
		let done = try store.createImport(requestedSourceCount: 1)
		try store.stageData(Data("finished source".utf8), for: done.id, selectionIndex: 0)
		try store.update(done.id) { $0.state = .completed }
		let pending = try store.createImport(requestedSourceCount: 1)
		let source = try store.stageData(Data("recoverable source".utf8), for: pending.id, selectionIndex: 0)
		let reopened = ScanTaskStore(rootURL: root)
		XCTAssertEqual(try reopened.loadPending().map(\.id), [pending.id])
		XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(done.id.uuidString).path))
		XCTAssertEqual(try Data(contentsOf: reopened.sourceURL(for: source, taskID: pending.id)), Data("recoverable source".utf8))
	}

	func testLegacyCompletedPackageTaskRemainsRecoverableUntilAssociation() throws {
		let root = try temporaryRoot()
		let store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(packageItemID: UUID(), requestedSourceCount: 1)
		let source = try store.stageData(Data("package source".utf8), for: task.id, selectionIndex: 0)
		try store.update(task.id) { $0.state = .completed }
		let reopened = ScanTaskStore(rootURL: root)
		let recovered = try XCTUnwrap(reopened.loadPending().first)
		XCTAssertEqual(recovered.id, task.id)
		XCTAssertEqual(recovered.state, .paused)
		XCTAssertNoThrow(try reopened.sourceURL(for: source, taskID: task.id))
	}

	func testFailedPackageAssociationPreservesSourceAndRetriesWithoutDuplicatePages() async throws {
		for missingTarget in [false, true] {
			let database = try ScanTestDatabase.makeTemporarySQLite()
			defer { database.close() }
			let context = AssociationFailingContext(concurrencyType: .mainQueueConcurrencyType)
			context.persistentStoreCoordinator = database.persistence.container.persistentStoreCoordinator
			let package = try ScanPackages.create(name: "retry fixture", template: nil, in: context)
			let item = try ScanPackages.addItem(title: "proof", to: package, in: context)
			let targetID = missingTarget ? UUID() : try XCTUnwrap(item.id)
			let root = try temporaryRoot()
			let store = ScanTaskStore(rootURL: root)
			let task = try store.createImport(packageItemID: targetID, requestedSourceCount: 1)
			let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 30)).image { ctx in UIColor.white.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 30)) }
			let source = try store.stageImage(image, for: task.id, selectionIndex: 0)
			context.failAssociationSave = !missingTarget
			let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
			let failed = try await ScanImport.runTask(id: task.id, store: store, context: context, access: access) { _, _, _ in }
			XCTAssertEqual(failed.packageAssociationSucceeded, false)
			let queue = OcrQueue(container: database.persistence.container, taskStore: store)
			XCTAssertNil(try CameraScanViewModel.recognizeImport(failed, in: context, access: access, queue: queue))
			XCTAssertEqual(try store.loadPending().map(\.id), [task.id])
			let reopened = ScanTaskStore(rootURL: root)
			let pending = try XCTUnwrap(reopened.loadPending().first)
			XCTAssertEqual(pending.packageItemID, targetID)
			XCTAssertEqual(pending.state, .paused)
			XCTAssertEqual(pending.completedPageIDs.count, 1)
			XCTAssertNoThrow(try reopened.sourceURL(for: source, taskID: task.id))
			context.failAssociationSave = false
			if missingTarget { item.id = targetID; try context.save() }
			let retried = try await ScanImport.runTask(id: task.id, store: reopened, context: context, access: access) { _, _, _ in }
			XCTAssertEqual(retried.packageAssociationSucceeded, true)
			XCTAssertEqual(retried.importedPages, 1)
			XCTAssertEqual(item.sourcesArray.count, 1)
			XCTAssertEqual(item.sourcesArray.first?.scan?.capturesArray.count, 1)
			XCTAssertTrue(try reopened.loadPending().isEmpty)
		}
	}

	func testCommittedPackageAssociationIsNotDuplicatedAfterCheckpointWriteFailure() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let package = try ScanPackages.create(name: "crash fixture", template: nil, in: context)
		let item = try ScanPackages.addItem(title: "proof", to: package, in: context)
		let root = try temporaryRoot()
		let store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(packageItemID: XCTUnwrap(item.id), requestedSourceCount: 1)
		let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 30)).image { ctx in UIColor.white.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 30)) }
		let source = try store.stageImage(image, for: task.id, selectionIndex: 0)
		store.beforeSaveForTesting = { if !item.sourcesArray.isEmpty { throw CocoaError(.fileWriteUnknown) } }
		defer { store.beforeSaveForTesting = nil }
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		do {
			_ = try await ScanImport.runTask(id: task.id, store: store, context: context, access: access) { _, _, _ in }
			XCTFail("The post-association checkpoint write must fail.")
		} catch { XCTAssertEqual((error as NSError).code, CocoaError.fileWriteUnknown.rawValue) }
		XCTAssertEqual(item.sourcesArray.count, 1)
		store.beforeSaveForTesting = nil
		let reopened = ScanTaskStore(rootURL: root)
		XCTAssertNoThrow(try reopened.sourceURL(for: source, taskID: task.id))
		let result = try await ScanImport.runTask(id: task.id, store: reopened, context: context, access: access) { _, _, _ in }
		XCTAssertEqual(result.packageAssociationSucceeded, true)
		XCTAssertEqual(item.sourcesArray.count, 1)
		XCTAssertEqual(item.sourcesArray.first?.scan?.capturesArray.count, 1)
		XCTAssertTrue(try reopened.loadPending().isEmpty)
	}

	func testReopenCleansOnlyUnreferencedStagingFiles() throws {
		let root = try temporaryRoot()
		let store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(requestedSourceCount: 1)
		let source = try store.stageData(Data("keep".utf8), for: task.id, selectionIndex: 0)
		let directory = root.appendingPathComponent(task.id.uuidString)
		let orphan = directory.appendingPathComponent("\(UUID().uuidString).bin")
		let partial = directory.appendingPathComponent(".\(UUID().uuidString).partial")
		let unrelated = directory.appendingPathComponent("notes.txt")
		for url in [orphan, partial, unrelated] { try Data("fixture".utf8).write(to: url) }
		let reopened = ScanTaskStore(rootURL: root)
		XCTAssertEqual(try reopened.loadPending().count, 1)
		XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
		XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
		XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
		XCTAssertNoThrow(try reopened.sourceURL(for: source, taskID: task.id))
	}

	func testSecondStoreUpdateCannotDiscardFreshlyStagedSource() throws {
		let root = try temporaryRoot()
		let first = ScanTaskStore(rootURL: root)
		let task = try first.createImport(requestedSourceCount: 1)
		let second = ScanTaskStore(rootURL: root)
		let source = try second.stageData(Data("fresh".utf8), for: task.id, selectionIndex: 0)
		try first.update(task.id) { $0.state = .paused }
		let reopened = ScanTaskStore(rootURL: root)
		XCTAssertEqual(try reopened.checkpoint(id: task.id).sources.map(\.id), [source.id])
	}

	func testDamagedSourceCanBeListedAndPausedButCannotBeConsumed() throws {
		let root = try temporaryRoot()
		let store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(requestedSourceCount: 1)
		let source = try store.stageData(Data("original".utf8), for: task.id, selectionIndex: 0)
		let url = try store.sourceURL(for: source, taskID: task.id)
		try Data("damaged bytes".utf8).write(to: url)
		let reopened = ScanTaskStore(rootURL: root)
		XCTAssertNoThrow(try reopened.update(task.id) { $0.state = .paused })
		let recovered = try XCTUnwrap(reopened.loadPending().first)
		XCTAssertEqual(recovered.id, task.id)
		XCTAssertEqual(reopened.missingSources(in: recovered).map(\.id), [source.id])
		XCTAssertThrowsError(try reopened.sourceURL(for: source, taskID: task.id)) { error in
			guard case ScanTaskError.changedSource = error else { return XCTFail("Expected changedSource, got \(error)") }
		}
	}

	func testOversizedFileIsRejectedWithoutStagingOrChangingCheckpoint() throws {
		let root = try temporaryRoot()
		let source = root.appendingPathComponent("large.pdf")
		FileManager.default.createFile(atPath: source.path, contents: nil)
		let handle = try FileHandle(forWritingTo: source)
		try handle.truncate(atOffset: 128 * 1024 * 1024 + 1)
		try handle.close()
		let store = ScanTaskStore(rootURL: root.appendingPathComponent("tasks", isDirectory: true))
		let task = try store.createImport(requestedSourceCount: 1)
		XCTAssertThrowsError(try store.stageFile(source, for: task.id, selectionIndex: 0))
		XCTAssertTrue(try store.checkpoint(id: task.id).sources.isEmpty)
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.rootURL.appendingPathComponent(task.id.uuidString).path), ["manifest.json"])
	}

	func testImportSelectionOverOneHundredIsRejectedBeforeCheckpointCreation() throws {
		let root = try temporaryRoot().appendingPathComponent("tasks", isDirectory: true)
		let store = ScanTaskStore(rootURL: root)
		XCTAssertThrowsError(try store.createImport(requestedSourceCount: 101)) { error in
			guard case ScanTaskError.tooManySources = error else { return XCTFail("Expected tooManySources, got \(error)") }
		}
		XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
	}

	func testExactlyOneHundredImportSelectionsRemainAllowed() throws {
		let root = try temporaryRoot().appendingPathComponent("tasks", isDirectory: true)
		let task = try ScanTaskStore(rootURL: root).createImport(requestedSourceCount: 100)
		XCTAssertEqual(task.missingSelectionIndices?.count, 100)
	}

	func testTaskAndRootStagingBudgetsRejectNewBytesWithoutChangingExistingSources() throws {
		let fixture = try temporaryRoot()
		let limits = ScanTaskStorageLimits(maximumSourceCount: 100, maximumSourceBytes: 4096, maximumTaskBytes: 4096, maximumRootBytes: 8192, minimumFreeBytes: 0)
		let root = fixture.appendingPathComponent("tasks", isDirectory: true)
		let store = ScanTaskStore(rootURL: root, testingLimits: limits)
		let task = try store.createImport(requestedSourceCount: 2)
		let first = try store.stageData(Data(repeating: 0x31, count: 3000), for: task.id, selectionIndex: 0)
		XCTAssertThrowsError(try store.stageData(Data(repeating: 0x32, count: 1500), for: task.id, selectionIndex: 1)) { error in
			guard case ScanTaskError.taskStorageLimit = error else { return XCTFail("Expected taskStorageLimit, got \(error)") }
		}
		XCTAssertEqual(try store.checkpoint(id: task.id).sources.map(\.id), [first.id])
		XCTAssertEqual(try Data(contentsOf: store.sourceURL(for: first, taskID: task.id)), Data(repeating: 0x31, count: 3000))
	}

	func testRootStagingBudgetCountsOtherPendingTasks() throws {
		let fixture = try temporaryRoot()
		let limits = ScanTaskStorageLimits(maximumSourceCount: 100, maximumSourceBytes: 4096, maximumTaskBytes: 8192, maximumRootBytes: 6144, minimumFreeBytes: 0)
		let store = ScanTaskStore(rootURL: fixture.appendingPathComponent("tasks", isDirectory: true), testingLimits: limits)
		let firstTask = try store.createImport(requestedSourceCount: 1)
		let retained = try store.stageData(Data(repeating: 0x41, count: 2300), for: firstTask.id, selectionIndex: 0)
		let secondTask = try store.createImport(requestedSourceCount: 1)
		XCTAssertThrowsError(try store.stageData(Data(repeating: 0x42, count: 2300), for: secondTask.id, selectionIndex: 0)) { error in
			guard case ScanTaskError.rootStorageLimit = error else { return XCTFail("Expected rootStorageLimit, got \(error)") }
		}
		XCTAssertEqual(try store.checkpoint(id: firstTask.id).sources.map(\.id), [retained.id])
		XCTAssertTrue(try store.checkpoint(id: secondTask.id).sources.isEmpty)
	}

	func testReplacingDamagedSourceDoesNotDoubleCountItsOldBytes() throws {
		let fixture = try temporaryRoot()
		let limits = ScanTaskStorageLimits(maximumSourceCount: 100, maximumSourceBytes: 64, maximumTaskBytes: 1500, maximumRootBytes: 3000, minimumFreeBytes: 0)
		let store = ScanTaskStore(rootURL: fixture.appendingPathComponent("tasks", isDirectory: true), testingLimits: limits)
		let task = try store.createImport(requestedSourceCount: 1)
		let originalData = Data(repeating: 0x51, count: 8)
		let source = try store.stageData(originalData, for: task.id, selectionIndex: 0)
		try Data(repeating: 0x52, count: 1400).write(to: store.sourceURL(for: source, taskID: task.id))
		XCTAssertThrowsError(try store.sourceURL(for: source, taskID: task.id))
		XCTAssertNoThrow(try store.replaceMissingSource(source.id, in: task.id, withData: originalData))
		XCTAssertEqual(try Data(contentsOf: store.sourceURL(for: source, taskID: task.id)), originalData)
	}

	func testPhotoTransferUsesOwnedURLAndStartupCleanupPreservesLiveCopy() throws {
		let fixture = try temporaryRoot()
		let root = fixture.appendingPathComponent("photo-imports", isDirectory: true)
		let staleDirectory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
		let unrelated = root.appendingPathComponent("keep.txt")
		try FileManager.default.createDirectory(at: staleDirectory, withIntermediateDirectories: true)
		try Data("stale".utf8).write(to: staleDirectory.appendingPathComponent("old.jpg"))
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		try Data("keep".utf8).write(to: unrelated)
		try ScanPhotoImportTemporaryStorage.prepare(root: root)
		XCTAssertFalse(FileManager.default.fileExists(atPath: staleDirectory.path))
		XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))

		let received = fixture.appendingPathComponent("photo.heic")
		let expected = Data([0x00, 0x01, 0x7f, 0xff])
		try expected.write(to: received)
		let owned = try ScanPhotoImportTemporaryStorage.importFile(at: received, root: root, minimumFreeBytes: 0)
		XCTAssertNotEqual(owned.fileURL.standardizedFileURL, received.standardizedFileURL)
		XCTAssertEqual(try Data(contentsOf: owned.fileURL), expected)
		try ScanPhotoImportTemporaryStorage.prepare(root: root)
		XCTAssertTrue(FileManager.default.fileExists(atPath: owned.fileURL.path), "A second prepare in the same process must not delete a live transferred file")
		let taskStore = ScanTaskStore(rootURL: fixture.appendingPathComponent("tasks", isDirectory: true), testingLimits: .testDefaults)
		let task = try taskStore.createImport(requestedSourceCount: 1)
		let source = try taskStore.stageFile(owned.fileURL, for: task.id, selectionIndex: 0)
		try owned.cleanup()
		XCTAssertFalse(FileManager.default.fileExists(atPath: owned.fileURL.path))
		XCTAssertEqual(try Data(contentsOf: taskStore.sourceURL(for: source, taskID: task.id)), expected)
	}

	func testPhotoTransferRejectsOversizedFileAndRemovesItsOwnTemporaryDirectory() throws {
		let fixture = try temporaryRoot()
		let root = fixture.appendingPathComponent("photo-imports", isDirectory: true)
		let oversized = fixture.appendingPathComponent("large.raw")
		XCTAssertTrue(FileManager.default.createFile(atPath: oversized.path, contents: nil))
		let handle = try FileHandle(forWritingTo: oversized)
		try handle.truncate(atOffset: 64 + 1)
		try handle.close()
		let limits = ScanTaskStorageLimits(maximumSourceCount: 100, maximumSourceBytes: 64, maximumTaskBytes: 100, maximumRootBytes: 100, minimumFreeBytes: 0)
		XCTAssertThrowsError(try ScanPhotoImportTemporaryStorage.importFile(at: oversized, root: root, limits: limits)) { error in
			guard case ScanTaskError.sourceTooLarge = error else { return XCTFail("Expected sourceTooLarge, got \(error)") }
		}
		XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))
		XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
	}

	func testPhotoTransferDeinitializationCleansUnconsumedTemporaryFile() throws {
		let fixture = try temporaryRoot()
		let root = fixture.appendingPathComponent("photo-imports", isDirectory: true)
		let received = fixture.appendingPathComponent("photo.png")
		try Data([0x01, 0x02]).write(to: received)
		weak var transferred: ScanPhotoImportFile?
		do {
			let owned = try ScanPhotoImportTemporaryStorage.importFile(at: received, root: root, minimumFreeBytes: 0)
			transferred = owned
			XCTAssertTrue(FileManager.default.fileExists(atPath: owned.fileURL.path))
		}
		transferred = nil
		XCTAssertNil(transferred)
		XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
	}

	func testSymlinkedStagingFileFailsClosed() throws {
		let fixture = try temporaryRoot()
		let root = fixture.appendingPathComponent("tasks", isDirectory: true)
		let store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(requestedSourceCount: 1)
		let healthy = try store.createImport(requestedSourceCount: 1)
		let outside = fixture.appendingPathComponent("outside.bin")
		try Data("outside".utf8).write(to: outside)
		let link = root.appendingPathComponent(task.id.uuidString, isDirectory: true).appendingPathComponent("linked.bin")
		try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
		XCTAssertThrowsError(try store.stageData(Data("candidate".utf8), for: task.id, selectionIndex: 0)) { error in
			guard case ScanTaskError.invalidCheckpoint = error else { return XCTFail("Expected invalidCheckpoint for the isolated task, got \(error)") }
		}
		XCTAssertEqual(try Data(contentsOf: outside), Data("outside".utf8))
		XCTAssertNoThrow(try store.stageData(Data("healthy".utf8), for: healthy.id, selectionIndex: 0))
		XCTAssertEqual(try store.loadPending().map(\.id), [healthy.id])
		XCTAssertTrue(try store.quarantinedTaskIDs().isEmpty)
		let isolated = root.appendingPathComponent(".corrupt-\(task.id.uuidString)", isDirectory: true).appendingPathComponent("linked.bin")
		XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: isolated.path)[.type] as? FileAttributeType, .typeSymbolicLink)
		XCTAssertThrowsError(try store.discardQuarantinedTasks([task.id]))
		XCTAssertEqual(try Data(contentsOf: outside), Data("outside".utf8))
	}

	func testStrayRootEntriesDoNotBlockOtherTasks() throws {
		let fixture = try temporaryRoot()
		let root = fixture.appendingPathComponent("tasks", isDirectory: true)
		let store = ScanTaskStore(rootURL: root)
		let healthy = try store.createImport(requestedSourceCount: 1)
		let outside = fixture.appendingPathComponent("outside", isDirectory: true)
		try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
		let kept = outside.appendingPathComponent("kept.bin")
		try Data("kept".utf8).write(to: kept)
		let stray = root.appendingPathComponent(".DS_Store")
		try Data("stray".utf8).write(to: stray)
		let linkedID = UUID()
		try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(linkedID.uuidString), withDestinationURL: outside)
		XCTAssertEqual(try store.loadPending().map(\.id), [healthy.id])
		XCTAssertNoThrow(try store.stageData(Data("page".utf8), for: healthy.id, selectionIndex: 0))
		XCTAssertThrowsError(try store.checkpoint(id: linkedID))
		XCTAssertThrowsError(try store.createImport(requestedSourceCount: 0, id: linkedID))
		XCTAssertEqual(try Data(contentsOf: stray), Data("stray".utf8))
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), ["kept.bin"])
		XCTAssertEqual(try Data(contentsOf: kept), Data("kept".utf8))
	}

	func testLoadPendingLeavesLiveRunningTaskAlone() throws {
		let store = ScanTaskStore(rootURL: try temporaryRoot())
		let task = try store.createImport(requestedSourceCount: 0)
		try store.update(task.id) { $0.state = .running }
		ScanTaskStore.setLive([task.id], true)
		defer { ScanTaskStore.setLive([task.id], false) }
		XCTAssertTrue(ScanTaskStore.isLive(task.id))
		XCTAssertEqual(try store.loadPending().first?.state, .running)
		XCTAssertEqual(try store.checkpoint(id: task.id).state, .running)
		ScanTaskStore.setLive([task.id], false)
		XCTAssertEqual(try store.loadPending().first?.state, .paused)
		XCTAssertEqual(try store.checkpoint(id: task.id).state, .paused)
	}

	func testInterruptedRecognitionContinuesWhenSceneReturns() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		let taskStore = ScanTaskStore(rootURL: try temporaryRoot())
		let queue = OcrQueue(container: database.persistence.container, taskStore: taskStore)
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true }, ocrQueue: queue)
		let reachedSave = expectation(description: "recognition reaches its first save")
		let interruptedRun = expectation(description: "interrupted recognition exits")
		let releaseSave = DispatchSemaphore(value: 0)
		defer {
			ScanPageTransaction.beforeSaveForTesting = nil
			queue.recognizeForTesting = nil
			queue.runDidFinishForTesting = nil
		}
		ScanPageTransaction.beforeSaveForTesting = {
			reachedSave.fulfill()
			_ = releaseSave.wait(timeout: .now() + 5)
		}
		queue.recognizeForTesting = { _ in [ScanOCRValue(order: 0, text: "回到前台后识别", box: CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.2))] }
		queue.runDidFinishForTesting = { interruptedRun.fulfill() }
		queue.enqueue(scan, access: session)
		await fulfillment(of: [reachedSave], timeout: 8)
		let taskID = try XCTUnwrap(taskStore.loadPending().first?.id)
		XCTAssertEqual(try taskStore.checkpoint(id: taskID).state, .running)
		session.sceneDidChange(.background)
		releaseSave.signal()
		await fulfillment(of: [interruptedRun], timeout: 8)
		ScanPageTransaction.beforeSaveForTesting = nil
		XCTAssertFalse(queue.isRunning(scan))
		XCTAssertEqual(try taskStore.checkpoint(id: taskID).state, .paused)
		XCTAssertTrue(page.currentOCRItems.isEmpty)
		let continued = expectation(description: "recognition continues by itself")
		queue.runDidFinishForTesting = { continued.fulfill() }
		session.sceneDidChange(.active)
		XCTAssertTrue(queue.isRunning(scan))
		await fulfillment(of: [continued], timeout: 8)
		XCTAssertTrue(try taskStore.loadPending().isEmpty)
		XCTAssertEqual(page.currentOCRItems.first?.transcript, "回到前台后识别")
	}

	func testContinueRecognitionStartsFreshAfterPageChanged() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		let taskStore = ScanTaskStore(rootURL: try temporaryRoot())
		let queue = OcrQueue(container: database.persistence.container, taskStore: taskStore)
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true }, ocrQueue: queue)
		let reachedSave = expectation(description: "recognition reaches its first save")
		let pausedRun = expectation(description: "paused recognition exits")
		let releaseSave = DispatchSemaphore(value: 0)
		defer {
			ScanPageTransaction.beforeSaveForTesting = nil
			queue.recognizeForTesting = nil
			queue.runDidFinishForTesting = nil
		}
		ScanPageTransaction.beforeSaveForTesting = {
			reachedSave.fulfill()
			_ = releaseSave.wait(timeout: .now() + 5)
		}
		queue.recognizeForTesting = { _ in [ScanOCRValue(order: 0, text: "改页后重新识别", box: CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.2))] }
		queue.runDidFinishForTesting = { pausedRun.fulfill() }
		queue.enqueue(scan, access: session)
		await fulfillment(of: [reachedSave], timeout: 8)
		queue.cancel(scanID: scan.objectID)
		releaseSave.signal()
		await fulfillment(of: [pausedRun], timeout: 8)
		ScanPageTransaction.beforeSaveForTesting = nil
		let stale = try XCTUnwrap(taskStore.loadPending().first)
		XCTAssertEqual(stale.state, .paused)
		page.contentRevision += 1
		try context.save()
		let grant = try await session.authorize(scans: [scan], reason: "continue recognition")
		XCTAssertFalse(queue.resume(stale, for: scan, access: session, grant: grant))
		let finished = expectation(description: "fresh recognition finishes")
		queue.runDidFinishForTesting = { finished.fulfill() }
		XCTAssertTrue(queue.continueRecognition(stale, for: scan, access: session, grant: grant))
		await fulfillment(of: [finished], timeout: 8)
		XCTAssertTrue(try taskStore.loadPending().isEmpty)
		XCTAssertEqual(page.currentOCRItems.first?.transcript, "改页后重新识别")
	}

	func testFirstPageRecognitionOnlyRenamesUntouchedDefaultTitle() throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let untouched = try fixture.makeScan(pageCount: 1)
		let renamed = try fixture.makeScan(pageCount: 1)
		XCTAssertEqual(untouched.title, untouched.defaultTitle)
		let renamedTitle = renamed.defaultTitle + " 发票"
		renamed.title = renamedTitle
		try context.save()
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		for scan in [untouched, renamed] {
			let page = try XCTUnwrap(scan.capturesArray.first)
			try OcrQueue.commit(
				[ScanOCRValue(order: 0, text: "识别到的首行", box: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))],
				to: page.objectID,
				expectedImageRevision: page.imageRevision,
				expectedContentRevision: page.contentRevision,
				coordinator: database.persistence.container.persistentStoreCoordinator,
				mergingInto: [context],
				setTitleFromFirstPage: true,
				access: try session.ocrAccess(for: scan, grant: nil),
				save: { try $0.save() }
			)
		}
		XCTAssertEqual(untouched.title, "识别到的首行")
		XCTAssertEqual(renamed.title, renamedTitle)
	}

	func testFirstManifestWriteFailureRollsBackNewTaskDirectory() throws {
		let root = try temporaryRoot()
		let store = ScanTaskStore(rootURL: root)
		let taskID = UUID()
		let directory = root.appendingPathComponent(taskID.uuidString, isDirectory: true)
		store.beforeSaveForTesting = { throw CocoaError(.fileWriteUnknown) }
		XCTAssertThrowsError(try store.createImport(requestedSourceCount: 1, id: taskID)) { error in
			XCTAssertEqual((error as NSError).code, CocoaError.fileWriteUnknown.rawValue)
		}
		store.beforeSaveForTesting = nil
		XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
		XCTAssertTrue(try store.loadPending().isEmpty)
		XCTAssertEqual(try store.createImport(requestedSourceCount: 1, id: taskID).id, taskID)
	}

	func testStageWriteFailurePreservesExistingCheckpoint() throws {
		let root = try temporaryRoot()
		let store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(requestedSourceCount: 2)
		let original = try store.stageData(Data("first".utf8), for: task.id, selectionIndex: 0)
		let directory = root.appendingPathComponent(task.id.uuidString, isDirectory: true)
		let manifest = directory.appendingPathComponent("manifest.json")
		let previousManifest = try Data(contentsOf: manifest)

		store.beforeSaveForTesting = { throw CocoaError(.fileWriteUnknown) }
		XCTAssertThrowsError(try store.stageData(Data("second".utf8), for: task.id, selectionIndex: 1))
		store.beforeSaveForTesting = nil
		XCTAssertEqual(try Data(contentsOf: manifest), previousManifest)
		XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)), ["manifest.json", original.relativePath])
		XCTAssertNoThrow(try store.stageData(Data("second".utf8), for: task.id, selectionIndex: 1))
	}

	func testOldEmptyTaskDirectoryDoesNotBlockRecovery() throws {
		let root = try temporaryRoot()
		let store = ScanTaskStore(rootURL: root)
		let healthy = try store.createImport(requestedSourceCount: 1)
		let emptyID = UUID()
		let empty = root.appendingPathComponent(emptyID.uuidString, isDirectory: true)
		try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)

		XCTAssertEqual(try store.loadPending().map(\.id), [healthy.id])
		XCTAssertFalse(FileManager.default.fileExists(atPath: empty.path))
		XCTAssertNoThrow(try store.stageData(Data("first page".utf8), for: healthy.id, selectionIndex: 0))
	}

	func testCorruptManifestDoesNotBlockStagingAndRetainsOriginalFiles() throws {
		let root = try temporaryRoot()
		let store = ScanTaskStore(rootURL: root)
		let corrupt = try store.createImport(requestedSourceCount: 1)
		let healthy = try store.createImport(requestedSourceCount: 1)
		let retained = Data("retained source".utf8)
		let source = try store.stageData(retained, for: corrupt.id, selectionIndex: 0)
		let directory = root.appendingPathComponent(corrupt.id.uuidString, isDirectory: true)
		let manifest = directory.appendingPathComponent("manifest.json")
		let damagedManifest = Data("not a manifest".utf8)
		try damagedManifest.write(to: manifest)

		XCTAssertThrowsError(try store.checkpoint(id: corrupt.id)) { error in
			guard case ScanTaskError.invalidCheckpoint = error else { return XCTFail("Expected invalidCheckpoint, got \(error)") }
		}
		XCTAssertEqual(try Data(contentsOf: manifest), damagedManifest)
		XCTAssertTrue(try store.quarantinedTaskIDs().isEmpty)

		let staged = try store.stageData(Data("healthy source".utf8), for: healthy.id, selectionIndex: 0)
		let newTask = try store.createImport(requestedSourceCount: 0)
		let reopened = ScanTaskStore(rootURL: root)
		XCTAssertEqual(Set(try reopened.loadPending().map(\.id)), [healthy.id, newTask.id])
		XCTAssertEqual(try reopened.quarantinedTaskIDs(), [corrupt.id])
		XCTAssertEqual(try store.quarantinedTaskIDs(), [corrupt.id])
		XCTAssertNoThrow(try reopened.sourceURL(for: staged, taskID: healthy.id))
		XCTAssertThrowsError(try reopened.createImport(requestedSourceCount: 1, id: corrupt.id))
		XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
		let quarantine = root.appendingPathComponent(".corrupt-\(corrupt.id.uuidString)", isDirectory: true)
		XCTAssertEqual(try Data(contentsOf: quarantine.appendingPathComponent("manifest.json")), damagedManifest)
		XCTAssertEqual(try Data(contentsOf: quarantine.appendingPathComponent(source.relativePath)), retained)
	}

	func testDiscardingQuarantineFreesStagingBudgetWithoutDeletingHealthyTasks() throws {
		let root = try temporaryRoot()
		let originalStore = ScanTaskStore(rootURL: root)
		let healthy = try originalStore.createImport(requestedSourceCount: 1)
		let corruptID = UUID()
		let corruptDirectory = root.appendingPathComponent(corruptID.uuidString, isDirectory: true)
		try FileManager.default.createDirectory(at: corruptDirectory, withIntermediateDirectories: false)
		let damaged = Data(repeating: 0xFF, count: 2048)
		try damaged.write(to: corruptDirectory.appendingPathComponent("source.pdf"))
		let healthyManifest = root.appendingPathComponent(healthy.id.uuidString, isDirectory: true).appendingPathComponent("manifest.json")
		let healthyManifestBytes = try Data(contentsOf: healthyManifest).count
		let limits = ScanTaskStorageLimits(maximumSourceCount: 100, maximumSourceBytes: 4096,
			maximumTaskBytes: 8192, maximumRootBytes: Int64(healthyManifestBytes + damaged.count + 128), minimumFreeBytes: 0)
		let store = ScanTaskStore(rootURL: root, testingLimits: limits)

		XCTAssertEqual(try store.loadPending().map(\.id), [healthy.id])
		XCTAssertEqual(try store.quarantinedTaskIDs(), [corruptID])
		XCTAssertThrowsError(try store.stageData(Data(repeating: 0x41, count: 256), for: healthy.id, selectionIndex: 0)) { error in
			guard case ScanTaskError.rootStorageLimit = error else { return XCTFail("Expected rootStorageLimit, got \(error)") }
		}
		XCTAssertTrue(try store.checkpoint(id: healthy.id).sources.isEmpty)
		try store.discardQuarantinedTasks([corruptID, healthy.id])
		XCTAssertTrue(try store.quarantinedTaskIDs().isEmpty)
		XCTAssertNoThrow(try store.stageData(Data(repeating: 0x41, count: 256), for: healthy.id, selectionIndex: 0))
		XCTAssertNoThrow(try store.createImport(requestedSourceCount: 0))
	}

	func testDiscardingQuarantineRejectsSymlinksAndPreservesTheirTargets() throws {
		let root = try temporaryRoot()
		let outside = try temporaryRoot()
		let file = outside.appendingPathComponent("source.pdf")
		try Data("preserve".utf8).write(to: file)
		let corruptID = UUID()
		let quarantine = root.appendingPathComponent(".corrupt-\(corruptID.uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: quarantine, withIntermediateDirectories: false)
		let link = quarantine.appendingPathComponent("source.pdf")
		try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
		let store = ScanTaskStore(rootURL: root)
		XCTAssertThrowsError(try store.discardQuarantinedTasks([corruptID])) { error in
			guard case ScanTaskError.invalidPath = error else { return XCTFail("Expected invalidPath, got \(error)") }
		}
		XCTAssertEqual(try Data(contentsOf: link), Data("preserve".utf8))
	}

	func testExistingTaskCanBePausedWhenQuarantineFillsSharedBudget() throws {
		let root = try temporaryRoot()
		let originalStore = ScanTaskStore(rootURL: root)
		let healthy = try originalStore.createImport(requestedSourceCount: 0)
		try originalStore.update(healthy.id) { $0.state = .running }
		let corruptDirectory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
		try FileManager.default.createDirectory(at: corruptDirectory, withIntermediateDirectories: false)
		try Data(repeating: 0xFF, count: 2048).write(to: corruptDirectory.appendingPathComponent("manifest.json"))
		let limits = ScanTaskStorageLimits(maximumSourceCount: 100, maximumSourceBytes: 4096,
			maximumTaskBytes: 8192, maximumRootBytes: 2048, minimumFreeBytes: 0)
		let store = ScanTaskStore(rootURL: root, testingLimits: limits)

		let recovered = try XCTUnwrap(store.loadPending().first)
		XCTAssertEqual(recovered.id, healthy.id)
		XCTAssertEqual(recovered.state, .paused)
		XCTAssertEqual(try store.checkpoint(id: healthy.id).state, .paused)
		XCTAssertThrowsError(try store.createImport(requestedSourceCount: 0)) { error in
			guard case ScanTaskError.rootStorageLimit = error else { return XCTFail("Expected rootStorageLimit, got \(error)") }
		}
	}

	func testAvailableSpacePreflightRejectsOverflow() throws {
		let root = try temporaryRoot()
		XCTAssertThrowsError(try ScanTaskStore.ensureAvailableSpace(at: root, incomingBytes: Int64.max, minimumFreeBytes: 1)) { error in
			guard case ScanTaskError.insufficientDiskSpace = error else { return XCTFail("Expected insufficientDiskSpace, got \(error)") }
		}
		XCTAssertThrowsError(try ScanTaskStore.ensureAvailableSpace(at: root, incomingBytes: 1, minimumFreeBytes: Int64.max / 2)) { error in
			guard case ScanTaskError.insufficientDiskSpace = error else { return XCTFail("Expected insufficientDiskSpace, got \(error)") }
		}
	}

	func testCameraReplacementKeepsEditsMergedWhileCameraWasOpen() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let fixture = ScanTestFixture(context: database.persistence.container.viewContext)
		let scan = try fixture.makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		try fixture.setLines([("old", CGRect(x: 0.1, y: 0.1, width: 0.6, height: 0.2))], on: page)
		let original = page.imageData
		let image = try XCTUnwrap(page.image)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "camera")
		var camera = ScanCameraPresentation()
		let controller = NSObject()
		let token = try XCTUnwrap(camera.begin(.replace(page, grant)))
		XCTAssertTrue(camera.makeReadyToPresent(token))
		XCTAssertTrue(camera.setDisplayed(ObjectIdentifier(controller), token: token))
		let item = try XCTUnwrap(page.currentOCRItems.first)
		try ScanPageEdits(access: access).correct(item, text: "corrected", suppressed: true, grant: grant)
		let request = try XCTUnwrap(camera.claimDelegate(ObjectIdentifier(controller), acceptingScan: true, pageCount: 1))
		let baseline = try XCTUnwrap(request.replacement)
		XCTAssertLessThan(baseline.contentRevision, page.contentRevision)
		XCTAssertThrowsError(try ScanImport.replace(page, with: image, grant: grant, access: access, expectedPage: baseline))
		XCTAssertEqual(page.imageData, original)
		XCTAssertEqual(page.currentOCRItems.first?.correctedText, "corrected")
		XCTAssertEqual(page.currentOCRItems.first?.isSuppressed, true)
	}

	func testReplacementChecksUnmergedParentLockAndPageIdentityInStore() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		context.automaticallyMergesChangesFromParent = false
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		let baseline = try XCTUnwrap(ScanReplacementBaseline(page))
		let image = try XCTUnwrap(page.image)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "camera")
		let sibling = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
		sibling.persistentStoreCoordinator = context.persistentStoreCoordinator
		let saved = try XCTUnwrap(try sibling.existingObject(with: page.objectID) as? ScanCapture)
		let parent = try XCTUnwrap(saved.parent)
		parent.locked = true
		try sibling.save()
		XCTAssertFalse(scan.locked)
		XCTAssertThrowsError(try ScanImport.replace(page, with: image, grant: grant, access: access, expectedPage: baseline))
		parent.locked = false
		saved.id = UUID()
		try sibling.save()
		XCTAssertThrowsError(try ScanImport.replace(page, with: image, grant: grant, access: access, expectedPage: baseline))
		saved.id = baseline.pageID
		saved.parent = try ScanTestFixture(context: sibling).makeScan(pageCount: 1)
		try sibling.save()
		XCTAssertThrowsError(try ScanImport.replace(page, with: image, grant: grant, access: access, expectedPage: baseline))
		XCTAssertEqual(saved.imageRevision, baseline.imageRevision)
	}

	func testMultipleRescansRequireOneChoiceAndIgnoreLateCallbacks() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let scan = try ScanTestFixture(context: database.persistence.container.viewContext).makeScan(pageCount: 1, locked: true)
		let page = try XCTUnwrap(scan.capturesArray.first)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "camera")
		var camera = ScanCameraPresentation()
		let controller = NSObject()
		for cancel in [true, false] {
			let token = try XCTUnwrap(camera.begin(.replace(page, grant)))
			XCTAssertTrue(camera.makeReadyToPresent(token))
			XCTAssertTrue(camera.setDisplayed(ObjectIdentifier(controller), token: token))
			XCTAssertNotNil(camera.claimDelegate(ObjectIdentifier(controller), acceptingScan: true, pageCount: 3))
			XCTAssertNil(camera.finishAccepted(token))
			XCTAssertNil(camera.claimDelegate(ObjectIdentifier(controller), acceptingScan: true))
			XCTAssertNil(camera.acceptReplacementChoice(UUID()))
			if cancel {
				XCTAssertTrue(camera.closesOnLeave(appLock: false))
				XCTAssertNotNil(camera.cancelPending())
			} else {
				XCTAssertEqual(camera.acceptReplacementChoice(token)?.replacement, ScanReplacementBaseline(page))
				XCTAssertNotNil(camera.finishAccepted(token))
			}
			XCTAssertNil(camera.acceptReplacementChoice(token))
		}
	}

	func testMultipleRecapturesNeedConfirmationBeforeFillingOneSlot() throws {
		var camera = ScanCameraPresentation()
		let controller = NSObject()
		let token = try XCTUnwrap(camera.begin(.resumeImport(taskID: UUID(), selectionIndex: 0)))
		XCTAssertTrue(camera.makeReadyToPresent(token))
		XCTAssertTrue(camera.setDisplayed(ObjectIdentifier(controller), token: token))
		XCTAssertNotNil(camera.claimDelegate(ObjectIdentifier(controller), acceptingScan: true, pageCount: 2))
		XCTAssertNil(camera.finishAccepted(token))
		XCTAssertNotNil(camera.acceptReplacementChoice(token))
		XCTAssertNotNil(camera.finishAccepted(token))
	}

	func testRecoveredCameraPagesUseImportGrantForLockedScanOCR() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(pageCount: 1, locked: true)
		let first = try XCTUnwrap(scan.capturesArray.first)
		let box = CGRect(x: 0.1, y: 0.1, width: 0.6, height: 0.2)
		try fixture.setLines([("original", box)], on: first)
		let store = ScanTaskStore(rootURL: try temporaryRoot())
		let queue = OcrQueue(container: database.persistence.container, taskStore: store)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true }, ocrQueue: queue)
		let task = try store.createImport(existingDestinationID: XCTUnwrap(scan.id), requestedSourceCount: 1)
		try store.update(task.id) { $0.acquisitionKind = "camera" }
		_ = try store.finishAcquisition(task.id)
		_ = try store.stageRecoveredImage(XCTUnwrap(first.image), for: task.id, selectionIndex: 0)
		let result = try await ScanImport.runTask(id: task.id, store: store, context: context, access: access) { _, _, _ in }
		XCTAssertTrue(result.requiresExistingDestination)
		XCTAssertNoThrow(try access.validate(XCTUnwrap(result.grant), scans: [scan]))
		let done = expectation(description: "locked camera import recognized")
		queue.recognizeForTesting = { _ in [ScanOCRValue(order: 0, text: "new", box: box)] }
		queue.runDidFinishForTesting = { done.fulfill() }
		let opened = try CameraScanViewModel.recognizeImport(result, in: context, access: access, queue: queue)
		XCTAssertEqual(opened?.objectID, scan.objectID)
		await fulfillment(of: [done], timeout: 8)
		XCTAssertEqual(scan.capturesArray.compactMap { $0.currentOCRItems.first?.transcript }, ["original", "new"])
		XCTAssertTrue(try store.loadPending().isEmpty)
	}

	func testMixedPDFImportKeepsRoundedLongEdgeAndRotatedPages() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let store = ScanTaskStore(rootURL: try temporaryRoot())
		let task = try store.createImport(requestedSourceCount: 1)
		let data = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 600, height: 1100)).pdfData { renderer in
			for height in [1100, 1101, 1102] {
				let bounds = CGRect(x: 0, y: 0, width: 600, height: height)
				renderer.beginPage(withBounds: bounds, pageInfo: [:])
				UIColor.white.setFill()
				renderer.fill(bounds)
			}
		}
		let document = try XCTUnwrap(PDFDocument(data: data))
		let middle = try XCTUnwrap(document.page(at: 1))
		XCTAssertEqual(middle.bounds(for: .mediaBox).height, 1101)
		XCTAssertEqual(ScanImport.image(from: middle)?.cgImage?.height, 2400)
		middle.rotation = 90
		XCTAssertEqual(ScanImport.image(from: middle)?.cgImage?.width, 2400)
		try store.stageData(XCTUnwrap(document.dataRepresentation()), for: task.id, selectionIndex: 0, fileExtension: "pdf", pageCount: nil)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let result = try await ScanImport.runTask(id: task.id, store: store, context: context, access: access) { _, _, _ in }
		XCTAssertEqual(result.importedPages, 3)
		XCTAssertEqual(result.droppedPages, 0)
		let scan = try ScanPageIdentityValidation.uniqueScan(with: XCTUnwrap(result.scanID), in: context)
		XCTAssertEqual(scan.capturesArray.compactMap(\.image).map { $0.size.width > $0.size.height }, [false, true, false])
	}

	func testCameraStagingBoundsLongestEdgeAndPreservesOrientation() throws {
		let root = try temporaryRoot()
		let format = UIGraphicsImageRendererFormat(); format.scale = 1
		let image = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 3000), format: format).image { renderer in
			UIColor.white.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 100, height: 3000))
		}
		let turned = UIImage(cgImage: try XCTUnwrap(image.cgImage), scale: 1, orientation: .left)
		let store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(requestedSourceCount: 1)
		let source = try store.stageImage(turned, for: task.id, selectionIndex: 0)
		let bytes = try Data(contentsOf: store.sourceURL(for: source, taskID: task.id))
		let staged = try XCTUnwrap(UIImage(data: bytes)?.cgImage)
		XCTAssertEqual(staged.width, 2400)
		XCTAssertEqual(staged.height, 80)
	}

	func testImportedTallImageUsesBoundedDecoderAndKeepsStagedOriginal() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let root = try temporaryRoot()
		let store = ScanTaskStore(rootURL: root)
		let task = try store.createImport(requestedSourceCount: 1)
		let format = UIGraphicsImageRendererFormat(); format.scale = 1
		let image = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 3000), format: format).image { renderer in
			UIColor.white.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 100, height: 3000))
		}
		let original = try XCTUnwrap(image.pngData())
		let source = try store.stageData(original, for: task.id, selectionIndex: 0, fileExtension: "png")
		XCTAssertEqual(try Data(contentsOf: store.sourceURL(for: source, taskID: task.id)), original)
		let context = database.persistence.container.viewContext
		let result = try await ScanImport.runTask(id: task.id, store: store, context: context,
			access: ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })) { _, _, _ in }
		XCTAssertEqual(result.importedPages, 1)
		let request = NSFetchRequest<ScanCapture>(entityName: "ScanCapture")
		let page = try XCTUnwrap(context.fetch(request).first)
		let saved = try XCTUnwrap(UIImage(data: try XCTUnwrap(page.imageData))?.cgImage)
		XCTAssertEqual(saved.width, 80)
		XCTAssertEqual(saved.height, 2400)
	}
}

final class scannerTests: XCTestCase {
	func testCameraBusyErrorExplainsHowToResumeRecapture() {
		let error = ScanUserError.cameraBusy
		XCTAssertFalse(error.title.isEmpty)
		XCTAssertTrue(error.message.localizedCaseInsensitiveContains("补拍") || error.message.localizedCaseInsensitiveContains("recapture"))
	}

	
	var persistence: PersistenceController!
	var context: NSManagedObjectContext!

	private func insert<T: NSManagedObject>(_ type: T.Type) -> T {
		let name = String(describing: type)
		let entity = context.persistentStoreCoordinator!.managedObjectModel.entitiesByName[name]!
		return NSManagedObject(entity: entity, insertInto: context) as! T
	}
	
	override func setUpWithError() throws {
		ScanLockGate.resetForTests()
		persistence = PersistenceController(inMemory: true)
		context = persistence.container.viewContext
	}
	
	override func tearDownWithError() throws {
		context = nil
		persistence = nil
	}
	
	// MARK: - 造一份带文字位置的假扫描件
	
	/// 画一张白底带灰线的“扫描页”，模拟纸张。
	private func pageImage(size: CGSize = CGSize(width: 1200, height: 1600)) -> UIImage {
		UIGraphicsImageRenderer(size: size).image { ctx in
			UIColor.white.setFill()
			ctx.fill(CGRect(origin: .zero, size: size))
			UIColor(white: 0.75, alpha: 1).setFill()
			for i in 0..<8 {
				ctx.fill(CGRect(x: 120, y: 200 + i * 150, width: 900, height: 8))
			}
		}
	}
	
	/// lines 的 box 用 Vision 的坐标系：左下原点、0~1 归一化。
	@discardableResult
	private func makeScan(category: ScanCategory, lines: [(String, CGRect)]) -> Scan {
		let scan = insert(Scan.self)
		scan.createDefaults()
		scan.scanCategory = category
		scan.title = "测试扫描件"
		
		let capture = insert(ScanCapture.self)
		capture.id = UUID()
		capture.timestamp = Date()
		capture.order = 0
		let image = pageImage()
		capture.createImage(fullSizedImage: image)
		capture.createThumbnail(fullSizedImage: image)
		
		for (index, line) in lines.enumerated() {
			let item = insert(ScanRecognizedItem.self)
			item.id = UUID()
			item.timestamp = Date()
			item.order = Int32(index)
			item.transcript = line.0
			item.boxX = line.1.minX
			item.boxY = line.1.minY
			item.boxWidth = line.1.width
			item.boxHeight = line.1.height
			capture.addToRecognizedItems(item)
		}
		capture.ocrRevision = capture.imageRevision
		
		scan.addToCaptures(capture)
		try? context.save()
		return scan
	}
	
	// MARK: - 可搜索 PDF
	
	func testExportedPdfTextIsSearchable() throws {
		let scan = makeScan(category: .office, lines: [
			("云鑫全能扫描测试文档", CGRect(x: 0.10, y: 0.88, width: 0.55, height: 0.035)),
			("合计 1234.56 元", CGRect(x: 0.10, y: 0.70, width: 0.35, height: 0.030)),
			("INVOICE NUMBER 8891", CGRect(x: 0.10, y: 0.55, width: 0.50, height: 0.030)),
		])
		
		let data = try XCTUnwrap(scan.pdfData(options: ScanExportOptions()), "导出 PDF 失败")
		let document = try XCTUnwrap(PDFDocument(data: data), "生成的 PDF 打不开")
		XCTAssertEqual(document.pageCount, 1)
		
		let extracted = document.page(at: 0)?.string ?? ""
		XCTAssertFalse(extracted.isEmpty, "PDF 里提取不到任何文字，文字层没生效")
		
		for keyword in ["云鑫", "1234.56", "INVOICE", "8891"] {
			XCTAssertFalse(
				document.findString(keyword, withOptions: [.caseInsensitive]).isEmpty,
				"在导出的 PDF 里搜不到「\(keyword)」"
			)
		}
	}
	
	/// 老写法会把 OCR 文字以不透明黑色印在页面上。这里确认文字区域没有变黑。
	func testExportedPdfHasNoVisibleTextInk() throws {
		let scan = makeScan(category: .office, lines: [
			("这一行不应该被画出来", CGRect(x: 0.10, y: 0.86, width: 0.60, height: 0.040)),
		])
		let data = try XCTUnwrap(scan.pdfData(options: ScanExportOptions()))
		let page = try XCTUnwrap(PDFDocument(data: data)?.page(at: 0))
		let bounds = page.bounds(for: .mediaBox)
		let rendered = UIGraphicsImageRenderer(size: bounds.size).image { ctx in
			UIColor.white.setFill()
			ctx.fill(CGRect(origin: .zero, size: bounds.size))
			ctx.cgContext.translateBy(x: 0, y: bounds.height)
			ctx.cgContext.scaleBy(x: 1, y: -1)
			page.draw(with: .mediaBox, to: ctx.cgContext)
		}
		
		// 取文字所在那条带（转换成左上原点）
		let band = CGRect(
			x: 0.10 * bounds.width,
			y: (1 - 0.86 - 0.040) * bounds.height,
			width: 0.60 * bounds.width,
			height: 0.040 * bounds.height
		)
		XCTAssertEqual(darkPixelRatio(of: rendered, in: band), 0, accuracy: 0.005,
					   "文字区域出现了深色像素，说明 OCR 文字被可见地印在了扫描件上")
	}
	
	// MARK: - 证件涂黑

	func testRedactedPDFRemovesHiddenNumbersAndPreservesOriginals() throws {
		let cases: [(ScanCategory, ScanExportPaper, String)] = [
			(.identity, .original, "1234 5678 9012 3456"),
			(.identity, .a4, "1234-5678-9012-3456"),
			(.office, .original, "12345678901234567X"),
			(.office, .a4, "1234567890123456")
		]
		let numberBox = CGRect(x: 0.15, y: 0.40, width: 0.65, height: 0.05)
		for (category, paper, number) in cases {
			let scan = makeScan(category: category, lines: [
				("PUBLIC NOTE", CGRect(x: 0.1, y: 0.8, width: 0.4, height: 0.04)),
				(number, numberBox)
			])
			let capture = try XCTUnwrap(scan.capturesArray.first)
			// 合成测试号码，同时放进原图和 OCR，确认导出的像素与文字层都脱敏。
			let format = UIGraphicsImageRendererFormat()
			format.scale = 1
			let size = CGSize(width: 600, height: 800)
			let source = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
				UIColor.white.setFill()
				ctx.fill(CGRect(origin: .zero, size: size))
				(number as NSString).draw(in: CGRect(x: 90, y: 440, width: 390, height: 40),
					withAttributes: [.font: UIFont.systemFont(ofSize: 20), .foregroundColor: UIColor.black])
			}
			capture.createImage(fullSizedImage: source)
			try context.save()
			let originalData = capture.imageData
			let originalText = capture.recognizedItemsArray.compactMap(\.transcript)
			var options = ScanExportOptions()
			options.paper = paper
			options.redactDigits = category == .office // identity 必须在默认 false 时也脱敏。
			let data = try XCTUnwrap(scan.pdfData(options: options))
			let document = try XCTUnwrap(PDFDocument(data: data))
			let page = try XCTUnwrap(document.page(at: 0))
			let token = number.filter { !$0.isWhitespace && $0 != "-" }
			for text in [document.string, page.selection(for: page.bounds(for: .mediaBox))?.string] {
				let normalized = (text ?? "").filter { !$0.isWhitespace && $0 != "-" }
				XCTAssertFalse(normalized.contains(token), "隐藏文字或全选复制泄露：\(number)")
			}
			XCTAssertTrue(document.findString(number, withOptions: []).isEmpty)
			XCTAssertFalse(document.findString("PUBLIC", withOptions: []).isEmpty, "非敏感文字仍应可搜索")
			let bounds = page.bounds(for: .mediaBox)
			let rendered = page.thumbnail(of: bounds.size, for: .mediaBox)
			// 600×800 测试原图等比放进 A4 后，内容区为 595.2×793.6、上下留白 24.1。
			let content = paper == .a4
				? CGRect(x: 0, y: 24.1, width: 595.2, height: 793.6)
				: CGRect(origin: .zero, size: bounds.size)
			let covered = CGRect(x: content.minX + content.width * 0.15,
				y: content.minY + content.height * 0.55,
				width: content.width * 0.65, height: content.height * 0.05)
			XCTAssertGreaterThan(darkPixelRatio(of: rendered, in: covered), 0.9)
			let untouched = CGRect(x: content.minX + content.width * 0.1,
				y: content.minY + content.height * 0.16,
				width: content.width * 0.4, height: content.height * 0.04)
			XCTAssertLessThan(darkPixelRatio(of: rendered, in: untouched), 0.01)
			let attachment = XCTAttachment(image: rendered)
			attachment.name = "Redacted PDF \(category.rawValue) \(paper.rawValue)"
			attachment.lifetime = .keepAlways
			add(attachment)
			XCTAssertEqual(capture.imageData, originalData)
			XCTAssertEqual(capture.recognizedItemsArray.compactMap(\.transcript), originalText)
		}
	}

	func testRedactedPDFRemovesOverlappingOCRFragments() throws {
		let scan = makeScan(category: .identity, lines: [
			("PUBLIC NOTE", CGRect(x: 0.1, y: 0.8, width: 0.4, height: 0.04)),
			("1234 5678 9012 3456", CGRect(x: 0.15, y: 0.40, width: 0.65, height: 0.05)),
			("1234", CGRect(x: 0.15, y: 0.40, width: 0.15, height: 0.05)),
			("5678", CGRect(x: 0.31, y: 0.40, width: 0.15, height: 0.05)),
			("9012", CGRect(x: 0.47, y: 0.40, width: 0.15, height: 0.05)),
			("3456", CGRect(x: 0.63, y: 0.40, width: 0.15, height: 0.05)),
			("PADDING", CGRect(x: 0.2, y: 0.454, width: 0.1, height: 0.003))
		])
		let document = scan.pdfDocument()
		let text = document.string ?? ""
		for hidden in ["1234", "5678", "9012", "3456", "PADDING"] {
			XCTAssertFalse(text.contains(hidden), "遮挡区内的其它 OCR 框也必须剔除")
			XCTAssertTrue(document.findString(hidden, withOptions: []).isEmpty)
		}
		XCTAssertTrue(text.contains("PUBLIC"))
	}

	func testOrdinaryPDFKeepsNumberSearchAndHonorsSearchableOption() throws {
		let number = "1234567890123456"
		let scan = makeScan(category: .office, lines: [
			(number, CGRect(x: 0.15, y: 0.4, width: 0.65, height: 0.05))
		])
		scan.title = UUID().uuidString
		let url = try XCTUnwrap(scan.pdfDocumentFile())
		defer { try? FileManager.default.removeItem(at: url) }
		let document = try XCTUnwrap(PDFDocument(url: url))
		XCTAssertTrue(document.string?.contains(number) == true)
		XCTAssertFalse(document.findString(number, withOptions: []).isEmpty)
		var options = ScanExportOptions()
		options.searchable = false
		XCTAssertTrue((scan.pdfDocument(options: options).string ?? "").isEmpty)
	}
	
	func testIdentityRedactionCoversDetectedNumber() throws {
		let numberBox = CGRect(x: 0.15, y: 0.40, width: 0.55, height: 0.05)
		let scan = makeScan(category: .identity, lines: [
			("姓名 张三", CGRect(x: 0.15, y: 0.70, width: 0.30, height: 0.04)),
			("6222 0202 0000 1234", numberBox),
		])
		
		let image = try XCTUnwrap(scan.exportImages(options: ScanExportOptions()).first)
		let size = image.size
		// 号码那一条应该被黑掉（转换成左上原点）
		let covered = CGRect(
			x: numberBox.minX * size.width,
			y: (1 - numberBox.minY - numberBox.height) * size.height,
			width: numberBox.width * size.width,
			height: numberBox.height * size.height
		)
		XCTAssertGreaterThan(darkPixelRatio(of: image, in: covered), 0.9,
							 "带空格的银行卡号没有被遮住")
		
		// 姓名那一行不该被误伤
		let untouched = CGRect(x: 0.15 * size.width, y: (1 - 0.74) * size.height,
							   width: 0.30 * size.width, height: 0.04 * size.height)
		XCTAssertLessThan(darkPixelRatio(of: image, in: untouched), 0.5,
						  "不该被遮的区域也被涂黑了")
	}
	
	/// 没识别到号码时不能画黑条，并且界面要如实说明。
	func testNoRedactionClaimWhenNothingDetected() throws {
		let scan = makeScan(category: .identity, lines: [
			("姓名 张三", CGRect(x: 0.15, y: 0.70, width: 0.30, height: 0.04)),
		])
		XCTAssertFalse(scan.canRedactSensitiveNumbers, "没有长数字却声称能遮挡")
		
		let image = try XCTUnwrap(scan.exportImages(options: ScanExportOptions()).first)
		let whole = CGRect(origin: .zero, size: image.size)
		XCTAssertLessThan(darkPixelRatio(of: image, in: whole), 0.05,
						  "没识别到号码却画了黑条")
	}
	
	func testSensitiveNumberDetectionHandlesSpacing() {
		XCTAssertTrue(ScanImageFX.looksLikeSensitiveNumber("6222 0202 0000 1234"))
		XCTAssertTrue(ScanImageFX.looksLikeSensitiveNumber("110101199003071234"))
		XCTAssertTrue(ScanImageFX.looksLikeSensitiveNumber("11010119900307123X"))
		XCTAssertFalse(ScanImageFX.looksLikeSensitiveNumber("2026年8月15日"))
		XCTAssertFalse(ScanImageFX.looksLikeSensitiveNumber("合计 1234.56"))
	}
	
	// MARK: - 收据解析
	
	func testReceiptParsingReadsFullAmountAndChineseDate() throws {
		let scan = makeScan(category: .receipt, lines: [
			("云鑫便利店", CGRect(x: 0.1, y: 0.90, width: 0.3, height: 0.03)),
			("2026年8月15日", CGRect(x: 0.1, y: 0.80, width: 0.3, height: 0.03)),
			("合计 1234.56", CGRect(x: 0.1, y: 0.60, width: 0.3, height: 0.03)),
		])
		ReceiptParser.apply(to: scan)
		
		XCTAssertEqual(scan.amountText, "1234.56", "金额被截断了")
		XCTAssertEqual(scan.merchant, "云鑫便利店")
		let parts = Calendar.current.dateComponents([.year, .month, .day], from: try XCTUnwrap(scan.receiptDate))
		XCTAssertEqual(parts.year, 2026)
		XCTAssertEqual(parts.month, 8)
		XCTAssertEqual(parts.day, 15)
	}
	
	func testReceiptMerchantIgnoresGreeting() throws {
		let scan = makeScan(category: .receipt, lines: [
			("欢迎光临", CGRect(x: 0.1, y: 0.90, width: 0.3, height: 0.03)),
			("云鑫便利店", CGRect(x: 0.1, y: 0.86, width: 0.3, height: 0.03)),
		])
		ReceiptParser.apply(to: scan)
		XCTAssertEqual(scan.merchant, "云鑫便利店", "把「欢迎光临」当成了商家名")
	}

	func testReceiptPrefersLabeledIntegerTotalOverSubtotal() {
		let box = CGRect(x: 0.1, y: 0.80, width: 0.4, height: 0.03)
		let scan = makeScan(category: .receipt, lines: [
			("日期 2026-08-15", box),
			("Order 123456789012", box),
			("Subtotal 98.50", box),
			("小计 98.50", box),
			("TOTAL 108", box)
		])
		XCTAssertEqual(ReceiptParser.suggestions(for: scan).amountText, "108")
	}

	func testCashReceiptPrefersDueOrTotalOverCashReceived() {
		let box = CGRect(x: 0.1, y: 0.80, width: 0.4, height: 0.03)
		let due = makeScan(category: .receipt, lines: [("应付 56.00", box), ("实收 100.00", box), ("找零 44.00", box)])
		let total = makeScan(category: .receipt, lines: [("实收款：￥100.00", box), ("找零 44.00", box), ("合计（元）：56.00", box)])
		XCTAssertEqual(ReceiptParser.suggestions(for: due).amountText, "56.00")
		XCTAssertEqual(ReceiptParser.suggestions(for: total).amountText, "56.00")
	}

	func testReceiptRecognizesChinesePaymentAndInvoiceLabels() {
		let box = CGRect(x: 0.1, y: 0.80, width: 0.4, height: 0.03)
		let examples = [
			("合计（元）：128.00", "128.00"),
			("实付款：¥128.00", "128.00"),
			("实收 128.00", "128.00"),
			("（小写）¥100.00", "100.00"),
			("价税合计（小写）：￥１，２３４．５０", "1234.50")
		]
		for (line, expected) in examples {
			let scan = makeScan(category: .receipt, lines: [("小计 90.00", box), (line, box)])
			XCTAssertEqual(ReceiptParser.suggestions(for: scan).amountText, expected, line)
		}
		let invoice = makeScan(category: .receipt, lines: [("合计 90.00", box), ("（小写）¥100.00", box)])
		XCTAssertEqual(ReceiptParser.suggestions(for: invoice).amountText, "100.00")
		let unrelated = makeScan(category: .receipt, lines: [("实收款明细 55.00", box), ("合计（件）：10.00", box), ("小写订单号 12345.00", box)])
		XCTAssertNil(ReceiptParser.suggestions(for: unrelated).amountText)
	}

	func testReceiptLeavesDateAndOrderNumberOutOfAmount() {
		let box = CGRect(x: 0.1, y: 0.80, width: 0.4, height: 0.03)
		let scan = makeScan(category: .receipt, lines: [
			("2026.08.15", box),
			("123456789012", box),
			("订单金额明细 45.00", box),
			("Subtotal 98.50", box)
		])
		XCTAssertNil(ReceiptParser.suggestions(for: scan).amountText)
	}

	@MainActor
	func testReceiptOCRAndManualAmountUseSameStrictNormalization() throws {
		let box = CGRect(x: 0.1, y: 0.80, width: 0.4, height: 0.03)
		let scan = makeScan(category: .receipt, lines: [
			("金额：90.00", box),
			("合计金额：￥ 1,234.50 元", box)
		])
		let suggestion = try XCTUnwrap(ReceiptParser.suggestions(for: scan).amountText)
		XCTAssertEqual(suggestion, "1234.50")
		XCTAssertEqual(ScanReceipts.decimal(from: suggestion), Decimal(string: "1234.50"))
		XCTAssertEqual(ScanReceipts.decimal(from: "¥ 1,234.50"), Decimal(string: "1234.50"))
		XCTAssertEqual(ScanReceipts.decimal(from: "$-12.50"), Decimal(string: "-12.50"))
		XCTAssertNil(ScanReceipts.decimal(from: "¥1,23.50"))
		XCTAssertNil(ScanReceipts.decimal(from: "$12.50 元"))
		XCTAssertNil(ScanReceipts.decimal(from: "¥12.50 订单123"))
		XCTAssertNil(ScanReceipts.decimal(from: "¥1e4"))
	}
	
	// MARK: - 回收站
	
	func testTrashAndRestore() throws {
		let scan = makeScan(category: .office, lines: [])
		XCTAssertFalse(scan.isTrashed)
		scan.moveToTrash()
		XCTAssertTrue(scan.isTrashed)
		scan.restoreFromTrash()
		XCTAssertFalse(scan.isTrashed)
	}
	
	/// 删除父记录要连带删掉页面和识别文字，不能留下孤儿占空间。
	func testDeletingScanCascadesToPagesAndText() throws {
		let scan = makeScan(category: .office, lines: [
			("一些文字", CGRect(x: 0.1, y: 0.8, width: 0.3, height: 0.03)),
		])
		context.delete(scan)
		try context.save()
		
		XCTAssertEqual(try context.count(for: ScanCapture.fetchRequest()), 0, "页面没被连带删除")
		XCTAssertEqual(try context.count(for: ScanRecognizedItem.fetchRequest()), 0, "识别文字没被连带删除")
	}
	
	// MARK: - 搜索
	
	func testSearchMatchesRecognizedTextAndReportsPage() throws {
		let scan = makeScan(category: .office, lines: [
			("合同编号 A-2026-0815", CGRect(x: 0.1, y: 0.8, width: 0.4, height: 0.03)),
		])
		XCTAssertTrue(scan.containsText("A-2026"))
		XCTAssertTrue(scan.containsText("测试扫描件"))
		XCTAssertFalse(scan.containsText("不存在的词"))
		XCTAssertNotNil(scan.searchHit(for: "合同编号"))
	}
	
	func testLockedScanSearchDoesNotExposeOCR() throws {
		let scan = makeScan(category: .office, lines: [
			("合同编号 A-2026-0815", CGRect(x: 0.1, y: 0.8, width: 0.4, height: 0.03)),
		])
		scan.locked = true
		XCTAssertFalse(scan.containsText("测试扫描件"))
		XCTAssertNil(scan.searchHit(for: "测试扫描件"))
		XCTAssertFalse(scan.containsText("A-2026"), "锁定后不该能靠识别文字搜到")
		XCTAssertNil(scan.searchHit(for: "合同编号"), "锁定后不该露出识别摘要")
	}
	
	func testScanFromUriIgnoresTrashedAndDeleted() throws {
		let scan = makeScan(category: .office, lines: [])
		let uri = scan.objectID.uriRepresentation()
		XCTAssertNotNil(persistence.scanFromUri(uri))
		scan.moveToTrash()
		try context.save()
		XCTAssertNil(persistence.scanFromUri(uri), "回收站里的扫描件不该从 Spotlight 打开")
		context.delete(scan)
		try context.save()
		XCTAssertNil(persistence.scanFromUri(uri), "已删除对象不该再变成故障对象")
	}
	
	func testIdentityDefaultWatermarkWhenFieldUntouched() throws {
		let scan = makeScan(category: .identity, lines: [])
		XCTAssertEqual(scan.resolvedWatermark, L10n.t("仅用于办理业务", "For this application only"))
		scan.watermarkText = "签证专用"
		XCTAssertEqual(scan.resolvedWatermark, "签证专用")
	}
	
	func testA4ExportKeepsSearchableText() throws {
		let scan = makeScan(category: .office, lines: [
			("云鑫全能扫描测试文档", CGRect(x: 0.10, y: 0.88, width: 0.55, height: 0.035)),
		])
		var options = ScanExportOptions()
		options.paper = .a4
		let data = try XCTUnwrap(scan.pdfData(options: options))
		let document = try XCTUnwrap(PDFDocument(data: data))
		XCTAssertEqual(document.page(at: 0)?.bounds(for: .mediaBox).width ?? 0, ScanA4.size.width, accuracy: 1)
		XCTAssertFalse(document.findString("云鑫", withOptions: [.caseInsensitive]).isEmpty)
	}
	
	func testComposeIdentityDoesNotBakeWatermark() {
		let blank = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 400)).image { ctx in
			UIColor.white.setFill()
			ctx.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
		}
		let composed = ScanImageFX.composeIdentity(front: blank, back: blank)
		XCTAssertLessThan(inkRatio(of: composed, in: CGRect(origin: .zero, size: composed.size)), 0.05,
						  "正反面合成不该把水印烤进原图")
	}
	
	func testPdfImportCapsPageSizeAndCount() throws {
		let page = CGSize(width: 8000, height: 10000)
		let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: page))
		let data = renderer.pdfData { ctx in
			for _ in 0..<3 {
				ctx.beginPage()
				UIColor.red.setFill()
				ctx.fill(CGRect(origin: .zero, size: page))
			}
		}
		let url = FileManager.default.temporaryDirectory.appendingPathComponent("import-cap.pdf")
		try data.write(to: url)
		let imported = ScanImport.pdfImport(at: url, maxPages: 2)
		XCTAssertEqual(imported.images.count, 2)
		XCTAssertEqual(imported.droppedPages, 1)
		XCTAssertLessThanOrEqual(imported.images[0].size.width, 2400)
		XCTAssertLessThanOrEqual(imported.images[0].size.height, 2400)
		let pixels = try XCTUnwrap(imported.images[0].cgImage)
		XCTAssertLessThanOrEqual(pixels.width, 2400)
		XCTAssertLessThanOrEqual(pixels.height, 2400)
	}

	func testPDFRendererRejectsNonFiniteMediaBoxOrigin() {
		XCTAssertNil(ScanImport.image(from: NonFiniteOriginPDFPage()))
	}

	func testFileImportStreamsPdfPagesIntoCoreData() throws {
		let importDatabase = try ScanTestDatabase.makeTemporarySQLite()
		defer { importDatabase.close() }
		let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 600, height: 800))
		let data = renderer.pdfData { ctx in
			for _ in 0..<3 {
				ctx.beginPage()
				UIColor.white.setFill()
				ctx.fill(CGRect(x: 0, y: 0, width: 600, height: 800))
			}
		}
		let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
		try data.write(to: url)
		defer { try? FileManager.default.removeItem(at: url) }
		let importContext = importDatabase.persistence.container.newBackgroundContext()
		let result = ScanImport.files([url], in: importContext, maxPDFPages: 2)
		XCTAssertEqual(result.importedPages, 2)
		XCTAssertEqual(result.droppedItems, 1)
		XCTAssertNotNil(result.scanID)
	}
	
	// MARK: - 导出文件名
	
	func testTextExportUsesTxtExtension() throws {
		let scan = makeScan(category: .office, lines: [
			("第一行", CGRect(x: 0.1, y: 0.8, width: 0.3, height: 0.03)),
		])
		let url = try XCTUnwrap(scan.textDocument)
		XCTAssertEqual(url.pathExtension, "txt", "文本导出的后缀不是 txt，别的 App 打不开")
		XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("第一行"))
	}
	
	func testJpegExportProducesOneFilePerPage() throws {
		let scan = makeScan(category: .office, lines: [])
		let extra = insert(ScanCapture.self)
		extra.id = UUID()
		extra.timestamp = Date()
		extra.order = 1
		extra.createImage(fullSizedImage: pageImage())
		scan.addToCaptures(extra)
		try context.save()
		
		let urls = try scan.jpegFiles(options: ScanExportOptions())
		XCTAssertEqual(urls.count, 2, "多页导出图片时漏页了")
		XCTAssertTrue(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
		XCTAssertEqual(Set(urls.map { $0.deletingLastPathComponent() }).count, 1)
		let folder = try XCTUnwrap(urls.first?.deletingLastPathComponent())
		Scan.removeJPEGFiles(urls)
		XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
	}

	func testJpegCleanupRejectsNonExportDirectory() throws {
		let folder = FileManager.default.temporaryDirectory
			.appendingPathComponent("YunxinScanner-JPEG-Exports/not-an-export", isDirectory: true)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		let file = folder.appendingPathComponent("keep.jpg")
		try Data("keep".utf8).write(to: file)
		defer { try? FileManager.default.removeItem(at: folder) }

		Scan.removeJPEGFiles([file])
		XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
	}

	func testJpegExportRejectsPartialOutput() throws {
		let scan = makeScan(category: .office, lines: [])
		let extra = insert(ScanCapture.self)
		extra.order = 1
		scan.addToCaptures(extra)
		let original = scan.capturesArray[0].imageData
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("YunxinScanner-JPEG-Exports")
		let before = Set((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
		defer {
			let after = Set((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
			for folder in after.subtracting(before) { try? FileManager.default.removeItem(at: folder) }
		}

		XCTAssertThrowsError(try scan.jpegFiles(options: ScanExportOptions()))
		let after = Set((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
		XCTAssertEqual(after, before, "失败后必须清掉已导出的部分页面")
		XCTAssertEqual(scan.capturesArray[0].imageData, original, "导出失败不能改动原件")
	}

	func testJpegExportCleansUpAfterLaterWriteFailure() throws {
		let scan = makeScan(category: .office, lines: [])
		let page = insert(ScanCapture.self)
		page.order = 1
		page.createImage(fullSizedImage: pageImage(size: CGSize(width: 16, height: 16)))
		scan.addToCaptures(page)
		var written: [URL] = []
		defer { Scan.removeJPEGFiles(written) }

		XCTAssertThrowsError(try scan.jpegFiles(options: ScanExportOptions(), write: { data, url in
			if !written.isEmpty { throw CocoaError(.fileWriteOutOfSpace) }
			try data.write(to: url, options: .atomic)
			written.append(url)
		})) { error in
			XCTAssertEqual((error as NSError).code, CocoaError.fileWriteOutOfSpace.rawValue)
		}
		let folder = try XCTUnwrap(written.first?.deletingLastPathComponent())
		XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
		XCTAssertEqual(scan.capturesArray.count, 2)
	}

	func testFolderReplacementPreservesOldFileWhenCopyFails() throws {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		let destination = folder.appendingPathComponent("scan.pdf")
		try Data("old".utf8).write(to: destination)
		let missingSource = folder.appendingPathComponent("missing.pdf")

		XCTAssertThrowsError(try ScanFolderStore.replaceCopy(missingSource, at: destination))
		XCTAssertEqual(try Data(contentsOf: destination), Data("old".utf8))
	}


	func testFolderReplacementOverwritesAfterSuccessfulCopy() throws {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		let source = folder.appendingPathComponent("new.pdf")
		let destination = folder.appendingPathComponent("scan.pdf")
		try Data("new".utf8).write(to: source)
		try Data("old".utf8).write(to: destination)

		try ScanFolderStore.replaceCopy(source, at: destination)
		XCTAssertEqual(try Data(contentsOf: destination), Data("new".utf8))
	}
	
	// MARK: - 水印
	
	/// 水印要铺满整版，不能只在正中画一行压住证件信息。
	func testWatermarkCoversWholeImage() throws {
		let blank = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 600)).image { ctx in
			UIColor.white.setFill()
			ctx.fill(CGRect(x: 0, y: 0, width: 900, height: 600))
		}
		let stamped = try XCTUnwrap(ScanImageFX.apply(
			blank, filter: .color, maxWidth: 900, quality: 0.9,
			watermark: "仅用于办理业务", redactDigits: false, boxes: []
		))
		// 四个角落都应该被水印覆盖到
		let size = stamped.size
		let corners = [
			CGRect(x: 0, y: 0, width: size.width * 0.25, height: size.height * 0.25),
			CGRect(x: size.width * 0.75, y: 0, width: size.width * 0.25, height: size.height * 0.25),
			CGRect(x: 0, y: size.height * 0.75, width: size.width * 0.25, height: size.height * 0.25),
			CGRect(x: size.width * 0.75, y: size.height * 0.75, width: size.width * 0.25, height: size.height * 0.25),
		]
		for (index, corner) in corners.enumerated() {
			XCTAssertGreaterThan(inkRatio(of: stamped, in: corner), 0.001,
								 "第 \(index + 1) 个角落没有水印")
		}
	}
	
	// MARK: - 面容解锁门禁
	
	func testLockGateIgnoresSceneLockWhileAuthenticating() {
		ScanLockGate.resetForTests()
		XCTAssertTrue(ScanLockGate.beginUnlock(automatic: true))
		XCTAssertTrue(ScanLockGate.shouldIgnoreSceneLock)
		XCTAssertFalse(ScanLockGate.beginUnlock(automatic: true), "同一次上锁不能自动再弹")
		XCTAssertFalse(ScanLockGate.beginUnlock(automatic: false), "验证进行中不能重入")
		
		ScanLockGate.finishUnlock(success: false)
		XCTAssertFalse(ScanLockGate.shouldIgnoreSceneLock)
		XCTAssertFalse(ScanLockGate.beginUnlock(automatic: true), "用户取消后不应立刻自动再弹")
		XCTAssertTrue(ScanLockGate.beginUnlock(automatic: false), "点按钮仍可再验证")
		ScanLockGate.finishUnlock(success: false)
	}
	
	func testLockGateGracePeriodAfterSuccessAndResetOnLock() {
		ScanLockGate.resetForTests()
		XCTAssertTrue(ScanLockGate.beginUnlock(automatic: true))
		ScanLockGate.finishUnlock(success: true)
		XCTAssertTrue(ScanLockGate.shouldIgnoreSceneLock, "验证成功后收起系统框时不能立刻再上锁")
		
		ScanLockGate.markLocked()
		XCTAssertTrue(ScanLockGate.beginUnlock(automatic: true), "真正离开后再回前台应允许自动验证")
		ScanLockGate.finishUnlock(success: false)
	}

	func testLockedScanRelocksWhenLeavingForeground() {
		XCTAssertTrue(ScanDetailView.shouldRelock(phase: .inactive, isLocked: true, ignoringSceneLock: false))
		XCTAssertTrue(ScanDetailView.shouldRelock(phase: .background, isLocked: true, ignoringSceneLock: false))
		XCTAssertFalse(ScanDetailView.shouldRelock(phase: .active, isLocked: true, ignoringSceneLock: false))
		XCTAssertFalse(ScanDetailView.shouldRelock(phase: .inactive, isLocked: false, ignoringSceneLock: false))
		XCTAssertFalse(ScanDetailView.shouldRelock(phase: .inactive, isLocked: true, ignoringSceneLock: true))
	}

	func testReceiptCompletionDoesNotRevealLockedOrBackgroundScan() {
		let scan = makeScan(category: .receipt, lines: [])
		scan.merchant = "私密商家"
		XCTAssertTrue(ScanDetailView.shouldPresentReceipt(scan: scan, revealed: false, phase: .active))
		scan.locked = true
		XCTAssertFalse(ScanDetailView.shouldPresentReceipt(scan: scan, revealed: false, phase: .active))
		XCTAssertTrue(ScanDetailView.shouldPresentReceipt(scan: scan, revealed: true, phase: .active))
		XCTAssertFalse(ScanDetailView.shouldPresentReceipt(scan: scan, revealed: true, phase: .inactive))
		XCTAssertFalse(ScanDetailView.shouldPresentReceipt(scan: scan, revealed: true, phase: .background))
		scan.scanCategory = .office
		XCTAssertFalse(ScanDetailView.shouldPresentReceipt(scan: scan, revealed: true, phase: .active))
	}
	
	// MARK: - 工具
	
	/// 统计某块区域里深色像素的占比。
	private func darkPixelRatio(of image: UIImage, in rect: CGRect) -> Double {
		guard let cgImage = image.cgImage else { return 0 }
		let scale = CGFloat(cgImage.width) / image.size.width
		let pixelRect = CGRect(
			x: rect.minX * scale, y: rect.minY * scale,
			width: rect.width * scale, height: rect.height * scale
		).integral
		guard let crop = cgImage.cropping(to: pixelRect) else { return 0 }
		
		let width = crop.width, height = crop.height
		var buffer = [UInt8](repeating: 0, count: width * height)
		guard let ctx = CGContext(
			data: &buffer, width: width, height: height,
			bitsPerComponent: 8, bytesPerRow: width,
			space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
		) else { return 0 }
		ctx.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
		
		let dark = buffer.reduce(into: 0) { $0 += $1 < 100 ? 1 : 0 }
		return Double(dark) / Double(max(buffer.count, 1))
	}
	
	/// 统计非纯白像素占比，用来判断水印这种浅色内容有没有落上去。
	private func inkRatio(of image: UIImage, in rect: CGRect) -> Double {
		guard let cgImage = image.cgImage else { return 0 }
		let scale = CGFloat(cgImage.width) / image.size.width
		let pixelRect = CGRect(x: rect.minX * scale, y: rect.minY * scale,
							   width: rect.width * scale, height: rect.height * scale).integral
		guard let crop = cgImage.cropping(to: pixelRect) else { return 0 }
		let width = crop.width, height = crop.height
		var buffer = [UInt8](repeating: 0, count: width * height)
		guard let ctx = CGContext(
			data: &buffer, width: width, height: height,
			bitsPerComponent: 8, bytesPerRow: width,
			space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
		) else { return 0 }
		ctx.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
		let inked = buffer.reduce(into: 0) { $0 += $1 < 246 ? 1 : 0 }
		return Double(inked) / Double(max(buffer.count, 1))
	}
}
