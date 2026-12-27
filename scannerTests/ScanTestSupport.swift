import CoreData
import XCTest
import UIKit
@testable import scanner

struct ScanTestFixture {
	let context: NSManagedObjectContext

	private func insert<T: NSManagedObject>(_ type: T.Type) -> T {
		let name = String(describing: type)
		let entity = context.persistentStoreCoordinator!.managedObjectModel.entitiesByName[name]!
		return NSManagedObject(entity: entity, insertInto: context) as! T
	}

	func makeScan(pageCount: Int = 2, locked: Bool = false) throws -> Scan {
		let scan = insert(Scan.self)
		scan.createDefaults()
		scan.locked = locked
		let format = UIGraphicsImageRendererFormat()
		format.scale = 1
		let image = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32), format: format).image { renderer in
			UIColor.white.setFill()
			renderer.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
		}
		guard let imageData = image.pngData() else { throw CocoaError(.fileWriteUnknown) }
		for page in 0..<pageCount {
			let capture = insert(ScanCapture.self)
			capture.id = UUID()
			capture.order = Int32(page)
			capture.timestamp = Date(timeIntervalSince1970: TimeInterval(page))
			capture.imageData = imageData
			scan.addToCaptures(capture)
		}
		try context.save()
		return scan
	}

	func setLines(_ lines: [(String, CGRect)], on capture: ScanCapture) throws {
		for (order, line) in lines.enumerated() {
			let item = insert(ScanRecognizedItem.self)
			item.id = UUID()
			item.order = Int32(order)
			item.transcript = line.0
			item.boxX = Double(line.1.minX)
			item.boxY = Double(line.1.minY)
			item.boxWidth = Double(line.1.width)
			item.boxHeight = Double(line.1.height)
			capture.addToRecognizedItems(item)
		}
		capture.ocrRevision = capture.imageRevision
		try context.save()
	}
}

struct ScanTemporarySQLite {
	let persistence: PersistenceController
	let directoryURL: URL
	let storeURL: URL

	func closeCoordinator() {
		let coordinator = persistence.container.persistentStoreCoordinator
		for store in coordinator.persistentStores { try? coordinator.remove(store) }
	}

	func close() {
		closeCoordinator()
		try? FileManager.default.removeItem(at: directoryURL)
	}

	func reopen() -> PersistenceController {
		closeCoordinator()
		return PersistenceController(inMemory: false, storeURL: storeURL, cloudKitEnabled: false)
	}
}

enum ScanTestDatabase {
	static func makeTemporarySQLite() throws -> ScanTemporarySQLite {
		let directory = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-test-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
		let url = directory.appendingPathComponent("scanner.sqlite")
		let persistence = PersistenceController(inMemory: false, storeURL: url, cloudKitEnabled: false)
		guard persistence.loadError == nil, persistence.localStoreState == .durable,
			let store = persistence.container.persistentStoreCoordinator.persistentStores.first,
			store.url?.standardizedFileURL == url.standardizedFileURL else {
			for store in persistence.container.persistentStoreCoordinator.persistentStores {
				try? persistence.container.persistentStoreCoordinator.remove(store)
			}
			try? FileManager.default.removeItem(at: directory)
			throw CocoaError(.fileReadUnknown)
		}
		return ScanTemporarySQLite(persistence: persistence, directoryURL: directory, storeURL: url)
	}

	static func makePersistentController(for testCase: XCTestCase) throws -> PersistenceController {
		let database = try makeTemporarySQLite()
		testCase.addTeardownBlock { database.close() }
		return database.persistence
	}
}

final class ScanFolderSaveTests: XCTestCase {
	private func makeFiles(_ count: Int = 1) throws -> (URL, [URL]) {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
		let folder = root.appendingPathComponent("output", isDirectory: true)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		addTeardownBlock { try FileManager.default.removeItem(at: root) }
		return (folder, try (0..<count).map { index in
			let url = root.appendingPathComponent("\(index).jpg")
			try Data("page \(index)".utf8).write(to: url)
			return url
		})
	}

