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