	func testLateFileIsNeverOverwrittenByStaging() throws {
		let (folder, files) = try makeFiles()
		let destination = folder.appendingPathComponent("0.jpg")
		let other = Data("other".utf8)
		XCTAssertThrowsError(try ScanFolderStore.replaceCopy(files[0], at: destination, replacingExisting: false, copy: { source, staging in
			try FileManager.default.copyItem(at: source, to: staging)
			try other.write(to: destination)
		}))
		XCTAssertEqual(try Data(contentsOf: destination), other)
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["0.jpg"])
	}

	func testFolderSaveRefusesDirectoriesAndSymbolicLinks() throws {
		let (folder, files) = try makeFiles()
		let directory = folder.appendingPathComponent("directory")
		let link = folder.appendingPathComponent("link")
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
		try FileManager.default.createSymbolicLink(at: link, withDestinationURL: files[0])
		XCTAssertThrowsError(try ScanFolderStore.replaceCopy(files[0], at: directory))
		XCTAssertThrowsError(try ScanFolderStore.replaceCopy(files[0], at: link))
		XCTAssertTrue(try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
		XCTAssertTrue(try link.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
	}

	func testChangedSourceDoesNotReplaceExistingFile() throws {
		let (folder, files) = try makeFiles()
		let destination = folder.appendingPathComponent("0.jpg")
		try Data("old".utf8).write(to: destination)
		XCTAssertThrowsError(try ScanFolderStore.replaceCopy(files[0], at: destination, copy: { source, staging in
			try FileManager.default.copyItem(at: source, to: staging)
			try Data("edited".utf8).write(to: source, options: .atomic)
		}))
		XCTAssertEqual(try Data(contentsOf: destination), Data("old".utf8))
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["0.jpg"])
	}

	func testConfirmationRejectsSameLengthEditWithRestoredDate() async throws {
		let (folder, files) = try makeFiles()
		let target = folder.appendingPathComponent("0.jpg")
		let attributes: [FileAttributeKey: Any] = [.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)]
		try Data("old".utf8).write(to: target)
		try FileManager.default.setAttributes(attributes, ofItemAtPath: target.path)
		let plan = try ScanFolderStore.SavePlan(folder: folder, files: files)
		try await Task.sleep(nanoseconds: 25_000_000)
		let handle = try FileHandle(forWritingTo: target)
		try handle.write(contentsOf: Data("new".utf8))
		try handle.close()
		try FileManager.default.setAttributes(attributes, ofItemAtPath: target.path)
		let failed = try await plan.saveInAccessibleFolder(replacingExisting: true) { _ in true }
		XCTAssertEqual(failed, files)
		XCTAssertEqual(try Data(contentsOf: target), Data("new".utf8))
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["0.jpg"])
	}

	func testEqualLengthCorruptStagingCannotReplaceFile() throws {
		let (folder, files) = try makeFiles()
		let target = folder.appendingPathComponent("0.jpg")
		try Data("old".utf8).write(to: target)
		XCTAssertThrowsError(try ScanFolderStore.replaceCopy(files[0], at: target, copy: { _, staging in
			try Data("broken".utf8).write(to: staging)
		}))
		XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8))
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["0.jpg"])
	}

	func testStagingChangedBeforeSwapKeepsOriginalFile() throws {
		let (folder, files) = try makeFiles()
		let target = folder.appendingPathComponent("0.jpg")
		try Data("old".utf8).write(to: target)
		var temporary: URL?
		XCTAssertThrowsError(try ScanFolderStore.replaceCopy(files[0], at: target, beforeSwap: {
			try Data("broken".utf8).write(to: XCTUnwrap(temporary), options: .atomic)
		}, copy: { source, staging in
			try FileManager.default.copyItem(at: source, to: staging)
			temporary = staging
		}))
		XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8))
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["0.jpg"])
	}

	func testUncoordinatedWriteAtSwapPreservesBothFiles() throws {
		let (folder, files) = try makeFiles()
		let target = folder.appendingPathComponent("0.jpg")
		let attributes: [FileAttributeKey: Any] = [.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)]
		try Data("old".utf8).write(to: target)
		try FileManager.default.setAttributes(attributes, ofItemAtPath: target.path)
		XCTAssertThrowsError(try ScanFolderStore.replaceCopy(files[0], at: target, beforeSwap: {
			let handle = try FileHandle(forWritingTo: target)
			try handle.write(contentsOf: Data("new".utf8))
			try handle.close()
			try FileManager.default.setAttributes(attributes, ofItemAtPath: target.path)
		}))
		let entries = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
		XCTAssertEqual(entries.count, 2)
		XCTAssertEqual(try Data(contentsOf: target), Data("new".utf8))
		let conflict = try XCTUnwrap(entries.first { $0.lastPathComponent.hasPrefix("Conflict-") })
		XCTAssertEqual(try Data(contentsOf: conflict), Data("page 0".utf8))
	}

	func testFailedExchangeDoesNotDiscardMovedFile() throws {
		let (folder, files) = try makeFiles()
		let target = folder.appendingPathComponent("0.jpg")
		let moved = folder.appendingPathComponent("moved.jpg")
		try Data("old".utf8).write(to: target)
		XCTAssertThrowsError(try ScanFolderStore.replaceCopy(files[0], at: target, beforeSwap: {
			try FileManager.default.moveItem(at: target, to: moved)
		}))
		XCTAssertEqual(try Data(contentsOf: moved), Data("old".utf8))
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["moved.jpg"])
	}

	@MainActor
	func testQuickLookReleasesOnlyAbandonedConsumers() async {
		let cancelled = expectation(description: "abandoned preview")
		var session: ScanExportQuickLookSession? = ScanExportQuickLookSession(urls: []) { XCTFail() }
		session?.finish()
		session = ScanExportQuickLookSession(urls: []) { cancelled.fulfill() }
		await Task.yield()
		XCTAssertNotNil(session)
		session = nil
		await fulfillment(of: [cancelled], timeout: 2)
	}

	@MainActor
	func testBatchChecksEachPageBeforeCopyAndCommitAndSkipsConflicts() async throws {
		let (folder, files) = try makeFiles(100)
		let conflict = folder.appendingPathComponent("50.jpg")
		try FileManager.default.createDirectory(at: conflict, withIntermediateDirectories: false)
		let plan = try ScanFolderStore.SavePlan(folder: folder, files: files)
		var checks = [Int]()
		var progress = [Int]()
		let failed = try await plan.saveInAccessibleFolder(replacingExisting: false, progress: { progress.append($0) }) { index in
			checks.append(index)
			return true
		}
		XCTAssertEqual(progress, Array(1...99))
		XCTAssertEqual(checks, files.indices.flatMap { [$0, $0] })
		XCTAssertEqual(failed, [files[50]])
		XCTAssertTrue(try conflict.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 100)
	}

	func testConfirmationOnlyReplacesUnchangedPreflightFiles() async throws {
		let (folder, files) = try makeFiles(3)
		let destinations = files.map { folder.appendingPathComponent($0.lastPathComponent) }
		for destination in destinations.prefix(2) { try Data("old".utf8).write(to: destination) }
		let plan = try ScanFolderStore.SavePlan(folder: folder, files: files)
		XCTAssertTrue(plan.needsConfirmation)
		for destination in destinations.suffix(2) { try Data("other".utf8).write(to: destination, options: .atomic) }
		let failed = try await plan.saveInAccessibleFolder(replacingExisting: true) { _ in true }
		XCTAssertEqual(failed, Array(files.suffix(2)))
		XCTAssertEqual(try Data(contentsOf: destinations[0]), Data("page 0".utf8))
		for destination in destinations.suffix(2) { XCTAssertEqual(try Data(contentsOf: destination), Data("other".utf8)) }
	}

	@MainActor
	func testRevocationDuringCopyStopsBatchAndCleansStaging() async throws {
		let (folder, files) = try makeFiles(3)
		let plan = try ScanFolderStore.SavePlan(folder: folder, files: files)
		var checks = [Int]()
		let failed = try await plan.saveInAccessibleFolder(replacingExisting: false) { index in
			checks.append(index)
			return checks.count < 4
		}
		XCTAssertEqual(checks, [0, 0, 1, 1])
		XCTAssertEqual(failed, Array(files.suffix(2)))
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["0.jpg"])
	}

	@MainActor
	func testCancellationReportsLastConfirmedWrite() async throws {
		let (folder, files) = try makeFiles(3)
		let plan = try ScanFolderStore.SavePlan(folder: folder, files: files)
		var completed = 0
		let task = Task {
			try await plan.saveInAccessibleFolder(replacingExisting: false, progress: { count in
				completed = count
				withUnsafeCurrentTask { $0?.cancel() }
			}) { _ in true }
		}
		do {
			_ = try await task.value
			XCTFail()
		} catch is CancellationError {}
		XCTAssertEqual(completed, 1)
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["0.jpg"])
	}

	@MainActor
	func testCancellationDuringStagingPreservesExistingFile() async throws {
		let (folder, files) = try makeFiles()
		let destination = folder.appendingPathComponent("0.jpg")
		try Data("old".utf8).write(to: destination)
		let plan = try ScanFolderStore.SavePlan(folder: folder, files: files)
		let task = Task {
			var checks = 0
			return try await plan.saveInAccessibleFolder(replacingExisting: true) { _ in
				checks += 1
				if checks == 2 { withUnsafeCurrentTask { $0?.cancel() } }
				return true
			}
		}
		do {
			_ = try await task.value
			XCTFail()
		} catch is CancellationError {}
		XCTAssertEqual(try Data(contentsOf: destination), Data("old".utf8))
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["0.jpg"])
	}
}
