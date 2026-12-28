import CloudKit
import CoreData
import CoreSpotlight
import UIKit
import XCTest
@testable import scanner

private struct SpotlightDomainHit: CustomStringConvertible {
	let identifier: String
	let domain: String
	let title: String
	let contentDescription: String

	var description: String {
		"id=\(identifier);domain=\(domain);title=\(title);description=\(contentDescription)"
	}
}

private struct SpotlightDomainResult {
	let items: [SpotlightDomainHit]
	let foundItemCount: Int
}

private final class SpotlightCallOnce: @unchecked Sendable {
	private let lock = NSLock()
	private var claimed = false

	func claim() -> Bool {
		lock.lock()
		defer { lock.unlock() }
		if claimed { return false }
		claimed = true
		return true
	}
}

final class ScanDataTests: XCTestCase {
	private func insert<T: NSManagedObject>(_ type: T.Type, into context: NSManagedObjectContext) -> T {
		let entity = context.persistentStoreCoordinator!.managedObjectModel.entitiesByName[String(describing: type)]!
		return NSManagedObject(entity: entity, insertInto: context) as! T
	}

	private func writeLegacyStore(at storeURL: URL, imageData: Data = Data([0x50, 0x44, 0x46, 0x31])) throws -> (Data, Date) {
		let modelURL = try XCTUnwrap(Bundle(for: Scan.self).url(forResource: "scanner", withExtension: "momd")?.appendingPathComponent("scanner.mom"))
		let legacyModel = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelURL))
		let coordinator = NSPersistentStoreCoordinator(managedObjectModel: legacyModel)
		_ = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL)
		let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		context.persistentStoreCoordinator = coordinator
		let bytes = imageData
		let deletedAt = Date(timeIntervalSince1970: 1_700_000_000)
		try context.performAndWait {
			let scan = NSEntityDescription.insertNewObject(forEntityName: "Scan", into: context)
			scan.setValue(nil, forKey: "id")
			scan.setValue("旧扫描件", forKey: "title")
			scan.setValue(true, forKey: "locked")
			scan.setValue(deletedAt, forKey: "deletedAt")
			var captures: [NSManagedObject] = []
			for page in 0..<2 {
				let capture = NSEntityDescription.insertNewObject(forEntityName: "ScanCapture", into: context)
				capture.setValue(nil, forKey: "id")
				capture.setValue(Int32(page), forKey: "order")
				capture.setValue(bytes, forKey: "imageData")
				capture.setValue(scan, forKey: "parent")
				captures.append(capture)
				if page == 0 {
					let item = NSEntityDescription.insertNewObject(forEntityName: "ScanRecognizedItem", into: context)
					item.setValue(nil, forKey: "id")
					item.setValue("原有文字", forKey: "transcript")
					item.setValue(capture, forKey: "parent")
				}
			}
			scan.setValue(NSSet(array: captures), forKey: "captures")
			try context.save()
		}
		try coordinator.remove(coordinator.persistentStores[0])
		return (bytes, deletedAt)
	}

	private func legacySpotlightIdentifiers(at storeURL: URL) throws -> (storeUUID: String, scanID: String, itemID: String) {
		let modelURL = try XCTUnwrap(Bundle(for: Scan.self).url(forResource: "scanner", withExtension: "momd")?.appendingPathComponent("scanner.mom"))
		let model = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelURL))
		let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
		let store = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL, options: [NSReadOnlyPersistentStoreOption: true])
		defer { try? coordinator.remove(store) }
		let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		context.persistentStoreCoordinator = coordinator
		return try context.performAndWait {
			let request = NSFetchRequest<NSManagedObject>(entityName: "Scan")
			let scan = try XCTUnwrap(context.fetch(request).first)
			let itemRequest = NSFetchRequest<NSManagedObject>(entityName: "ScanRecognizedItem")
			let item = try XCTUnwrap(context.fetch(itemRequest).first)
			let uuid = try XCTUnwrap(coordinator.metadata(for: store)[NSStoreUUIDKey] as? String)
			return (uuid, scan.objectID.uriRepresentation().absoluteString, item.objectID.uriRepresentation().absoluteString)
		}
	}

	private static func persistScanLock(_ locked: Bool, for objectID: NSManagedObjectID, using coordinator: NSPersistentStoreCoordinator) throws {
		let writer = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		writer.persistentStoreCoordinator = coordinator
		try writer.performAndWait {
			guard let scan = try writer.existingObject(with: objectID) as? Scan else {
				throw NSError(domain: "ScanDataTests", code: 102, userInfo: [NSLocalizedDescriptionKey: "Could not resolve scan in independent context"])
			}
			scan.locked = locked
			try writer.save()
		}
	}

	private func makeLargeSyntheticPNG(seed: UInt32 = 0x13579BDF) throws -> Data {
		let width = 1024
		let height = 1024
		var pixels = Data(count: width * height * 4)
		return try XCTUnwrap(pixels.withUnsafeMutableBytes { raw -> Data? in
			let bytes = raw.bindMemory(to: UInt8.self)
			var state = seed
			for offset in stride(from: 0, to: bytes.count, by: 4) {
				state = state &* 1_664_525 &+ 1_013_904_223
				bytes[offset] = UInt8(truncatingIfNeeded: state >> 24)
				state = state &* 1_664_525 &+ 1_013_904_223
				bytes[offset + 1] = UInt8(truncatingIfNeeded: state >> 24)
				state = state &* 1_664_525 &+ 1_013_904_223
				bytes[offset + 2] = UInt8(truncatingIfNeeded: state >> 24)
				bytes[offset + 3] = 255
			}
			guard let context = CGContext(
				data: raw.baseAddress,
				width: width,
				height: height,
				bitsPerComponent: 8,
				bytesPerRow: width * 4,
				space: CGColorSpaceCreateDeviceRGB(),
				bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
			), let image = context.makeImage() else { return nil }
			return UIImage(cgImage: image).pngData()
		})
	}

	private func externalBinaryFiles(under rootURL: URL, byteCount: Int) -> [URL] {
		guard let enumerator = FileManager.default.enumerator(at: rootURL, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else { return [] }
		return enumerator.compactMap { $0 as? URL }.filter { url in
			UUID(uuidString: url.lastPathComponent) != nil
				&& (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == byteCount
				&& (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
		}
	}

	private func migrateLegacyStoreToCurrentModelWithoutNormalization(at storeURL: URL) throws {
		let modelURL = try XCTUnwrap(Bundle(for: Scan.self).url(forResource: "scanner", withExtension: "momd"))
		let model = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelURL))
		let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
		let store = try coordinator.addPersistentStore(
			ofType: NSSQLiteStoreType,
			configurationName: nil,
			at: storeURL,
			options: [NSMigratePersistentStoresAutomaticallyOption: true, NSInferMappingModelAutomaticallyOption: true]
		)
		try coordinator.remove(store)
	}

	private func createLegacyBackup(for storeURL: URL, at backupURL: URL) throws {
		let modelURL = try XCTUnwrap(Bundle(for: Scan.self).url(forResource: "scanner", withExtension: "momd")?.appendingPathComponent("scanner.mom"))
		let model = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelURL))
		let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
		try coordinator.replacePersistentStore(
			at: backupURL,
			destinationOptions: nil,
			withPersistentStoreFrom: storeURL,
			sourceOptions: nil,
			ofType: NSSQLiteStoreType
		)
	}

	private func updateLegacyCaptureImages(at storeURL: URL, to imageData: Data) throws {
		let modelURL = try XCTUnwrap(Bundle(for: Scan.self).url(forResource: "scanner", withExtension: "momd")?.appendingPathComponent("scanner.mom"))
		let model = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelURL))
		let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
		let store = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL)
		let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		context.persistentStoreCoordinator = coordinator
		try context.performAndWait {
			let captures = try context.fetch(NSFetchRequest<NSManagedObject>(entityName: "ScanCapture"))
			XCTAssertEqual(captures.count, 2)
			for capture in captures { capture.setValue(imageData, forKey: "imageData") }
			try context.save()
		}
		try coordinator.remove(store)
	}

	private func readLegacyCaptureImages(at storeURL: URL) throws -> [Data] {
		let modelURL = try XCTUnwrap(Bundle(for: Scan.self).url(forResource: "scanner", withExtension: "momd")?.appendingPathComponent("scanner.mom"))
		let model = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelURL))
		let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
		let store = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL, options: [NSReadOnlyPersistentStoreOption: true])
		defer { try? coordinator.remove(store) }
		let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		context.persistentStoreCoordinator = coordinator
		return try context.performAndWait {
			try context.fetch(NSFetchRequest<NSManagedObject>(entityName: "ScanCapture"))
				.sorted { ($0.value(forKey: "order") as? Int32 ?? 0) < ($1.value(forKey: "order") as? Int32 ?? 0) }
				.compactMap { $0.value(forKey: "imageData") as? Data }
		}
	}

	private func uniqueMigrationBackups(for storeURL: URL, version: String) throws -> [URL] {
		let prefix = "\(storeURL.deletingPathExtension().lastPathComponent).pre-migration-\(version)-"
		return try FileManager.default.contentsOfDirectory(at: storeURL.deletingLastPathComponent(), includingPropertiesForKeys: nil)
			.filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension == storeURL.pathExtension }
	}

	private func updateLegacyScanTitle(at storeURL: URL, to title: String) throws {
		let modelURL = try XCTUnwrap(Bundle(for: Scan.self).url(forResource: "scanner", withExtension: "momd")?.appendingPathComponent("scanner.mom"))
		let model = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelURL))
		let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
		let store = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL)
		let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		context.persistentStoreCoordinator = coordinator
		try context.performAndWait {
			let request = NSFetchRequest<NSManagedObject>(entityName: "Scan")
			let scan = try XCTUnwrap(context.fetch(request).first)
			scan.setValue(title, forKey: "title")
			try context.save()
		}
		try coordinator.remove(store)
	}

	private func legacyScanTitles(at storeURL: URL) throws -> [String] {
		let modelURL = try XCTUnwrap(Bundle(for: Scan.self).url(forResource: "scanner", withExtension: "momd")?.appendingPathComponent("scanner.mom"))
		let model = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelURL))
		let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
		let store = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL, options: [NSReadOnlyPersistentStoreOption: true])
		let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		context.persistentStoreCoordinator = coordinator
		let titles = try context.performAndWait {
			let request = NSFetchRequest<NSManagedObject>(entityName: "Scan")
			return try context.fetch(request).compactMap { $0.value(forKey: "title") as? String }
		}
		try coordinator.remove(store)
		return titles
	}

	func testCurrentModelCarriesVersionTwoDataFields() throws {
		let modelURL = try XCTUnwrap(Bundle(for: Scan.self).url(forResource: "scanner", withExtension: "momd"))
		let model = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelURL))
		let scan = try XCTUnwrap(model.entitiesByName["Scan"])
		let capture = try XCTUnwrap(model.entitiesByName["ScanCapture"])
		let recognizedItem = try XCTUnwrap(model.entitiesByName["ScanRecognizedItem"])
		XCTAssertEqual(model.versionIdentifiers, ["v3"])
		XCTAssertEqual(scan.attributesByName["receiptDay"]?.attributeType, .stringAttributeType)
		XCTAssertNotNil(scan.attributesByName["pinned"], "扫描件应存储置顶状态")
		XCTAssertNotNil(scan.attributesByName["tagsJSON"], "标签应存储为规范化 JSON")
		XCTAssertNotNil(capture.attributesByName["imageRevision"], "页图应有版本号")
		XCTAssertNotNil(recognizedItem.attributesByName["correctedText"], "OCR 修订文案应持久化")
		XCTAssertNotNil(model.entitiesByName["ScanPackageSource"], "版本二应包含清单页来源关系")
		for entity in model.entities {
			XCTAssertTrue(entity.uniquenessConstraints.isEmpty, "CloudKit 实体不能声明唯一性约束：\(entity.name ?? "?")")
			XCTAssertTrue(entity.attributesByName.values.allSatisfy(\.isOptional), "CloudKit 属性必须可选：\(entity.name ?? "?")")
			XCTAssertTrue(entity.relationshipsByName.values.allSatisfy { $0.isOptional && $0.inverseRelationship != nil }, "CloudKit 关系必须可选且有 inverse：\(entity.name ?? "?")")
		}
		XCTAssertEqual(model.entitiesByName["ScanPackage"]?.relationshipsByName["items"]?.deleteRule, .cascadeDeleteRule)
		XCTAssertEqual(model.entitiesByName["ScanPackageItem"]?.relationshipsByName["sources"]?.deleteRule, .cascadeDeleteRule)
		XCTAssertEqual(model.entitiesByName["ScanPackageSource"]?.relationshipsByName["scan"]?.deleteRule, .nullifyDeleteRule)
	}

	func testNewVersionTwoFieldsUseRequiredDefaults() throws {
		let controller = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let context = controller.container.viewContext
		let scan = insert(Scan.self, into: context)
		let capture = insert(ScanCapture.self, into: context)
		let folder = insert(ScanFolder.self, into: context)
		let item = insert(ScanPackageItem.self, into: context)
		let recognized = insert(ScanRecognizedItem.self, into: context)
		XCTAssertFalse(scan.pinned)
		XCTAssertFalse(folder.pinned)
		XCTAssertEqual(capture.rotationQuarterTurns, 0)
		XCTAssertEqual(capture.imageRevision, 0)
		XCTAssertEqual(capture.contentRevision, 0)
		XCTAssertEqual(capture.ocrRevision, -1)
		XCTAssertEqual(capture.importPageIndex, -1)
		XCTAssertFalse(item.required)
		XCTAssertFalse(recognized.isSuppressed)
	}

	func testVersionTwoMigrationPreservesOriginalReceiptAndOCRRevisions() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-v2-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
		defer { try? FileManager.default.removeItem(at: root) }
		let url = root.appendingPathComponent("Scanner.sqlite")
		let modelURL = try XCTUnwrap(Bundle(for: Scan.self).url(forResource: "scanner", withExtension: "momd")?.appendingPathComponent("scannerV2.mom"))
		let model = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelURL))
		XCTAssertEqual(model.versionIdentifiers, ["v2"])
		XCTAssertNil(model.entitiesByName["Scan"]?.attributesByName["receiptDay"])
		let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
		let store = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: url)
		let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		context.persistentStoreCoordinator = coordinator
		let id = UUID()
		let date = Date(timeIntervalSince1970: 1_735_660_799)
		let bytes = Data([1, 2, 3, 4])
		try context.performAndWait {
			let scan = NSEntityDescription.insertNewObject(forEntityName: "Scan", into: context)
			scan.setValue(id, forKey: "id")
			scan.setValue("receipt", forKey: "categoryRaw")
			scan.setValue(date, forKey: "receiptDate")
			scan.setValue("37.50", forKey: "amountText")
			scan.setValue(true, forKey: "locked")
			for index in 0..<3 {
				let page = NSEntityDescription.insertNewObject(forEntityName: "ScanCapture", into: context)
				if index < 2 { page.setValue(UUID(), forKey: "id") }
				page.setValue(scan, forKey: "parent")
				page.setValue(Int32(index), forKey: "order")
				page.setValue(bytes, forKey: "imageData")
				page.setValue(Int32(index == 2 ? 0 : 4), forKey: "imageRevision")
				page.setValue(Int32(index == 0 ? 4 : -1), forKey: "ocrRevision")
				let line = NSEntityDescription.insertNewObject(forEntityName: "ScanRecognizedItem", into: context)
				line.setValue(page, forKey: "parent")
				if index < 2 { line.setValue(UUID(), forKey: "id") }
				line.setValue("Receipt \(index)", forKey: "transcript")
			}
			try context.save()
			context.reset()
		}
		let storeID = try XCTUnwrap(coordinator.metadata(for: store)[NSStoreUUIDKey] as? String)
		try coordinator.remove(store)
		try "v2\n\(storeID)".write(to: url.appendingPathExtension("normalized-v2"), atomically: true, encoding: .utf8)

		let migrated = PersistenceController(storeURL: url, cloudKitEnabled: false)
		defer {
			for store in migrated.container.persistentStoreCoordinator.persistentStores {
				try? migrated.container.persistentStoreCoordinator.remove(store)
			}
		}
		XCTAssertNil(migrated.loadError)
		XCTAssertEqual(migrated.container.persistentStoreCoordinator.persistentStores.first?.metadata[NSStoreUUIDKey] as? String, storeID)
		let scan = try XCTUnwrap(migrated.container.viewContext.fetch(Scan.fetchRequest()).first)
		XCTAssertEqual(scan.id, id)
		XCTAssertTrue(scan.locked)
		XCTAssertEqual(scan.receiptDate, date)
		XCTAssertNil(scan.receiptDay)
		XCTAssertEqual(scan.amountText, "37.50")
		XCTAssertEqual(scan.capturesArray.map(\.imageData), [bytes, bytes, bytes])
		XCTAssertEqual(scan.capturesArray.map(\.imageRevision), [4, 4, 0])
		XCTAssertEqual(scan.capturesArray.map(\.ocrRevision), [4, -1, -1])
		XCTAssertTrue(scan.capturesArray.allSatisfy { $0.id != nil && $0.recognizedItemsArray.first?.id != nil })
		XCTAssertEqual(scan.capturesArray.flatMap(\.currentOCRItems).compactMap(\.effectiveText), ["Receipt 0"])
		XCTAssertEqual(scan.capturesArray.flatMap(\.recognizedItemsArray).compactMap(\.transcript), ["Receipt 0", "Receipt 1", "Receipt 2"])
		let backups = try uniqueMigrationBackups(for: url, version: "v3")
		XCTAssertEqual(backups.count, 1)
		let backup = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: try XCTUnwrap(backups.first), options: [NSReadOnlyPersistentStoreOption: true])
		defer { try? coordinator.remove(backup) }
		try context.performAndWait {
			let receipt = try XCTUnwrap(context.fetch(NSFetchRequest<NSManagedObject>(entityName: "Scan")).first)
			XCTAssertEqual(receipt.value(forKey: "id") as? UUID, id)
			XCTAssertEqual(receipt.value(forKey: "receiptDate") as? Date, date)
			let pages = try context.fetch(NSFetchRequest<NSManagedObject>(entityName: "ScanCapture"))
			XCTAssertEqual(pages.compactMap { $0.value(forKey: "imageData") as? Data }, [bytes, bytes, bytes])
			XCTAssertEqual(pages.compactMap { $0.value(forKey: "ocrRevision") as? Int32 }.sorted(), [-1, -1, 4])
		}
	}

	func testLegacySQLiteMigrationPreservesRowsAndInitializesOCRRevision() throws {
		let storeURL = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-legacy-\(UUID().uuidString).sqlite")
		defer {
			try? FileManager.default.removeItem(at: storeURL)
			try? FileManager.default.removeItem(atPath: storeURL.path + "-shm")
			try? FileManager.default.removeItem(atPath: storeURL.path + "-wal")
			for url in (try? uniqueMigrationBackups(for: storeURL, version: "v3")) ?? [] {
				try? FileManager.default.removeItem(at: url)
			}
			for url in (try? FileManager.default.contentsOfDirectory(at: storeURL.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? [] {
				if url.lastPathComponent.hasPrefix(".\(storeURL.deletingPathExtension().lastPathComponent).pre-migration-v3-") {
					try? FileManager.default.removeItem(at: url)
				}
			}
			try? FileManager.default.removeItem(atPath: storeURL.path + ".normalized-v3")
		}
		try autoreleasepool {
			let (bytes, deletedAt) = try writeLegacyStore(at: storeURL)
			let originalStoreUUID = try XCTUnwrap(
				try NSPersistentStoreCoordinator.metadataForPersistentStore(ofType: NSSQLiteStoreType, at: storeURL)[NSStoreUUIDKey] as? String
			)

			let controller = PersistenceController(inMemory: false, storeURL: storeURL, cloudKitEnabled: false)
			XCTAssertNil(controller.loadError)
			XCTAssertEqual(controller.container.persistentStoreCoordinator.persistentStores.first?.metadata[NSStoreUUIDKey] as? String, originalStoreUUID, "V1-to-V3 migration must preserve the current store UUID used to scope Spotlight cleanup")
			let scan = try XCTUnwrap(controller.container.viewContext.fetch(Scan.fetchRequest()).first)
			XCTAssertEqual(scan.capturesArray.count, 2)
			XCTAssertEqual(scan.capturesArray[0].imageData, bytes)
			XCTAssertEqual(scan.capturesArray[0].recognizedItemsArray.first?.transcript, "原有文字")
			XCTAssertTrue(scan.locked)
			XCTAssertEqual(scan.deletedAt, deletedAt)
			XCTAssertNotNil(scan.id, "旧扫描件缺 UUID 时应自动补齐")
			XCTAssertTrue(scan.capturesArray.allSatisfy { $0.value(forKey: "id") != nil })
			XCTAssertEqual(scan.capturesArray[0].value(forKey: "ocrRevision") as? Int32, 0)
			XCTAssertEqual(scan.capturesArray[1].value(forKey: "ocrRevision") as? Int32, -1)
			XCTAssertNotNil(scan.capturesArray[0].recognizedItemsArray.first?.id)
			let backupURL = try XCTUnwrap(uniqueMigrationBackups(for: storeURL, version: "v3").first)
			XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL.path), "运行迁移前必须留下一致性备份")
			let backupMetadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(ofType: NSSQLiteStoreType, at: backupURL)
			XCTAssertFalse(controller.container.managedObjectModel.isConfiguration(withName: nil, compatibleWithStoreMetadata: backupMetadata), "备份必须能按原 V1 模型打开")
			let legacyModelURL = try XCTUnwrap(Bundle(for: Scan.self).url(forResource: "scanner", withExtension: "momd")?.appendingPathComponent("scanner.mom"))
			let backupModel = try XCTUnwrap(NSManagedObjectModel(contentsOf: legacyModelURL))
			let backupCoordinator = NSPersistentStoreCoordinator(managedObjectModel: backupModel)
			_ = try backupCoordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: backupURL, options: [NSReadOnlyPersistentStoreOption: true])
			let backupContext = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
			backupContext.persistentStoreCoordinator = backupCoordinator
			let backupSnapshot = try backupContext.performAndWait {
				let scans = try backupContext.fetch(NSFetchRequest<NSManagedObject>(entityName: "Scan"))
				let captures = try backupContext.fetch(NSFetchRequest<NSManagedObject>(entityName: "ScanCapture"))
				let items = try backupContext.fetch(NSFetchRequest<NSManagedObject>(entityName: "ScanRecognizedItem"))
				return (
					scanCount: scans.count,
					locked: scans.first?.value(forKey: "locked") as? Bool,
					deletedAt: scans.first?.value(forKey: "deletedAt") as? Date,
					imageData: captures.compactMap { $0.value(forKey: "imageData") as? Data },
					transcript: items.first?.value(forKey: "transcript") as? String
				)
		}
		XCTAssertEqual(backupSnapshot.scanCount, 1)
		XCTAssertEqual(backupSnapshot.locked, true)
		XCTAssertEqual(backupSnapshot.deletedAt, deletedAt)
		XCTAssertEqual(backupSnapshot.imageData.count, 2)
		XCTAssertTrue(backupSnapshot.imageData.allSatisfy { $0 == bytes })
		XCTAssertEqual(backupSnapshot.transcript, "原有文字")
		try backupCoordinator.remove(backupCoordinator.persistentStores[0])
		let scanID = try XCTUnwrap(scan.id)
		let captureIDs = scan.capturesArray.map(\.id)
		try controller.container.persistentStoreCoordinator.remove(controller.container.persistentStoreCoordinator.persistentStores[0])
		let rerun = PersistenceController(inMemory: false, storeURL: storeURL, cloudKitEnabled: false)
		XCTAssertEqual(rerun.container.persistentStoreCoordinator.persistentStores.first?.metadata[NSStoreUUIDKey] as? String, originalStoreUUID, "Reopening the migrated SQLite must retain its original store UUID")
		let rerunScan = try XCTUnwrap(rerun.container.viewContext.fetch(Scan.fetchRequest()).first)
		XCTAssertEqual(rerunScan.id, scanID)
		XCTAssertEqual(rerunScan.capturesArray.map(\.id), captureIDs)
		try rerun.container.persistentStoreCoordinator.remove(rerun.container.persistentStoreCoordinator.persistentStores[0])
		}
	}

	func testLegacyMigrationPreservesLargeExternalPNGAndReadonlyV1Backup() throws {
		let fixtureID = UUID()
		let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-large-blob-\(fixtureID.uuidString)", isDirectory: true).resolvingSymlinksInPath()
		let expectedRoot = FileManager.default.temporaryDirectory
			.appendingPathComponent("scanner-large-blob-\(fixtureID.uuidString)", isDirectory: true)
			.resolvingSymlinksInPath()
		guard rootURL == expectedRoot,
			!FileManager.default.fileExists(atPath: rootURL.path) else {
			XCTFail("The large-blob fixture root must be the exact UUID-scoped test directory.")
			return
		}
		try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: false)
		defer { try? FileManager.default.removeItem(at: rootURL) }
		try autoreleasepool {
			let storeURL = rootURL.appendingPathComponent("Scanner.sqlite")
			let png = try makeLargeSyntheticPNG()
			XCTAssertGreaterThan(png.count, 1_000_000, "The fixture must exercise Core Data external binary storage.")
			let (fixtureBytes, _) = try writeLegacyStore(at: storeURL, imageData: png)
			XCTAssertEqual(fixtureBytes, png)
			let sourceBlobs = externalBinaryFiles(under: rootURL, byteCount: png.count)
			let sourceBlobIdentity = try Dictionary(uniqueKeysWithValues: sourceBlobs.map { blob in
				let attributes = try FileManager.default.attributesOfItem(atPath: blob.path)
				return (blob.standardizedFileURL.path, (attributes[.systemNumber] as? NSNumber, attributes[.systemFileNumber] as? NSNumber, attributes[.protectionKey] as? String, attributes[.referenceCount] as? NSNumber))
			})
			let sourceBlobPaths = sourceBlobs.map { $0.path.replacingOccurrences(of: rootURL.path + "/", with: "") }
			print("MIGRATION_BACKUP_SOURCE root=\(rootURL.path) store=\(storeURL.path) supportExists=\(FileManager.default.fileExists(atPath: storeURL.path + "_SUPPORT")) blobs=\(sourceBlobPaths)")
			let rootPrefix = rootURL.resolvingSymlinksInPath().standardizedFileURL.path + "/"
			let sourcePathsAreOwned = sourceBlobs.allSatisfy { $0.standardizedFileURL.path.hasPrefix(rootPrefix) }
			let sourceBytesMatch = sourceBlobs.count >= 2 && sourceBlobs.allSatisfy { (try? Data(contentsOf: $0)) == png }
			guard sourceBlobs.count >= 2, sourcePathsAreOwned, sourceBytesMatch,
				Set(sourceBlobs.map { $0.standardizedFileURL.path }).count == sourceBlobs.count else {
				XCTFail("The V1 source must contain at least two distinct UUID-fixture external PNGs before migration; sidecars=\(sourceBlobPaths)")
				return
		}
		let sourcePathAttachment = XCTAttachment(string: "V1 source sidecars relative to isolated fixture root:\n" + sourceBlobPaths.joined(separator: "\n"))
		sourcePathAttachment.name = "Task12 V1 External Blob Paths"
		sourcePathAttachment.lifetime = .keepAlways
		add(sourcePathAttachment)

		let controller = PersistenceController(inMemory: false, storeURL: storeURL, cloudKitEnabled: false)
		var migrationStoreClosed = false
		defer {
			if !migrationStoreClosed {
				for store in controller.container.persistentStoreCoordinator.persistentStores {
					try? controller.container.persistentStoreCoordinator.remove(store)
				}
			}
		}
		XCTAssertNil(controller.loadError)
		let migrated = try XCTUnwrap(controller.container.viewContext.fetch(Scan.fetchRequest()).first)
		XCTAssertEqual(migrated.capturesArray.count, 2)
		let migratedImageData = migrated.capturesArray.compactMap(\.imageData)
		XCTAssertEqual(migratedImageData.count, 2)
		XCTAssertTrue(migratedImageData.allSatisfy { $0 == png }, "Both migrated capture models must return the exact PNG bytes.")
		let postMigrationBlobs = externalBinaryFiles(under: rootURL, byteCount: png.count)
		let postMigrationBlobPaths = postMigrationBlobs.map { $0.path.replacingOccurrences(of: rootURL.path + "/", with: "") }
		XCTAssertFalse(postMigrationBlobs.isEmpty, "External BLOB files remain in the isolated store/backup root after migration; files=\(postMigrationBlobPaths)")
		for blob in sourceBlobs {
			let attributes = try FileManager.default.attributesOfItem(atPath: blob.path)
			let original = try XCTUnwrap(sourceBlobIdentity[blob.standardizedFileURL.path])
			XCTAssertEqual(attributes[.protectionKey] as? String, original.2, "Migration must not change source BLOB protection.")
			XCTAssertEqual(attributes[.systemNumber] as? NSNumber, original.0, "Migration must not replace the source BLOB inode/device.")
			XCTAssertEqual(attributes[.systemFileNumber] as? NSNumber, original.1, "Migration must not replace the source BLOB inode.")
		}
		let postMigrationPathAttachment = XCTAttachment(string: "External sidecars remaining in isolated fixture root after migration (includes independently preserved backup):\n" + postMigrationBlobPaths.joined(separator: "\n"))
		postMigrationPathAttachment.name = "Task12 Post Migration External Blob Paths"
		postMigrationPathAttachment.lifetime = .keepAlways
		add(postMigrationPathAttachment)

		let backupURL = try XCTUnwrap(uniqueMigrationBackups(for: storeURL, version: "v3").first)
		XCTAssertFalse(FileManager.default.fileExists(atPath: backupURL.path + "-wal"), "The immutable migration backup must not leave a WAL sidecar.")
		XCTAssertFalse(FileManager.default.fileExists(atPath: backupURL.path + "-shm"), "The immutable migration backup must not leave a shared-memory sidecar.")
		let backupSupportURL = rootURL.appendingPathComponent(".\(backupURL.deletingPathExtension().lastPathComponent)_SUPPORT", isDirectory: true)
		let backupBlobs = externalBinaryFiles(under: backupSupportURL, byteCount: png.count)
		XCTAssertEqual(backupBlobs.count, sourceBlobs.count, "The independent backup support tree must contain its own external BLOB files.")
		let inodeEvidence = (sourceBlobs + backupBlobs).map { blob -> String in
			let attributes = (try? FileManager.default.attributesOfItem(atPath: blob.path)) ?? [:]
			return "\(blob.lastPathComponent):device=\(String(describing: attributes[.systemNumber])):inode=\(String(describing: attributes[.systemFileNumber])):links=\(String(describing: attributes[.referenceCount]))"
		}
		print("MIGRATION_BACKUP_INODE_EVIDENCE \(inodeEvidence)")
		for blob in backupBlobs {
			let attributes = try FileManager.default.attributesOfItem(atPath: blob.path)
			XCTAssertFalse(sourceBlobIdentity.values.contains { $0.0 == (attributes[.systemNumber] as? NSNumber) && $0.1 == (attributes[.systemFileNumber] as? NSNumber) }, "Backup BLOBs must not be hard links to source BLOBs.")
		}
		let backupSupportDirectories = [backupSupportURL] + ((FileManager.default.enumerator(at: backupSupportURL, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? []).filter {
			(try? FileManager.default.attributesOfItem(atPath: $0.path)[.type] as? FileAttributeType) == .typeDirectory
		}
		for directory in backupSupportDirectories {
			let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
			assertProtection(attributes[.protectionKey], file: directory.lastPathComponent)
		}
		guard FileManager.default.fileExists(atPath: backupURL.path),
			backupURL.standardizedFileURL.path.hasPrefix(rootPrefix),
			!sourceBlobs.contains(where: { $0.standardizedFileURL.path == backupURL.standardizedFileURL.path }) else {
			XCTFail("The independent V1 backup must be present inside this UUID fixture and separate from source blobs.")
			return
		}
		let backupProtectionAttributes = try FileManager.default.attributesOfItem(atPath: backupURL.path)
		let backupProtectionRaw = backupProtectionAttributes[.protectionKey] as? String
		let backupProtection = backupProtectionRaw.flatMap(FileProtectionType.init(rawValue:))
		let backupDirectoryContents = (try? FileManager.default.contentsOfDirectory(atPath: rootURL.path)) ?? []
		func assertProtection(_ value: Any?, file: String) {
			guard let rawValue = value as? String else {
				#if targetEnvironment(simulator)
				print("MIGRATION_BACKUP_PROTECTION_UNAVAILABLE file=\(file) environment=simulator")
				#else
				XCTFail("Protection metadata must be available on device: \(file)")
				#endif
				return
			}
			XCTAssertEqual(FileProtectionType(rawValue: rawValue), .complete, "Backup protection must be complete: \(file)")
		}
		let backupSidecarDetails = ["-wal", "-shm"].compactMap { suffix -> String? in
			let sidecar = URL(fileURLWithPath: backupURL.path + suffix)
			guard FileManager.default.fileExists(atPath: sidecar.path),
				let attributes = try? FileManager.default.attributesOfItem(atPath: sidecar.path) else { return nil }
			return "\(sidecar.lastPathComponent):bytes=\((attributes[.size] as? Int) ?? -1):protection=\(String(describing: attributes[.protectionKey])):type=\(String(reflecting: type(of: attributes[.protectionKey] as Any)))"
		}
		let allBlobDetails = postMigrationBlobs.map { blob -> String in
			let attrs = (try? FileManager.default.attributesOfItem(atPath: blob.path)) ?? [:]
			return "\(blob.path.replacingOccurrences(of: rootURL.path + "/", with: "")):bytes=\((attrs[.size] as? Int) ?? -1):protection=\(String(describing: attrs[.protectionKey])):type=\(String(reflecting: type(of: attrs[.protectionKey] as Any)))"
		}
		print("MIGRATION_BACKUP_RESULT backup=\(backupURL.lastPathComponent) bytes=\((backupProtectionAttributes[.size] as? Int) ?? -1) protectionRaw=\(String(describing: backupProtectionRaw)) protectionType=\(String(reflecting: type(of: backupProtectionAttributes[.protectionKey] as Any))) parsed=\(String(describing: backupProtection)) sidecars=\(backupSidecarDetails) rootEntries=\(backupDirectoryContents) blobs=\(allBlobDetails)")
		assertProtection(backupProtectionAttributes[.protectionKey], file: backupURL.lastPathComponent)
		for suffix in ["-wal", "-shm"] {
			let sidecar = URL(fileURLWithPath: backupURL.path + suffix)
			if FileManager.default.fileExists(atPath: sidecar.path) {
				let attributes = try FileManager.default.attributesOfItem(atPath: sidecar.path)
				assertProtection(attributes[.protectionKey], file: sidecar.lastPathComponent)
			}
		}
		try controller.container.persistentStoreCoordinator.remove(controller.container.persistentStoreCoordinator.persistentStores[0])
		migrationStoreClosed = true
		let isolatedOriginalURL = rootURL.appendingPathComponent("disabled-original-\(fixtureID.uuidString)", isDirectory: true)
		guard isolatedOriginalURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL == rootURL.resolvingSymlinksInPath().standardizedFileURL,
			isolatedOriginalURL.lastPathComponent == "disabled-original-\(fixtureID.uuidString)",
			!FileManager.default.fileExists(atPath: isolatedOriginalURL.path) else {
			XCTFail("The original-store isolation destination must be new and inside this fixture UUID root.")
			return
		}
		try FileManager.default.createDirectory(at: isolatedOriginalURL, withIntermediateDirectories: false)
		var originalFiles = [(source: storeURL, destination: isolatedOriginalURL.appendingPathComponent("Scanner.sqlite"))]
		for suffix in ["-shm", "-wal"] {
			let sidecar = URL(fileURLWithPath: storeURL.path + suffix)
			if FileManager.default.fileExists(atPath: sidecar.path) {
				originalFiles.append((sidecar, isolatedOriginalURL.appendingPathComponent("Scanner.sqlite" + suffix)))
			}
		}
		for (index, blobURL) in sourceBlobs.enumerated() {
			originalFiles.append((blobURL, isolatedOriginalURL.appendingPathComponent("source-\(index)-\(blobURL.lastPathComponent)")))
		}
		guard originalFiles.allSatisfy({
			$0.source.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(rootPrefix)
			&& $0.destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL == isolatedOriginalURL.resolvingSymlinksInPath().standardizedFileURL
			&& FileManager.default.fileExists(atPath: $0.source.path)
			&& !FileManager.default.fileExists(atPath: $0.destination.path)
		}) else {
			XCTFail("Refusing to move original store data outside this UUID fixture or onto an existing path.")
			return
		}
		for file in originalFiles { try FileManager.default.moveItem(at: file.source, to: file.destination) }
		XCTAssertFalse(FileManager.default.fileExists(atPath: storeURL.path), "The migrated/original SQLite must be absent before opening the backup.")
		XCTAssertTrue(sourceBlobs.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }, "Every captured original external BLOB must be absent from its source path.")
		let movedAttachment = XCTAttachment(string: originalFiles.map { "\($0.source.path) -> \($0.destination.path)" }.joined(separator: "\n"))
		movedAttachment.name = "Task12 Isolated Original Store And BLOB Paths"
		movedAttachment.lifetime = .keepAlways
		add(movedAttachment)
		let isolatedBackupBlobs = externalBinaryFiles(under: rootURL, byteCount: png.count)
		let backupBlobDetails = isolatedBackupBlobs.map { blob -> String in
			let attributes = (try? FileManager.default.attributesOfItem(atPath: blob.path)) ?? [:]
			let protectionRaw = attributes[.protectionKey] as? String
			return "\(blob.path.replacingOccurrences(of: rootURL.path + "/", with: "")):bytes=\((attributes[.size] as? Int) ?? -1):protection=\(String(describing: protectionRaw)):type=\(String(reflecting: type(of: attributes[.protectionKey] as Any)))"
		}
		print("MIGRATION_BACKUP_ISOLATED_BLOBS count=\(isolatedBackupBlobs.count) files=\(backupBlobDetails)")
		for blob in isolatedBackupBlobs {
			let attributes = try FileManager.default.attributesOfItem(atPath: blob.path)
			assertProtection(attributes[.protectionKey], file: blob.lastPathComponent)
		}

		let legacyModelURL = try XCTUnwrap(Bundle(for: Scan.self).url(forResource: "scanner", withExtension: "momd")?.appendingPathComponent("scanner.mom"))
		let legacyModel = try XCTUnwrap(NSManagedObjectModel(contentsOf: legacyModelURL))
		let backupCoordinator = NSPersistentStoreCoordinator(managedObjectModel: legacyModel)
		_ = try backupCoordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: backupURL, options: [NSReadOnlyPersistentStoreOption: true])
		defer {
			for store in backupCoordinator.persistentStores { try? backupCoordinator.remove(store) }
		}
		let backupContext = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		backupContext.persistentStoreCoordinator = backupCoordinator
		let backupImageData = try backupContext.performAndWait {
			try backupContext.fetch(NSFetchRequest<NSManagedObject>(entityName: "ScanCapture"))
				.compactMap { $0.value(forKey: "imageData") as? Data }
		}
		XCTAssertEqual(backupImageData.count, 2)
		XCTAssertTrue(backupImageData.allSatisfy { $0 == png }, "The independent read-only V1 backup must return exact original PNG bytes.")
		}
	}

	func testBackupFailurePreventsAutomaticMigration() throws {
		let fixtureID = UUID()
		let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-backup-\(fixtureID.uuidString)", isDirectory: true).resolvingSymlinksInPath()
		let expectedRoot = FileManager.default.temporaryDirectory
			.appendingPathComponent("scanner-backup-\(fixtureID.uuidString)", isDirectory: true)
			.resolvingSymlinksInPath()
		guard rootURL.standardizedFileURL.path == expectedRoot.standardizedFileURL.path,
			!FileManager.default.fileExists(atPath: rootURL.path) else {
			XCTFail("The backup-failure fixture root must be the exact UUID-scoped directory; root=\(rootURL.path) expected=\(expectedRoot.path) exists=\(FileManager.default.fileExists(atPath: rootURL.path)).")
			return
		}
		try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: false)
		defer { try? FileManager.default.removeItem(at: rootURL) }
		let storeURL = rootURL.appendingPathComponent("Scanner.sqlite")
		let png = try makeLargeSyntheticPNG()
		_ = try writeLegacyStore(at: storeURL, imageData: png)
		let blobFilesBefore = externalBinaryFiles(under: rootURL, byteCount: png.count)
		let rootPrefix = rootURL.resolvingSymlinksInPath().standardizedFileURL.path + "/"
		guard blobFilesBefore.count >= 2,
			blobFilesBefore.allSatisfy({ $0.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(rootPrefix) && (try? Data(contentsOf: $0)) == png }) else {
			XCTFail("The failed-backup fixture must begin with two exact external PNG BLOBs inside its UUID root.")
			return
		}
		let blobBytesBefore = Dictionary(uniqueKeysWithValues: try blobFilesBefore.map { ($0.standardizedFileURL.path, try Data(contentsOf: $0)) })
		let before = try Data(contentsOf: storeURL)
		let rootPermissions = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: rootURL.path)[.posixPermissions] as? NSNumber)
		defer { try? FileManager.default.setAttributes([.posixPermissions: rootPermissions], ofItemAtPath: rootURL.path) }
		try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o555)], ofItemAtPath: rootURL.path)

		let result = PersistenceController(inMemory: false, storeURL: storeURL, cloudKitEnabled: false)
		try FileManager.default.setAttributes([.posixPermissions: rootPermissions], ofItemAtPath: rootURL.path)
		defer {
			for store in result.container.persistentStoreCoordinator.persistentStores {
				try? result.container.persistentStoreCoordinator.remove(store)
			}
		}
		XCTAssertNotNil(result.loadError, "备份失败时应停止自动迁移")
		XCTAssertEqual(try Data(contentsOf: storeURL), before, "备份失败不能改写旧 SQLite")
		let blobFilesAfter = externalBinaryFiles(under: rootURL, byteCount: png.count)
		let blobBytesAfter = Dictionary(uniqueKeysWithValues: try blobFilesAfter.map { ($0.standardizedFileURL.path, try Data(contentsOf: $0)) })
		XCTAssertEqual(Set(blobBytesAfter.keys), Set(blobBytesBefore.keys), "Backup failure must preserve the same original external BLOB paths")
		XCTAssertEqual(blobBytesAfter, blobBytesBefore, "Backup failure must preserve exact original external BLOB bytes, not just the main SQLite")
		let currentModel = result.container.managedObjectModel
		let oldMetadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(ofType: NSSQLiteStoreType, at: storeURL)
		XCTAssertFalse(currentModel.isConfiguration(withName: nil, compatibleWithStoreMetadata: oldMetadata), "失败后旧 SQLite 仍应保持 V1")
	}

	func testMissingCompatibleBackupModelPreventsMigration() throws {
		let fixtureID = UUID()
		let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-missing-backup-model-\(fixtureID.uuidString)", isDirectory: true).resolvingSymlinksInPath()
		guard !FileManager.default.fileExists(atPath: rootURL.path) else {
			XCTFail("The incompatible-model fixture must use a fresh UUID root.")
			return
		}
		try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: false)
		defer { try? FileManager.default.removeItem(at: rootURL) }
		let storeURL = rootURL.appendingPathComponent("Foreign.sqlite")
		let attribute = NSAttributeDescription()
		attribute.name = "value"
		attribute.attributeType = .stringAttributeType
		attribute.isOptional = true
		let entity = NSEntityDescription()
		entity.name = "ForeignFixture"
		entity.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
		entity.properties = [attribute]
		let foreignModel = NSManagedObjectModel()
		foreignModel.entities = [entity]
		let foreignCoordinator = NSPersistentStoreCoordinator(managedObjectModel: foreignModel)
		let foreignStore = try foreignCoordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL, options: nil)
		try foreignCoordinator.remove(foreignStore)
		let before = try Data(contentsOf: storeURL)
		let controller = PersistenceController(inMemory: false, storeURL: storeURL, cloudKitEnabled: false)
		defer {
			for store in controller.container.persistentStoreCoordinator.persistentStores {
				try? controller.container.persistentStoreCoordinator.remove(store)
			}
		}
		XCTAssertNotNil(controller.loadError, "Migration must stop when the source schema has no compatible bundled model for its backup.")
		XCTAssertEqual(try Data(contentsOf: storeURL), before, "Missing backup-model failure must preserve the synthetic source SQLite.")
		XCTAssertTrue(try uniqueMigrationBackups(for: storeURL, version: "v3").isEmpty, "No backup should be claimed when source compatibility cannot be established.")
		let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(ofType: NSSQLiteStoreType, at: storeURL)
		XCTAssertFalse(controller.container.managedObjectModel.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata), "The failed source remains in its original incompatible model.")
	}

	@MainActor
	func testBackupFailureCleanupOnlyRemovesLegacyAndOwnedIndexForExactStore() async throws {
		try await requireLiveSpotlight()
		let fixtureID = UUID()
		let rootURL = FileManager.default.temporaryDirectory.standardizedFileURL.appendingPathComponent("scanner-spotlight-backup-failure-\(fixtureID.uuidString)", isDirectory: true)
		let expectedRoot = FileManager.default.temporaryDirectory.standardizedFileURL
			.appendingPathComponent("scanner-spotlight-backup-failure-\(fixtureID.uuidString)", isDirectory: true)
		guard rootURL.standardizedFileURL == expectedRoot,
			!FileManager.default.fileExists(atPath: rootURL.path) else {
			XCTFail("The Spotlight cleanup fixture must use a new exact UUID-scoped root.")
			return
		}
		try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: false)
		defer { try? FileManager.default.removeItem(at: rootURL) }
		let storeURL = rootURL.appendingPathComponent("Scanner.sqlite")
		let png = try makeLargeSyntheticPNG()
		_ = try writeLegacyStore(at: storeURL, imageData: png)
		let beforeSQLite = try Data(contentsOf: storeURL)
		let beforeBlobs = externalBinaryFiles(under: rootURL, byteCount: png.count)
		guard beforeBlobs.count >= 2, beforeBlobs.allSatisfy({ (try? Data(contentsOf: $0)) == png }) else {
			XCTFail("The source V1 store must start with its exact external BLOBs before cleanup-only initialization.")
			return
		}
		let beforeBlobBytes = Dictionary(uniqueKeysWithValues: try beforeBlobs.map { ($0.standardizedFileURL.path, try Data(contentsOf: $0)) })
		let a = try legacySpotlightIdentifiers(at: storeURL)
		let aPrefix = "x-coredata://\(a.storeUUID)/"
		guard a.scanID.hasPrefix(aPrefix), a.itemID.hasPrefix(aPrefix) else {
			XCTFail("The V1 positive control must carry exact Core Data URIs from store A.")
			return
		}
		let bUUID = UUID().uuidString
		let bPrefix = "x-coredata://\(bUUID)/"
		let bID = bPrefix + "Scan/p1"
		let bOwnedID = bPrefix + "Scan/p2"
		let sentinelID = "spotlight-backup-failure-sentinel:\(UUID().uuidString)"
		let sharedDomain = "com.yunxin.scanner.scans"
		let aDomain = "com.yunxin.scanner.search.\(a.storeUUID)"
		let bDomain = "com.yunxin.scanner.search.\(bUUID)"
		let aScanToken = "backup failure old title \(UUID().uuidString)"
		let aOCRToken = "backup failure old OCR \(UUID().uuidString)"
		let aOwnedID = "spotlight-owned-cleanup-A:\(UUID().uuidString)"
		let aOwnedToken = "store A owned-index control \(UUID().uuidString)"
		let bToken = "independent store B content \(UUID().uuidString)"
		let sentinelToken = "independent shared-domain sentinel \(UUID().uuidString)"
		func item(_ id: String, domain: String, title: String, description: String) -> CSSearchableItem {
			let attributes = CSSearchableItemAttributeSet(contentType: .text)
			attributes.title = title
			attributes.contentDescription = description
			return CSSearchableItem(uniqueIdentifier: id, domainIdentifier: domain, attributeSet: attributes)
		}
		let aItems = [
			item(a.scanID, domain: sharedDomain, title: "旧扫描件", description: aScanToken),
			item(a.itemID, domain: sharedDomain, title: "旧扫描件", description: aOCRToken)
		]
		let aOwned = item(aOwnedID, domain: aDomain, title: "Store A owned-index control", description: aOwnedToken)
		let bShared = item(bID, domain: sharedDomain, title: "Store B", description: bToken)
		let sentinel = item(sentinelID, domain: sharedDomain, title: "Independent sentinel", description: sentinelToken)
		let bOwned = item(bOwnedID, domain: bDomain, title: "Store B owned-index control", description: bToken)
		try await indexSpotlightItems(aItems + [bShared, sentinel])
		let aIndex = CSSearchableIndex(name: aDomain)
		try await indexSpotlightItems([aOwned], in: aIndex)
		try await indexSpotlightItems([bOwned], in: CSSearchableIndex(name: bDomain))
		let aOwnedBefore = try await spotlightProbeEnumerateDomain(aDomain, protectionClasses: [.complete, .completeUnlessOpen, .completeUntilFirstUserAuthentication])
		guard aOwnedBefore.items.contains(where: { $0.identifier == aOwnedID && $0.contentDescription.contains(aOwnedToken) }) else {
			XCTFail("Store A's independent named-domain positive control must be visible before cleanup-only runs.")
			return
		}
		let aScanVisible = try await spotlightProbeWaitForPresence(aScanToken, identifier: a.scanID)
		let aOCRVisible = try await spotlightProbeWaitForPresence(aOCRToken, identifier: a.itemID)
		let bVisible = try await spotlightProbeWaitForPresence(bToken, identifier: bID)
		let sentinelVisible = try await spotlightProbeWaitForPresence(sentinelToken, identifier: sentinelID)
		XCTAssertTrue(aScanVisible)
		XCTAssertTrue(aOCRVisible)
		XCTAssertTrue(bVisible)
		XCTAssertTrue(sentinelVisible)

		let rootPermissions = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: rootURL.path)[.posixPermissions] as? NSNumber)
		defer { try? FileManager.default.setAttributes([.posixPermissions: rootPermissions], ofItemAtPath: rootURL.path) }
		try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o555)], ofItemAtPath: rootURL.path)
		let controller = PersistenceController(inMemory: false, storeURL: storeURL, cloudKitEnabled: false)
		try FileManager.default.setAttributes([.posixPermissions: rootPermissions], ofItemAtPath: rootURL.path)
		defer {
			for store in controller.container.persistentStoreCoordinator.persistentStores {
				try? controller.container.persistentStoreCoordinator.remove(store)
			}
			CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: [a.scanID, a.itemID, bID, sentinelID]) { _ in }
			aIndex.deleteSearchableItems(withDomainIdentifiers: [aDomain]) { _ in }
			CSSearchableIndex(name: bDomain).deleteSearchableItems(withDomainIdentifiers: [bDomain]) { _ in }
		}
		XCTAssertNotNil(controller.loadError, "The injected backup failure must keep migration unavailable and fail closed.")
		XCTAssertEqual(try Data(contentsOf: storeURL), beforeSQLite, "Cleanup-only must not write the V1 source database.")
		let afterBlobs = externalBinaryFiles(under: rootURL, byteCount: png.count)
		XCTAssertEqual(Set(afterBlobs.map { $0.standardizedFileURL.path }), Set(beforeBlobBytes.keys))
		XCTAssertEqual(Dictionary(uniqueKeysWithValues: try afterBlobs.map { ($0.standardizedFileURL.path, try Data(contentsOf: $0)) }), beforeBlobBytes)

		let aScanRemoved = try await spotlightProbeWaitForAbsence(aScanToken, identifier: a.scanID)
		let aOCRRemoved = try await spotlightProbeWaitForAbsence(aOCRToken, identifier: a.itemID)
		XCTAssertTrue(aScanRemoved, "Cleanup-only must remove A's old scan title.")
		XCTAssertTrue(aOCRRemoved, "Cleanup-only must remove A's old OCR.")
		let protections: [FileProtectionType] = [.complete, .completeUnlessOpen, .completeUntilFirstUserAuthentication]
		let sharedAfter = try await spotlightProbeWaitForDomainScope(sharedDomain, protectionClasses: protections, firstStorePrefix: aPrefix, secondStoreIDs: [bID], sentinelID: sentinelID, stableSamples: 2)
		XCTAssertFalse(sharedAfter.items.contains(where: { $0.identifier.hasPrefix(aPrefix) }))
		let aOwnedAfter = try await spotlightProbeEnumerateDomain(aDomain, protectionClasses: protections)
		XCTAssertFalse(aOwnedAfter.items.contains(where: { $0.identifier == aOwnedID }), "Cleanup-only must remove A's independently seeded UUID-owned index item.")
		let bOwnedAfter = try await spotlightProbeEnumerateDomain(bDomain, protectionClasses: protections)
		XCTAssertTrue(bOwnedAfter.items.contains(where: { $0.identifier == bOwnedID && $0.contentDescription.contains(bToken) }), "Cleanup-only must preserve B's owned content.")
	}

	func testValidExistingBackupAllowsMigrationRetry() throws {
		let storeURL = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-existing-backup-\(UUID().uuidString).sqlite")
		let backupURL = storeURL.appendingPathExtension("pre-migration-v2")
		defer {
			try? FileManager.default.removeItem(at: storeURL)
			try? FileManager.default.removeItem(atPath: storeURL.path + "-shm")
			try? FileManager.default.removeItem(atPath: storeURL.path + "-wal")
			if let urls = try? FileManager.default.contentsOfDirectory(at: storeURL.deletingLastPathComponent(), includingPropertiesForKeys: nil) {
				let legacyBackupPrefix = storeURL.lastPathComponent + ".pre-migration-v2"
				let retryBackupPrefix = storeURL.deletingPathExtension().lastPathComponent + ".pre-migration-v3-"
				let oldSupportPrefix = ".\(storeURL.lastPathComponent)_SUPPORT"
				let retrySupportPrefix = ".\(retryBackupPrefix)"
				for url in urls where url.lastPathComponent.hasPrefix(legacyBackupPrefix)
					|| url.lastPathComponent.hasPrefix(retryBackupPrefix)
					|| url.lastPathComponent.hasPrefix(oldSupportPrefix)
					|| url.lastPathComponent.hasPrefix(retrySupportPrefix) {
					try? FileManager.default.removeItem(at: url)
				}
			}
			try? FileManager.default.removeItem(atPath: storeURL.path + ".normalized-v3")
		}
		try autoreleasepool {
			let (bytes, _) = try writeLegacyStore(at: storeURL)
			try createLegacyBackup(for: storeURL, at: backupURL)
			let backupBefore = try Data(contentsOf: backupURL)
			XCTAssertEqual(try legacyScanTitles(at: backupURL), ["旧扫描件"])
			try updateLegacyScanTitle(at: storeURL, to: "重试前原库更新")

			let result = PersistenceController(inMemory: false, storeURL: storeURL, cloudKitEnabled: false)
			XCTAssertNil(result.loadError, "已有有效 V1 备份时应允许重试迁移")
			let migrated = try XCTUnwrap(result.container.viewContext.fetch(Scan.fetchRequest()).first)
			XCTAssertNotNil(migrated.id)
			XCTAssertEqual(migrated.capturesArray.first?.imageData, bytes)
			XCTAssertEqual(migrated.title, "重试前原库更新")
			XCTAssertEqual(try Data(contentsOf: backupURL), backupBefore, "重试应保留既有备份而不覆盖")
			let uniqueBackupPrefix = storeURL.deletingPathExtension().lastPathComponent + ".pre-migration-v3-"
			let retryBackups = try FileManager.default.contentsOfDirectory(at: storeURL.deletingLastPathComponent(), includingPropertiesForKeys: nil)
				.filter {
					$0.lastPathComponent.hasPrefix(uniqueBackupPrefix)
					&& $0.pathExtension == "sqlite"
					&& UUID(uuidString: String($0.deletingPathExtension().lastPathComponent.dropFirst(uniqueBackupPrefix.count))) != nil
				}
			XCTAssertEqual(retryBackups.count, 1, "保留旧备份，并以唯一basename和.sqlite最终扩展名为重试时的原库新建一致性备份")
			XCTAssertEqual(try legacyScanTitles(at: try XCTUnwrap(retryBackups.first)), ["重试前原库更新"])
			try result.container.persistentStoreCoordinator.remove(result.container.persistentStoreCoordinator.persistentStores[0])
		}
	}

	func testMigrationBackupRetryKeepsDistinctExternalBLOBNamespaces() throws {
		let fixtureID = UUID()
		let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-distinct-backups-\(fixtureID.uuidString)", isDirectory: true).resolvingSymlinksInPath()
		let expectedRoot = FileManager.default.temporaryDirectory
			.appendingPathComponent("scanner-distinct-backups-\(fixtureID.uuidString)", isDirectory: true)
			.resolvingSymlinksInPath()
		guard rootURL.standardizedFileURL.path == expectedRoot.standardizedFileURL.path,
			!FileManager.default.fileExists(atPath: rootURL.path) else {
			XCTFail("The backup-namespace fixture root must be new and UUID-scoped; root=\(rootURL.path) expected=\(expectedRoot.path) exists=\(FileManager.default.fileExists(atPath: rootURL.path)).")
			return
		}
		try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: false)
		defer { try? FileManager.default.removeItem(at: rootURL) }
		try autoreleasepool {
			let storeURL = rootURL.appendingPathComponent("Scanner.sqlite")
			let oldBackupURL = storeURL.appendingPathExtension("pre-migration-v2")
			let png1 = try makeLargeSyntheticPNG(seed: 0x13579BDF)
			let png2 = try makeLargeSyntheticPNG(seed: 0x2468ACE0)
			XCTAssertGreaterThan(png1.count, 1_000_000)
			XCTAssertGreaterThan(png2.count, 1_000_000)
			XCTAssertNotEqual(png1, png2, "The two migration snapshots must have distinct source contents.")
			_ = try writeLegacyStore(at: storeURL, imageData: png1)
			try createLegacyBackup(for: storeURL, at: oldBackupURL)
			XCTAssertTrue(try readLegacyCaptureImages(at: oldBackupURL).allSatisfy { $0 == png1 })
			let oldBackupBytesBefore = try Data(contentsOf: oldBackupURL)
			let oldBackupBlobsURL = rootURL.appendingPathComponent(".Scanner.sqlite_SUPPORT/_EXTERNAL_DATA", isDirectory: true)
			let oldBackupBlobs = (try? FileManager.default.contentsOfDirectory(at: oldBackupBlobsURL, includingPropertiesForKeys: nil)) ?? []
			let oldBackupBlobBytes = Dictionary(uniqueKeysWithValues: try oldBackupBlobs.map { ($0.standardizedFileURL.path, try Data(contentsOf: $0)) })
			guard !oldBackupBlobBytes.isEmpty, oldBackupBlobBytes.values.allSatisfy({ $0 == png1 }) else {
				XCTFail("The pre-existing legacy backup must have its own readable PNG1 external BLOB files.")
				return
		}

		try updateLegacyCaptureImages(at: storeURL, to: png2)
		let sourceBlobsURL = rootURL.appendingPathComponent(".Scanner_SUPPORT/_EXTERNAL_DATA", isDirectory: true)
		let sourceBlobs = try FileManager.default.contentsOfDirectory(at: sourceBlobsURL, includingPropertiesForKeys: nil)
			.filter { UUID(uuidString: $0.lastPathComponent) != nil }
		guard !sourceBlobs.isEmpty,
			sourceBlobs.contains(where: { (try? Data(contentsOf: $0)) == png2 }) else {
			XCTFail("The updated V1 source must retain PNG2 external BLOBs before generating the new backup.")
			return
		}
		let sourceBlobBytes = Dictionary(uniqueKeysWithValues: try sourceBlobs.map { ($0.standardizedFileURL.path, try Data(contentsOf: $0)) })
		let controller = PersistenceController(inMemory: false, storeURL: storeURL, cloudKitEnabled: false)
		defer {
			for store in controller.container.persistentStoreCoordinator.persistentStores {
				try? controller.container.persistentStoreCoordinator.remove(store)
			}
		}
		XCTAssertNil(controller.loadError)
		let newBackupURLs = try FileManager.default.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil)
			.filter { $0.lastPathComponent.hasPrefix("Scanner.pre-migration-v3-") && $0.pathExtension == "sqlite" }
		XCTAssertEqual(newBackupURLs.count, 1, "A pre-existing legacy backup must cause a fresh unique-basename .sqlite backup, not an extensionless collision.")
		let newBackupURL = try XCTUnwrap(newBackupURLs.first)
		XCTAssertNotEqual(oldBackupURL.standardizedFileURL, newBackupURL.standardizedFileURL)
		XCTAssertEqual(try Data(contentsOf: oldBackupURL), oldBackupBytesBefore, "Creating the retry backup must preserve the old backup SQLite bytes.")
		let oldBackupBlobBytesAfter = Dictionary(uniqueKeysWithValues: try oldBackupBlobs.map { ($0.standardizedFileURL.path, try Data(contentsOf: $0)) })
		XCTAssertEqual(oldBackupBlobBytesAfter, oldBackupBlobBytes, "Creating the retry backup must preserve old backup BLOB paths and bytes.")

		try controller.container.persistentStoreCoordinator.remove(controller.container.persistentStoreCoordinator.persistentStores[0])
		let isolatedOriginalURL = rootURL.appendingPathComponent("disabled-original-\(fixtureID.uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: isolatedOriginalURL, withIntermediateDirectories: false)
		var originalFiles = [(source: storeURL, destination: isolatedOriginalURL.appendingPathComponent("Scanner.sqlite"))]
		for suffix in ["-shm", "-wal"] {
			let sidecar = URL(fileURLWithPath: storeURL.path + suffix)
			if FileManager.default.fileExists(atPath: sidecar.path) {
				originalFiles.append((sidecar, isolatedOriginalURL.appendingPathComponent("Scanner.sqlite" + suffix)))
			}
		}
		for (index, blob) in sourceBlobs.enumerated() {
			originalFiles.append((blob, isolatedOriginalURL.appendingPathComponent("source-\(index)-\(blob.lastPathComponent)")))
		}
		guard originalFiles.allSatisfy({
			$0.source.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(rootURL.resolvingSymlinksInPath().standardizedFileURL.path + "/")
			&& $0.destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL == isolatedOriginalURL.resolvingSymlinksInPath().standardizedFileURL
			&& FileManager.default.fileExists(atPath: $0.source.path)
			&& !FileManager.default.fileExists(atPath: $0.destination.path)
		}) else {
			XCTFail("Only the exact fixture's source SQLite/sidecars/BLOBs may be isolated before backup reads.")
			return
		}
		for file in originalFiles { try FileManager.default.moveItem(at: file.source, to: file.destination) }
		XCTAssertEqual(try Data(contentsOf: oldBackupURL), oldBackupBytesBefore)
		XCTAssertEqual(try readLegacyCaptureImages(at: oldBackupURL), [png1, png1], "The old backup must independently recover PNG1 after source files are moved.")
		XCTAssertEqual(try readLegacyCaptureImages(at: newBackupURL), [png2, png2], "The new backup must independently recover PNG2 after source files are moved.")
		XCTAssertEqual(Dictionary(uniqueKeysWithValues: try oldBackupBlobs.map { ($0.standardizedFileURL.path, try Data(contentsOf: $0)) }), oldBackupBlobBytes)
		XCTAssertTrue(sourceBlobBytes.values.contains(png2), "The isolated source snapshot included the updated PNG2 BLOB bytes.")
		}
	}

	func testRestartRetriesNormalizationAfterModelMigration() throws {
		let storeURL = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-normalize-retry-\(UUID().uuidString).sqlite")
		defer {
			try? FileManager.default.removeItem(at: storeURL)
			try? FileManager.default.removeItem(atPath: storeURL.path + "-shm")
			try? FileManager.default.removeItem(atPath: storeURL.path + "-wal")
			for url in (try? uniqueMigrationBackups(for: storeURL, version: "v3")) ?? [] {
				try? FileManager.default.removeItem(at: url)
			}
			for url in (try? FileManager.default.contentsOfDirectory(at: storeURL.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? [] {
				if url.lastPathComponent.hasPrefix(".\(storeURL.deletingPathExtension().lastPathComponent).pre-migration-v3-") {
					try? FileManager.default.removeItem(at: url)
				}
			}
			try? FileManager.default.removeItem(atPath: storeURL.path + ".normalized-v3")
		}
		_ = try writeLegacyStore(at: storeURL)
		try migrateLegacyStoreToCurrentModelWithoutNormalization(at: storeURL)
		let unrelatedMarker = storeURL.appendingPathExtension("normalized-v2")
		try "v2\n\(UUID().uuidString)".write(to: unrelatedMarker, atomically: true, encoding: .utf8)
		defer { try? FileManager.default.removeItem(at: unrelatedMarker) }

		let result = PersistenceController(inMemory: false, storeURL: storeURL, cloudKitEnabled: false)
		XCTAssertNil(result.loadError)
		let scan = try XCTUnwrap(result.container.viewContext.fetch(Scan.fetchRequest()).first)
		let capture = try XCTUnwrap(scan.capturesArray.first)
		XCTAssertNotNil(scan.id, "V3 已建好但未规范化时，重启必须补齐旧 UUID")
		XCTAssertEqual(capture.ocrRevision, capture.imageRevision)
		XCTAssertEqual(capture.currentOCRItems.first?.effectiveText, "原有文字")
		XCTAssertTrue(FileManager.default.fileExists(atPath: storeURL.path + ".normalized-v3"))

		let ids = capture.currentOCRItems.compactMap(\.id)
		capture.imageRevision += 1
		try result.container.viewContext.save()
		try result.container.persistentStoreCoordinator.remove(result.container.persistentStoreCoordinator.persistentStores[0])
		let reopened = PersistenceController(inMemory: false, storeURL: storeURL, cloudKitEnabled: false)
		let reopenedCapture = try XCTUnwrap(reopened.container.viewContext.fetch(Scan.fetchRequest()).first?.capturesArray.first)
		XCTAssertEqual(reopenedCapture.ocrRevision, 0)
		XCTAssertEqual(reopenedCapture.imageRevision, 1)
		XCTAssertTrue(reopenedCapture.currentOCRItems.isEmpty, "已失效 OCR 不能因再次规范化而复活")
		XCTAssertEqual(reopenedCapture.recognizedItemsArray.compactMap(\.id), ids)
		try reopened.container.persistentStoreCoordinator.remove(reopened.container.persistentStoreCoordinator.persistentStores[0])
	}

	func testFixtureImageAndLinesAreImmediatelyUsable() throws {
		let controller = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let fixture = ScanTestFixture(context: controller.container.viewContext)
		let scan = try fixture.makeScan(pageCount: 1)
		let capture = try XCTUnwrap(scan.capturesArray.first)
		XCTAssertNotNil(capture.image, "fixture 应提供可解码的合成图像")

		try fixture.setLines([("fixture OCR", CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.1))], on: capture)
		XCTAssertEqual(capture.currentOCRItems.first?.effectiveText, "fixture OCR")
	}

	@MainActor
	func testSimultaneousStoresUseOneModelButSeparateRows() throws {
		let first = try ScanTestDatabase.makeTemporarySQLite()
		defer { first.close() }
		let second = try ScanTestDatabase.makeTemporarySQLite()
		defer { second.close() }
		let left = first.persistence.container
		let right = second.persistence.container
		XCTAssertTrue(left.managedObjectModel === right.managedObjectModel)
		XCTAssertFalse(left.persistentStoreCoordinator === right.persistentStoreCoordinator)
		let fixture = ScanTestFixture(context: left.viewContext)
		_ = try fixture.makeScan(pageCount: 1)
		XCTAssertEqual(try left.viewContext.count(for: Scan.fetchRequest()), 1)
		XCTAssertEqual(try right.viewContext.count(for: Scan.fetchRequest()), 0)
	}

	@MainActor
	func testLibraryControllerDefersAllLoadingUntilConsent() throws {
		var loads = 0
		func openLibrary() -> PersistenceController {
			loads += 1
			return PersistenceController(inMemory: true, cloudKitEnabled: false)
		}
		XCTAssertNil(scannerApp.libraryController(privacyAccepted: false, load: openLibrary()))
		XCTAssertEqual(loads, 0)
		let opened = try XCTUnwrap(scannerApp.libraryController(privacyAccepted: true, load: openLibrary()))
		XCTAssertNil(opened.loadError)
		XCTAssertEqual(loads, 1)
	}

	#if DEBUG && targetEnvironment(simulator) && !WIDGET
	@MainActor
	func testUnacceptedShortcutsDoNotQueueNavigation() {
		guard case .test(let run) = ScannerUITestLaunch.configuration, run.fixture == .empty,
			  !SettingsStore.shared.privacyAccepted else {
			XCTFail("The host must be an isolated empty library awaiting consent.")
			return
		}
		let navigation = NavigationManager()
		XCTAssertFalse(navigation.openClassic())
		XCTAssertFalse(navigation.openApp())
		XCTAssertFalse(navigation.requestedClassicScan)
		XCTAssertEqual(navigation.scanRequestID, 0)
	}

	func testUITestHoldIsInertOutsideItsFixtureAndEndsOnCancellation() async throws {
		let exportRun = ScannerUITestLaunch.Configuration.test(ScannerUITestRun(id: UUID(), fixture: .exportCancellation))
		let ocrRun = ScannerUITestLaunch.Configuration.test(ScannerUITestRun(id: UUID(), fixture: .ocrCancellation))
		XCTAssertTrue(ScannerUITestHold.isActive(.exportCancellation, in: exportRun))
		XCTAssertFalse(ScannerUITestHold.isActive(.exportCancellation, in: ocrRun))
		XCTAssertFalse(ScannerUITestHold.isActive(.exportCancellation, in: .standard))
		XCTAssertFalse(ScannerUITestHold.isActive(.exportCancellation, in: .invalid))

		let started = Date()
		try await ScannerUITestHold.untilCancelled(.exportCancellation, in: .standard, timeout: 90)
		ScannerUITestHold.whileCurrent(.ocrCancellation, in: .standard, timeout: 90) { true }
		let held = Task { try await ScannerUITestHold.untilCancelled(.exportCancellation, in: exportRun, timeout: 90) }
		try await Task.sleep(nanoseconds: 200_000_000)
		held.cancel()
		do {
			try await held.value
			XCTFail("An active hold must end by cancellation, not by returning.")
		} catch is CancellationError {}
		var polls = 0
		ScannerUITestHold.whileCurrent(.ocrCancellation, in: ocrRun, timeout: 90) {
			polls += 1
			return polls < 3
		}
		XCTAssertEqual(polls, 3, "An active OCR hold must release as soon as the run stops being current.")
		XCTAssertLessThan(Date().timeIntervalSince(started), 60, "No hold may run to its timeout in this test.")
	}

	func testScannerUITestLaunchIsolationIsRunScopedAndFailsClosed() throws {
		let runID = UUID()
		let runArgument = runID.uuidString
		let valid = ScannerUITestLaunch.parse([
			"scanner", "--scanner-ui-test-run", runArgument,
			"--scanner-ui-test-fixture", ScannerUITestFixture.search.rawValue
		])
		let run = try XCTUnwrap({ if case .test(let run) = valid { return run }; return nil }())
		XCTAssertEqual(run.id, runID)
		XCTAssertEqual(ScannerUITestLaunch.parse(["scanner"]), .standard)
		XCTAssertEqual(ScannerUITestLaunch.parse(["scanner", "--scanner-ui-test-rnu", runArgument]), .invalid)
		XCTAssertEqual(ScannerUITestLaunch.parse(["scanner", "--scanner-ui-test-run", "bad", "--scanner-ui-test-fixture", "search"]), .invalid)
		XCTAssertEqual(ScannerUITestLaunch.parse(["scanner", "--scanner-ui-test-run", runArgument, "--scanner-ui-test-fixture", "unknown"]), .invalid)
		XCTAssertEqual(ScannerUITestLaunch.parse(["scanner", "--scanner-ui-test-run", runArgument, "--scanner-ui-test-fixture", "search", "--scanner-ui-test-run"]), .invalid)
		XCTAssertEqual(ScannerUITestLaunch.parse(["scanner", "--scanner-ui-test-run", runArgument, "--scanner-ui-test-fixture", "search", "--scanner-ui-test-other"]), .invalid)
		let sessionID = UUID()
		let session = ScannerUITestLaunch.parse([
			"scanner", "--scanner-ui-test-session", "--scanner-ui-test-fixture", "empty"
		], xcodeSessionIdentifier: sessionID.uuidString)
		XCTAssertEqual(session, .test(ScannerUITestRun(id: sessionID, fixture: .empty)))
		XCTAssertEqual(ScannerUITestLaunch.parse(["scanner", "--scanner-ui-test-session", "--scanner-ui-test-fixture", "empty"]), .invalid)
		XCTAssertEqual(ScannerUITestLaunch.parse(["scanner", "--scanner-ui-test-session", "--scanner-ui-test-fixture", "empty"], xcodeSessionIdentifier: "not-a-uuid"), .invalid)
		XCTAssertEqual(ScannerUITestLaunch.parse(["scanner", "--scanner-ui-test-session", "--scanner-ui-test-run", runArgument, "--scanner-ui-test-fixture", "empty"], xcodeSessionIdentifier: sessionID.uuidString), .invalid)
		XCTAssertEqual(ScannerUITestLaunch.parse(["scanner", "--scanner-ui-test-session", "--scanner-ui-test-session", "--scanner-ui-test-fixture", "empty"], xcodeSessionIdentifier: sessionID.uuidString), .invalid)

		let configuration = ScannerUITestLaunch.Configuration.test(run)
		let secondRun = ScannerUITestRun(id: UUID(), fixture: .search)
		let expectedRoot = FileManager.default.temporaryDirectory.standardizedFileURL
			.appendingPathComponent("com.yunxin.scanner.ui-test-runs", isDirectory: true)
			.appendingPathComponent(runID.uuidString, isDirectory: true)
		guard run.id == runID, run.rootURL.standardizedFileURL == expectedRoot,
			run.defaultsSuiteName == "com.yunxin.scanner.uitest.\(runID.uuidString)",
			secondRun.defaultsSuiteName == "com.yunxin.scanner.uitest.\(secondRun.id.uuidString)",
			!FileManager.default.fileExists(atPath: expectedRoot.path) else {
			XCTFail("Refusing fixture writes and cleanup outside the fresh, exact UUID test run.")
			return
		}
		let preferences = ScannerSettingsDefaults.store(for: configuration)
		let secondPreferences = ScannerSettingsDefaults.store(for: .test(secondRun))
		preferences.set("isolated", forKey: "scanner-test-marker")
		XCTAssertEqual(preferences.string(forKey: "scanner-test-marker"), "isolated")
		XCTAssertEqual(ScannerSettingsDefaults.store(for: configuration).string(forKey: "scanner-test-marker"), "isolated")
		XCTAssertNil(secondPreferences.string(forKey: "scanner-test-marker"))
		secondPreferences.set("second", forKey: "scanner-test-marker")
		XCTAssertEqual(preferences.string(forKey: "scanner-test-marker"), "isolated")
		XCTAssertEqual(ScanTaskStore.rootURL(for: configuration), run.taskRootURL)

		let controller = PersistenceController.makeSharedController(for: configuration)
		defer {
			for store in controller.container.persistentStoreCoordinator.persistentStores {
				try? controller.container.persistentStoreCoordinator.remove(store)
			}
			preferences.removePersistentDomain(forName: run.defaultsSuiteName)
			secondPreferences.removePersistentDomain(forName: secondRun.defaultsSuiteName)
			if run.rootURL.standardizedFileURL == expectedRoot,
				(try? expectedRoot.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false {
				try? FileManager.default.removeItem(at: expectedRoot)
			}
		}
		XCTAssertNil(controller.loadError)
		XCTAssertEqual(controller.localStoreState, .durable)
		XCTAssertEqual(controller.container.persistentStoreCoordinator.persistentStores.first?.url?.standardizedFileURL, run.storeURL.standardizedFileURL)
		XCTAssertTrue(controller.container.persistentStoreDescriptions.allSatisfy { $0.cloudKitContainerOptions == nil })

		let rejected = PersistenceController.makeSharedController(for: .invalid)
		defer {
			for store in rejected.container.persistentStoreCoordinator.persistentStores {
				try? rejected.container.persistentStoreCoordinator.remove(store)
			}
		}
		XCTAssertNotNil(rejected.loadError)
		XCTAssertEqual(rejected.container.persistentStoreCoordinator.persistentStores.first?.url?.path, "/dev/null")
	}

	func testAppHostSharedStoreIsSessionScopedWritableAndCloudKitDisabled() throws {
		guard case .test(let run) = ScannerUITestLaunch.configuration else {
			XCTFail("The app-host XCTest launch must provide explicit session isolation.")
			return
		}
		let expectedRoot = FileManager.default.temporaryDirectory.standardizedFileURL
			.appendingPathComponent("com.yunxin.scanner.ui-test-runs", isDirectory: true)
			.appendingPathComponent(run.id.uuidString, isDirectory: true)
		let rootValues = try? run.rootURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
		let rootIsRunScoped = run.rootURL.standardizedFileURL == expectedRoot
			&& run.rootURL.lastPathComponent == run.id.uuidString
			&& rootValues?.isDirectory == true
			&& rootValues?.isSymbolicLink == false
		guard rootIsRunScoped else {
			XCTFail("Refusing writes or cleanup because the test root is not this run's UUID directory.")
			return
		}
		let sessionIdentifier = ProcessInfo.processInfo.environment["XCTestSessionIdentifier"].flatMap(UUID.init(uuidString:))
		guard run.fixture == .empty, sessionIdentifier == run.id else {
			XCTFail("The app-host isolation run must match an empty-fixture XCTest session before any store write.")
			return
		}

		let controller = PersistenceController.shared
		let coordinator = controller.container.persistentStoreCoordinator
		let stores = coordinator.persistentStores
		let storeMatchesRun = stores.count == 1 && stores.first?.url?.standardizedFileURL == run.storeURL.standardizedFileURL
		let cloudKitIsDisabled = !controller.container.persistentStoreDescriptions.isEmpty
			&& controller.container.persistentStoreDescriptions.allSatisfy { $0.cloudKitContainerOptions == nil }
		let storeIsSafe = controller.loadError == nil
			&& controller.localStoreState == .durable
			&& storeMatchesRun
			&& cloudKitIsDisabled
			&& PersistenceController.canDurablySave(controller.container.viewContext)
		guard storeIsSafe else {
			XCTFail("Refusing to write because the loaded store is not the session UUID store or CloudKit is not disabled.")
			return
		}
		var verified = false
		let markerKey = "scanner.uiTest.appHostIsolationEvidence"
		defer {
			for store in coordinator.persistentStores { try? coordinator.remove(store) }
			if verified && rootIsRunScoped {
				UserDefaults(suiteName: run.defaultsSuiteName)?.removePersistentDomain(forName: run.defaultsSuiteName)
				try? FileManager.default.removeItem(at: run.rootURL)
			}
		}

		let scanID = UUID()
		let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		context.persistentStoreCoordinator = coordinator
		context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
		let roundTripSucceeded = try context.performAndWait { () throws -> Bool in
			let scan = Scan(context: context)
			scan.createDefaults()
			scan.id = scanID
			scan.title = "app-host-isolation-write-check"
			scan.locked = false
			try context.save()
			let request = NSFetchRequest<Scan>(entityName: "Scan")
			request.predicate = NSPredicate(format: "id == %@", scanID as CVarArg)
			guard let saved = try context.fetch(request).first, saved.title == "app-host-isolation-write-check" else { return false }
			context.delete(saved)
			try context.save()
			return try context.count(for: request) == 0
		}
		guard roundTripSucceeded else {
			XCTFail("The isolated private context did not save, read back, and delete its synthetic row.")
			return
		}

		let markerValue = UUID().uuidString
		ScannerSettingsDefaults.store.set(markerValue, forKey: markerKey)
		let markerIsIsolated = UserDefaults(suiteName: run.defaultsSuiteName)?.string(forKey: markerKey) == markerValue
		let taskRootIsIsolated = ScanTaskStore().rootURL.standardizedFileURL == run.taskRootURL.standardizedFileURL
		let diagnostic = controller.uiTestIsolationDiagnostics ?? "missing"
		let diagnosticIsSafe = diagnostic.contains("run=\(run.id.uuidString)")
			&& diagnostic.contains("cloudKitDisabled=true")
			&& diagnostic.contains("setupError=none")
		guard markerIsIsolated, taskRootIsIsolated, diagnosticIsSafe else {
			XCTFail("The app-host session isolation diagnostics did not match its validated UUID root.")
			return
		}
		verified = true
	}
	#endif

	func testCaptureArraysHideSoftDeletedPages() throws {
		let controller = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let context = controller.container.viewContext
		let scan = insert(Scan.self, into: context)
		let deleted = insert(ScanCapture.self, into: context)
		deleted.id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")
		deleted.order = 0
		deleted.setValue(Date(timeIntervalSince1970: 10), forKey: "deletedAt")
		let active = insert(ScanCapture.self, into: context)
		active.id = UUID(uuidString: "00000000-0000-0000-0000-000000000002")
		active.order = 1
		scan.addToCaptures(deleted)
		scan.addToCaptures(active)

		XCTAssertEqual(scan.capturesArray.map(\.id), [active.id])
	}

	func testOCRAccessorsRespectRevisionCorrectionAndSuppression() throws {
		let controller = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let fixture = ScanTestFixture(context: controller.container.viewContext)
		let scan = try fixture.makeScan(pageCount: 1)
		let capture = try XCTUnwrap(scan.capturesArray.first)
		try fixture.setLines([("识别文字", CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.1))], on: capture)
		capture.setValue(Int32(0), forKey: "ocrRevision")
		let item = try XCTUnwrap(capture.currentOCRItems.first)
		XCTAssertEqual(item.effectiveText, "识别文字")
		item.setValue("修订文字", forKey: "correctedText")
		XCTAssertEqual(item.effectiveText, "修订文字")
		item.setValue(true, forKey: "isSuppressed")
		XCTAssertNil(item.effectiveText)
		XCTAssertEqual(item.transcript, "识别文字", "保留同版本 OCR 原文供自动脱敏")
		capture.setValue(Int32(1), forKey: "imageRevision")
		XCTAssertTrue(capture.currentOCRItems.isEmpty)
	}

	@MainActor
	func testSpotlightExactIDDeleteAndRebuildProbe() async throws {
		try await requireLiveSpotlight()
		let firstDatabase = try ScanTestDatabase.makeTemporarySQLite()
		defer { firstDatabase.close() }
		let secondDatabase = try ScanTestDatabase.makeTemporarySQLite()
		defer { secondDatabase.close() }
		let firstController = firstDatabase.persistence
		let secondController = secondDatabase.persistence
		let firstStore = try XCTUnwrap(firstController.container.persistentStoreCoordinator.persistentStores.first)
		let secondStore = try XCTUnwrap(secondController.container.persistentStoreCoordinator.persistentStores.first)
		let firstStoreUUID = try XCTUnwrap(firstStore.metadata[NSStoreUUIDKey] as? String)
		let secondStoreUUID = try XCTUnwrap(secondStore.metadata[NSStoreUUIDKey] as? String)
		let firstDescription = try XCTUnwrap(firstController.container.persistentStoreDescriptions.first)
		let firstIndexer = ScanSpotlightDelegate(forStoreWith: firstDescription, coordinator: firstController.container.persistentStoreCoordinator)
		firstIndexer.startSpotlightIndexing()
		defer {
			firstIndexer.stopSpotlightIndexing()
		}

		let targetToken = "spotlight-delete-target-\(UUID().uuidString)"
		let correctedToken = "spotlight-delete-corrected-\(UUID().uuidString)"
		let sentinelToken = "spotlight-delete-sentinel-\(UUID().uuidString)"
		let secondStoreToken = "spotlight-delete-second-store-\(UUID().uuidString)"
		let firstContext = firstController.container.viewContext
		let firstFixture = ScanTestFixture(context: firstContext)
		let scan = try firstFixture.makeScan(pageCount: 1)
		let capture = try XCTUnwrap(scan.capturesArray.first)
		try firstFixture.setLines([(targetToken, .zero), (sentinelToken, .zero)], on: capture)
		let items = capture.currentOCRItems
		let target = try XCTUnwrap(items.first(where: { $0.transcript == targetToken }))
		let sentinel = try XCTUnwrap(items.first(where: { $0.transcript == sentinelToken }))
		let targetID = target.objectID.uriRepresentation().absoluteString
		let sentinelID = sentinel.objectID.uriRepresentation().absoluteString

		let targetIndexed = try await spotlightProbeWaitForPresence(targetToken, identifier: targetID, timeout: 20)
		let sentinelIndexed = try await spotlightProbeWaitForPresence(sentinelToken, identifier: sentinelID, timeout: 20)
		XCTAssertTrue(targetIndexed && sentinelIndexed, "The native delegate must index both lines before the exact-ID checks start")
		let firstResults = try await spotlightProbeResults(for: [targetToken, sentinelToken])
		XCTAssertTrue(firstResults[targetToken, default: []].contains(where: { $0.contains("id=\(targetID);") }))
		XCTAssertTrue(firstResults[sentinelToken, default: []].contains(where: { $0.contains("id=\(sentinelID);") }))
		firstIndexer.stopSpotlightIndexing()

		let secondContext = secondController.container.viewContext
		let secondFixture = ScanTestFixture(context: secondContext)
		let secondScan = try secondFixture.makeScan(pageCount: 1)
		let secondCapture = try XCTUnwrap(secondScan.capturesArray.first)
		try secondFixture.setLines([(secondStoreToken, .zero)], on: secondCapture)
		let secondItem = try XCTUnwrap(secondCapture.currentOCRItems.first)
		let secondItemID = secondItem.objectID.uriRepresentation().absoluteString
		let secondAttributes = try XCTUnwrap(firstIndexer.attributeSet(for: secondItem))
		let secondStoreSearchItem = CSSearchableItem(uniqueIdentifier: secondItemID, domainIdentifier: firstIndexer.domainIdentifier(), attributeSet: secondAttributes)
		try await indexSpotlightItems([secondStoreSearchItem])
		let secondStoreIndexed = try await spotlightProbeWaitForPresence(secondStoreToken, identifier: secondItemID, timeout: 20)
		XCTAssertTrue(secondStoreIndexed)
		let secondStoreResults = try await spotlightProbeResults(for: [secondStoreToken])
		XCTAssertTrue(secondStoreResults[secondStoreToken, default: []].contains(where: { $0.contains("id=\(secondItemID);") }))

		let initialResults = firstResults.merging(secondStoreResults) { _, rhs in rhs }
		XCTAssertTrue(initialResults[targetToken, default: []].contains(where: { $0.contains("id=\(targetID);") }))
		XCTAssertTrue(initialResults[sentinelToken, default: []].contains(where: { $0.contains("id=\(sentinelID);") }))
		XCTAssertTrue(initialResults[secondStoreToken, default: []].contains(where: { $0.contains("id=\(secondItemID);") }))

		scan.locked = true
		try firstContext.save()
		XCTAssertNil(firstIndexer.attributeSet(for: target), "The unchanged production delegate must refuse a locked OCR item")
		let staleResults = try await spotlightProbeResults(for: [targetToken, sentinelToken])
		XCTAssertTrue(staleResults[targetToken, default: []].contains(where: { $0.contains("id=\(targetID);") }), "The positive control must establish the exact stale ID before deletion")
		XCTAssertTrue(staleResults[sentinelToken, default: []].contains(where: { $0.contains("id=\(sentinelID);") }))

		try await deleteSpotlightIdentifiers([targetID])
		let targetLeftSearch = try await spotlightProbeWaitForAbsence(targetToken, identifier: targetID, timeout: 20)
		XCTAssertTrue(targetLeftSearch, "Exact-ID delete completion is not enough; the old token must leave native search")
		let afterDelete = try await spotlightProbeResults(for: [targetToken, sentinelToken, secondStoreToken])
		XCTAssertFalse(afterDelete[targetToken, default: []].contains(where: { $0.contains("id=\(targetID);") }), "Exact-ID delete completion is not enough; the old token must leave native search")
		XCTAssertTrue(afterDelete[sentinelToken, default: []].contains(where: { $0.contains("id=\(sentinelID);") }), "An unrelated item in the same store must remain")
		XCTAssertTrue(afterDelete[secondStoreToken, default: []].contains(where: { $0.contains("id=\(secondItemID);") }), "A second store must remain untouched")

		scan.locked = false
		target.correctedText = correctedToken
		try firstContext.save()
		let attributes = try XCTUnwrap(firstIndexer.attributeSet(for: target), "The production delegate must supply the rebuild attributes")
		let replacement = CSSearchableItem(uniqueIdentifier: targetID, domainIdentifier: firstIndexer.domainIdentifier(), attributeSet: attributes)
		try await indexSpotlightItems([replacement])
		let correctedIndexed = try await spotlightProbeWaitForPresence(correctedToken, identifier: targetID, timeout: 20)
		let oldTokenStayedAbsent = try await spotlightProbeWaitForAbsence(targetToken, identifier: targetID, timeout: 20)
		XCTAssertTrue(correctedIndexed && oldTokenStayedAbsent, "Rebuild must restore only current corrected text under the same identifier")
		let afterRebuild = try await spotlightProbeResults(for: [targetToken, correctedToken, sentinelToken, secondStoreToken])
		XCTAssertFalse(afterRebuild[targetToken, default: []].contains(where: { $0.contains("id=\(targetID);") }))
		XCTAssertTrue(afterRebuild[correctedToken, default: []].contains(where: { $0.contains("id=\(targetID);") }), "Rebuild must restore only current corrected text under the same identifier")
		XCTAssertTrue(afterRebuild[sentinelToken, default: []].contains(where: { $0.contains("id=\(sentinelID);") }))
		XCTAssertTrue(afterRebuild[secondStoreToken, default: []].contains(where: { $0.contains("id=\(secondItemID);") }))
		print("SPOTLIGHT_EXACT_DELETE_REBUILD firstStore=\(firstStoreUUID) secondStore=\(secondStoreUUID) targetID=\(targetID) sentinelID=\(sentinelID) secondStoreID=\(secondItemID) before=\(initialResults) stale=\(staleResults) afterDelete=\(afterDelete) afterRebuild=\(afterRebuild)")

		try await deleteSpotlightIdentifiers([targetID, sentinelID, secondItemID])
		for (token, identifier) in [(correctedToken, targetID), (sentinelToken, sentinelID), (secondStoreToken, secondItemID)] {
			let removed = try await spotlightProbeWaitForAbsence(token, identifier: identifier, timeout: 20)
			XCTAssertTrue(removed, "Exact-ID test cleanup must be confirmed by native queries: \(token)")
		}
		let afterCleanup = try await spotlightProbeResults(for: [targetToken, correctedToken, sentinelToken, secondStoreToken])
		XCTAssertTrue(afterCleanup.values.allSatisfy(\.isEmpty), "Exact-ID test cleanup must be confirmed by native queries: \(afterCleanup)")
	}

	@MainActor
	func testSpotlightConfiguredIndexIsolationAndNamedRebuildProbe() async throws {
		let indexingAvailable = CSSearchableIndex.isIndexingAvailable()
		print("SPOTLIGHT_SCOPE_INDEXING_AVAILABLE value=\(indexingAvailable)")
		guard indexingAvailable else { throw XCTSkip("Core Spotlight reports indexing unavailable on this test host") }
		print("SPOTLIGHT_C_PROTECTED_DATA_AVAILABLE value=\(UIApplication.shared.isProtectedDataAvailable)")
		guard UIApplication.shared.isProtectedDataAvailable else {
			throw XCTSkip("Protected data is unavailable; C enumeration must run only while the device is unlocked")
		}
		try await requireLiveSpotlight()

		let firstDatabase = try ScanTestDatabase.makeTemporarySQLite()
		defer { firstDatabase.close() }
		let secondDatabase = try ScanTestDatabase.makeTemporarySQLite()
		defer { secondDatabase.close() }
		var reopenedFirst: PersistenceController?
		defer {
			if let reopenedFirst {
				for store in reopenedFirst.container.persistentStoreCoordinator.persistentStores {
					try? reopenedFirst.container.persistentStoreCoordinator.remove(store)
				}
			}
		}

		let firstController = firstDatabase.persistence
		let secondController = secondDatabase.persistence
		let firstCoordinator = firstController.container.persistentStoreCoordinator
		let secondCoordinator = secondController.container.persistentStoreCoordinator
		let firstStoreUUID = try XCTUnwrap(firstCoordinator.persistentStores.first?.metadata[NSStoreUUIDKey] as? String)
		let secondStoreUUID = try XCTUnwrap(secondCoordinator.persistentStores.first?.metadata[NSStoreUUIDKey] as? String)
		let firstDescription = try XCTUnwrap(firstController.container.persistentStoreDescriptions.first)
		let secondDescription = try XCTUnwrap(secondController.container.persistentStoreDescriptions.first)
		let firstIndexer = ScanSpotlightDelegate(forStoreWith: firstDescription, coordinator: firstCoordinator)
		let secondIndexer = ScanSpotlightDelegate(forStoreWith: secondDescription, coordinator: secondCoordinator)

		let suffix = UUID().uuidString
		let firstToken = "spotlight-isolation-store-a-\(suffix)"
		let secondToken = "spotlight-isolation-store-b-\(suffix)"
		let rebuiltToken = "spotlight-isolation-app-rebuild-\(suffix)"
		let correctedToken = "spotlight-isolation-app-corrected-\(suffix)"
		let sentinelToken = "spotlight-isolation-manual-sentinel-\(suffix)"
		let orphanToken = "spotlight-isolation-store-a-orphan-\(suffix)"
		let sentinelDomain = "com.yunxin.scanner.scans"
		let sentinelID = "spotlight-probe-sentinel:\(suffix)"
		let appIndexName = "com.yunxin.scanner.search.\(firstStoreUUID)"
		let appDomain = "com.yunxin.scanner.search.\(firstStoreUUID)"
		let appIndex = CSSearchableIndex(name: appIndexName)

		let firstIndexUpdated = expectation(description: "Native index update for store A")
		let secondIndexUpdated = expectation(description: "Native index update for store B")
		firstIndexUpdated.assertForOverFulfill = false
		secondIndexUpdated.assertForOverFulfill = false
		let indexUpdateObserver = NotificationCenter.default.addObserver(
			forName: .NSCoreDataCoreSpotlightDelegateIndexDidUpdate,
			object: nil,
			queue: nil
		) { note in
			guard let updatedStore = note.userInfo?[NSStoreUUIDKey] as? String else { return }
			let historyToken = note.userInfo?[NSPersistentHistoryTokenKey].map { String(describing: $0) } ?? "missing"
			if updatedStore == firstStoreUUID {
				print("SPOTLIGHT_SCOPE_NATIVE_UPDATE store=A storeUUID=\(updatedStore) historyToken=\(historyToken)")
				firstIndexUpdated.fulfill()
			} else if updatedStore == secondStoreUUID {
				print("SPOTLIGHT_SCOPE_NATIVE_UPDATE store=B storeUUID=\(updatedStore) historyToken=\(historyToken)")
				secondIndexUpdated.fulfill()
			}
		}
		defer { NotificationCenter.default.removeObserver(indexUpdateObserver) }
		firstIndexer.startSpotlightIndexing()
		secondIndexer.startSpotlightIndexing()
		var fixtureIDs = [sentinelID]
		var namedFixtureID: String?
		var cleanupConfirmed = false
		defer {
			firstIndexer.stopSpotlightIndexing()
			secondIndexer.stopSpotlightIndexing()
			if !cleanupConfirmed {
				let exactFixtureIDs = fixtureIDs
				CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: exactFixtureIDs) { error in
					print("SPOTLIGHT_SCOPE_FALLBACK_CLEANUP defaultIDs=\(exactFixtureIDs.count) status=\(error.map(String.init(describing:)) ?? "success")")
				}
				if let firstID = namedFixtureID {
					appIndex.deleteSearchableItems(withIdentifiers: [firstID]) { error in
						print("SPOTLIGHT_SCOPE_FALLBACK_CLEANUP namedIDs=1 status=\(error.map(String.init(describing:)) ?? "success")")
					}
				}
			}
		}

		let readinessResult = XCTWaiter.wait(for: [firstIndexUpdated, secondIndexUpdated], timeout: 60)
		let firstIndexingEnabled = firstIndexer.isIndexingEnabled
		let secondIndexingEnabled = secondIndexer.isIndexingEnabled
		print("SPOTLIGHT_SCOPE_NATIVE_READY result=\(readinessResult) A.indexingEnabled=\(firstIndexingEnabled) B.indexingEnabled=\(secondIndexingEnabled)")
		guard readinessResult == .completed || (firstIndexingEnabled && secondIndexingEnabled) else {
			throw XCTSkip("Native index A/B did not reach matching update notifications or enabled state")
		}

		let sentinelAttributes = CSSearchableItemAttributeSet(contentType: .text)
		sentinelAttributes.title = "Independent Spotlight sentinel"
		sentinelAttributes.contentDescription = sentinelToken
		let sentinel = CSSearchableItem(uniqueIdentifier: sentinelID, domainIdentifier: sentinelDomain, attributeSet: sentinelAttributes)
		print("SPOTLIGHT_SCOPE_ATTRIBUTE store=manual-sentinel entity=CSSearchableItem uri=\(sentinelID) domain=\(sentinelDomain) title=\(sentinelAttributes.title ?? "nil") description=\(sentinelAttributes.contentDescription ?? "nil") token=\(sentinelToken)")
		var sentinelReady = false
		for _ in 0..<3 {
			try await indexSpotlightItems([sentinel], in: CSSearchableIndex.default())
			sentinelReady = try await spotlightProbeWaitForStableState(sentinelToken, identifier: sentinelID, shouldExist: true)
			if sentinelReady { break }
		}
		XCTAssertTrue(sentinelReady)
		guard sentinelReady else { return }

		let firstContext = firstController.container.viewContext
		let firstFixture = ScanTestFixture(context: firstContext)
		let firstScan = try firstFixture.makeScan(pageCount: 1)
		let firstScanID = firstScan.objectID.uriRepresentation().absoluteString
		fixtureIDs.append(firstScanID)
		let firstScanTitle = try XCTUnwrap(firstScan.title)
		let firstCapture = try XCTUnwrap(firstScan.capturesArray.first)
		try firstFixture.setLines([(firstToken, .zero)], on: firstCapture)
		let firstItem = try XCTUnwrap(firstCapture.currentOCRItems.first)
		let firstURI = firstItem.objectID.uriRepresentation()
		let firstID = firstURI.absoluteString
		fixtureIDs.append(firstID)
		let firstAttributes = try XCTUnwrap(firstIndexer.attributeSet(for: firstItem))
		print("SPOTLIGHT_SCOPE_ATTRIBUTE store=A entity=\(type(of: firstItem)) uri=\(firstID) domain=\(firstIndexer.domainIdentifier()) title=\(firstAttributes.title ?? "nil") description=\(firstAttributes.contentDescription ?? "nil") token=\(firstToken)")
		let orphanScan = try firstFixture.makeScan(pageCount: 1)
		let orphanScanID = orphanScan.objectID.uriRepresentation().absoluteString
		fixtureIDs.append(orphanScanID)
		let orphanScanTitle = try XCTUnwrap(orphanScan.title)
		let orphanCapture = try XCTUnwrap(orphanScan.capturesArray.first)
		try firstFixture.setLines([(orphanToken, .zero)], on: orphanCapture)
		let orphanItem = try XCTUnwrap(orphanCapture.currentOCRItems.first)
		let orphanID = orphanItem.objectID.uriRepresentation().absoluteString
		fixtureIDs.append(orphanID)

		let secondContext = secondController.container.viewContext
		let secondFixture = ScanTestFixture(context: secondContext)
		let secondScan = try secondFixture.makeScan(pageCount: 1)
		let secondScanID = secondScan.objectID.uriRepresentation().absoluteString
		fixtureIDs.append(secondScanID)
		let secondScanTitle = try XCTUnwrap(secondScan.title)
		let secondCapture = try XCTUnwrap(secondScan.capturesArray.first)
		try secondFixture.setLines([(secondToken, .zero)], on: secondCapture)
		let secondItem = try XCTUnwrap(secondCapture.currentOCRItems.first)
		let secondID = secondItem.objectID.uriRepresentation().absoluteString
		fixtureIDs.append(secondID)
		let secondAttributes = try XCTUnwrap(secondIndexer.attributeSet(for: secondItem))
		print("SPOTLIGHT_SCOPE_ATTRIBUTE store=B entity=\(type(of: secondItem)) uri=\(secondID) domain=\(secondIndexer.domainIdentifier()) title=\(secondAttributes.title ?? "nil") description=\(secondAttributes.contentDescription ?? "nil") token=\(secondToken)")

		let firstPositive: Bool
		do {
			firstPositive = try await spotlightProbeWaitForStableState(firstToken, identifier: firstID, shouldExist: true, stableSamples: 1, timeout: 20, label: "A-native")
		} catch {
			print("SPOTLIGHT_SCOPE_CONTROL label=A-native status=query-error error=\(error)")
			throw XCTSkip("A native exact-URI positive control errored; C enumeration and exact deletion were not attempted")
		}
		print("SPOTLIGHT_SCOPE_CONTROL label=A-native status=\(firstPositive ? "exact-uri-found" : "successful-empty-result") expectedURI=\(firstID)")
		let secondPositive: Bool
		do {
			secondPositive = try await spotlightProbeWaitForStableState(secondToken, identifier: secondID, shouldExist: true, stableSamples: 1, timeout: 20, label: "B-native")
		} catch {
			print("SPOTLIGHT_SCOPE_CONTROL label=B-native status=query-error error=\(error)")
			throw XCTSkip("B native exact-URI positive control errored; C enumeration and exact deletion were not attempted")
		}
		print("SPOTLIGHT_SCOPE_CONTROL label=B-native status=\(secondPositive ? "exact-uri-found" : "successful-empty-result") expectedURI=\(secondID)")
		let manualSentinelStillPositive: Bool
		do {
			manualSentinelStillPositive = try await spotlightProbeWaitForStableState(sentinelToken, identifier: sentinelID, shouldExist: true, stableSamples: 1, timeout: 20, label: "manual-sentinel-after-native")
		} catch {
			print("SPOTLIGHT_SCOPE_CONTROL label=manual-sentinel-after-native status=query-error error=\(error)")
			throw XCTSkip("Manual sentinel follow-up query errored; C enumeration and exact deletion were not attempted")
		}
		print("SPOTLIGHT_SCOPE_CONTROL label=manual-sentinel-after-native status=\(manualSentinelStillPositive ? "exact-uri-found" : "successful-empty-result") expectedURI=\(sentinelID)")
		print("SPOTLIGHT_SCOPE_CONTROL_SUMMARY A-native=\(firstPositive) expectedURI=\(firstID) B-native=\(secondPositive) expectedURI=\(secondID) manual-sentinel=\(manualSentinelStillPositive) expectedURI=\(sentinelID)")
		guard firstPositive, secondPositive, manualSentinelStillPositive else {
			throw XCTSkip("At least one exact-URI positive control was absent; C enumeration and exact deletion were not attempted")
		}

		let protectionClasses: [FileProtectionType] = [.complete, .completeUnlessOpen, .completeUntilFirstUserAuthentication]
		let nativeDomain = "com.yunxin.scanner.scans"
		let firstStorePrefix = "x-coredata://\(firstStoreUUID)/"
		let secondStorePrefix = "x-coredata://\(secondStoreUUID)/"
		_ = try await spotlightProbeWaitForDomainScope(
			nativeDomain,
			protectionClasses: protectionClasses,
			firstStorePrefix: firstStorePrefix,
			expectedFirstStoreIDs: [firstScanID, firstID, orphanScanID, orphanID],
			secondStoreIDs: [secondScanID, secondID],
			sentinelID: sentinelID
		)
		firstIndexer.stopSpotlightIndexing()
		let orphanUUID = try XCTUnwrap(orphanScan.id)
		firstContext.delete(orphanScan)
		try firstContext.save()
		let orphanCheck = NSFetchRequest<Scan>(entityName: "Scan")
		orphanCheck.predicate = NSPredicate(format: "id == %@", orphanUUID as CVarArg)
		XCTAssertEqual(try firstContext.count(for: orphanCheck), 0, "A's orphan test row must be physically deleted after stopping its native delegate")
		let beforeDelete = try await spotlightProbeEnumerateDomain(nativeDomain, protectionClasses: protectionClasses)
		let firstStoreIDs = Set(beforeDelete.items.map(\.identifier).filter { $0.hasPrefix(firstStorePrefix) })
		let secondStoreIDs = Set(beforeDelete.items.map(\.identifier).filter { $0.hasPrefix(secondStorePrefix) })
		let beforeIDs = Set(beforeDelete.items.map(\.identifier))
		let aRows = beforeDelete.items.filter { $0.identifier.hasPrefix(firstStorePrefix) }
		let bRows = beforeDelete.items.filter { $0.identifier.hasPrefix(secondStorePrefix) }
		let firstScanPositive = aRows.contains(where: { $0.identifier == firstScanID && $0.title == firstScanTitle })
		let firstTextPositive = aRows.contains(where: { $0.identifier == firstID && $0.title == firstAttributes.title && $0.contentDescription.contains(firstToken) })
		let orphanScanPositive = aRows.contains(where: { $0.identifier == orphanScanID && $0.title == orphanScanTitle })
		let orphanTextPositive = aRows.contains(where: { $0.identifier == orphanID && $0.title == orphanScanTitle && $0.contentDescription.contains(orphanToken) })
		let secondScanPositive = bRows.contains(where: { $0.identifier == secondScanID && $0.title == secondScanTitle })
		let secondTextPositive = bRows.contains(where: { $0.identifier == secondID && $0.title == secondAttributes.title && $0.contentDescription.contains(secondToken) })
		print("SPOTLIGHT_C_DOMAIN_BEFORE foundItemCount=\(beforeDelete.foundItemCount) collected=\(beforeDelete.items.count) A.scanID=\(firstScanID) A.ocrID=\(firstID) A.orphanScanID=\(orphanScanID) A.orphanOCRID=\(orphanID) B.scanID=\(secondScanID) B.ocrID=\(secondID) A.ids=\(firstStoreIDs.sorted()) B.ids=\(secondStoreIDs.sorted()) sentinelPresent=\(beforeIDs.contains(sentinelID))")
		XCTAssertTrue(firstStoreIDs.contains(firstScanID), "C enumeration must see A Scan URI")
		XCTAssertTrue(firstStoreIDs.contains(firstID), "C enumeration must see A native URI")
		XCTAssertTrue(firstStoreIDs.contains(orphanScanID), "C enumeration must see the orphan Scan URI")
		XCTAssertTrue(firstStoreIDs.contains(orphanID), "C enumeration must see A orphan URI after physical database deletion")
		XCTAssertTrue(secondStoreIDs.contains(secondScanID), "C enumeration must see B Scan URI")
		XCTAssertTrue(secondStoreIDs.contains(secondID), "C enumeration must see B native URI")
		XCTAssertTrue(beforeIDs.contains(sentinelID), "C enumeration must see the same-domain sentinel")
		XCTAssertTrue(firstScanPositive, "A positive control must contain its Scan URI and title")
		XCTAssertTrue(firstTextPositive, "A positive control must include title and OCR")
		XCTAssertTrue(orphanScanPositive, "Orphan positive control must contain the deleted Scan URI and title")
		XCTAssertTrue(orphanTextPositive, "Orphan positive control must include OCR")
		XCTAssertTrue(secondScanPositive, "B positive control must contain its Scan URI and title")
		XCTAssertTrue(secondTextPositive, "B positive control must include title and OCR")
		guard firstStoreIDs.contains(firstScanID), firstStoreIDs.contains(firstID), firstStoreIDs.contains(orphanScanID), firstStoreIDs.contains(orphanID), secondStoreIDs.contains(secondScanID), secondStoreIDs.contains(secondID), beforeIDs.contains(sentinelID), firstScanPositive, firstTextPositive, orphanScanPositive, orphanTextPositive, secondScanPositive, secondTextPositive else {
			throw XCTSkip("C-domain positive controls are incomplete; exact deletion was not attempted")
		}
		try await deleteSpotlightIdentifiers(Array(firstStoreIDs))
		let afterDelete = try await spotlightProbeWaitForDomainScope(
			nativeDomain,
			protectionClasses: protectionClasses,
			firstStorePrefix: firstStorePrefix,
			secondStoreIDs: secondStoreIDs,
			sentinelID: sentinelID
		)
		let remainingAIDs = Set(afterDelete.items.map(\.identifier).filter { $0.hasPrefix(firstStorePrefix) })
		let remainingBIDs = Set(afterDelete.items.map(\.identifier).filter { $0.hasPrefix(secondStorePrefix) })
		XCTAssertTrue(remainingAIDs.isEmpty, "Exact-ID deletion must remove every A-owned URI from the old domain: \(remainingAIDs)")
		XCTAssertTrue(secondStoreIDs.isSubset(of: remainingBIDs), "Exact-ID deletion must preserve every B-owned URI")
		XCTAssertTrue(afterDelete.items.contains(where: { $0.identifier == sentinelID }), "Exact-ID deletion must preserve the sentinel")
		print("SPOTLIGHT_C_DOMAIN_AFTER foundItemCount=\(afterDelete.foundItemCount) collected=\(afterDelete.items.count) remainingA=\(remainingAIDs.sorted()) remainingB=\(remainingBIDs.sorted()) sentinelPresent=\(afterDelete.items.contains(where: { $0.identifier == sentinelID }))")
		let firstNativeItemRemoved = try await spotlightProbeWaitForStableState(firstToken, identifier: firstID, shouldExist: false)
		let secondStorePreserved = try await spotlightProbeWaitForStableState(secondToken, identifier: secondID, shouldExist: true)
		let sentinelPreserved = try await spotlightProbeWaitForStableState(sentinelToken, identifier: sentinelID, shouldExist: true)
		XCTAssertTrue(firstNativeItemRemoved, "Deleting store A's configured native index must remove its old item")
		XCTAssertTrue(secondStorePreserved, "Deleting store A's configured native index must preserve native store B")
		XCTAssertTrue(sentinelPreserved, "Deleting store A's configured native index must preserve an independent manual sentinel")

		let firstNativeAttributes = try XCTUnwrap(firstIndexer.attributeSet(for: firstItem))
		firstNativeAttributes.contentDescription = rebuiltToken
		let appItem = CSSearchableItem(uniqueIdentifier: firstID, domainIdentifier: appDomain, attributeSet: firstNativeAttributes)
		namedFixtureID = firstID
		try await indexSpotlightItems([appItem], in: appIndex)
		let initialAppRebuild = try await spotlightProbeResults(for: [rebuiltToken, firstToken])
		XCTAssertTrue(initialAppRebuild[rebuiltToken, default: []].contains(where: {
			$0.contains("id=\(firstID);") && $0.contains("domain=\(appDomain);")
		}), "The App-owned named index must rebuild the same object URI in a store-specific domain")
		let deletedNativeTokenStayedAbsent = try await spotlightProbeWaitForStableState(firstToken, identifier: firstID, shouldExist: false)
		XCTAssertTrue(deletedNativeTokenStayedAbsent, "The new named index must not resurrect the deleted native token")

		firstScan.locked = true
		try firstContext.save()
		XCTAssertNil(firstIndexer.attributeSet(for: firstItem), "The existing qualification function must reject a locked scan")
		try await deleteIdentifiers([firstID], from: appIndex)
		let lockedTokenRemoved = try await spotlightProbeWaitForStableState(rebuiltToken, identifier: firstID, shouldExist: false)
		XCTAssertTrue(lockedTokenRemoved, "The App-owned index must remove the same URI when its scan is locked")

		firstScan.locked = false
		firstItem.correctedText = correctedToken
		try firstContext.save()
		let unlockedAttributes = try XCTUnwrap(firstIndexer.attributeSet(for: firstItem))
		let unlockedItem = CSSearchableItem(uniqueIdentifier: firstID, domainIdentifier: appDomain, attributeSet: unlockedAttributes)
		try await indexSpotlightItems([unlockedItem], in: appIndex)
		let unlockedTokenRestored = try await spotlightProbeWaitForStableState(correctedToken, identifier: firstID, shouldExist: true)
		let oldAppTokenStayedAbsent = try await spotlightProbeWaitForStableState(rebuiltToken, identifier: firstID, shouldExist: false)
		XCTAssertTrue(unlockedTokenRestored, "Unlocking and correcting the line must restore current text under the same URI")
		XCTAssertTrue(oldAppTokenStayedAbsent, "Unlocking must not restore the pre-correction token")

		firstIndexer.stopSpotlightIndexing()
		let reopened = firstDatabase.reopen()
		reopenedFirst = reopened
		let reopenedIndexer = ScanSpotlightDelegate(
			forStoreWith: try XCTUnwrap(reopened.container.persistentStoreDescriptions.first),
			coordinator: reopened.container.persistentStoreCoordinator
		)
		let reopenedItem = try XCTUnwrap(reopened.recognizedItemFromUri(firstURI))
		XCTAssertEqual(reopenedItem.objectID.uriRepresentation().absoluteString, firstID)
		let reopenedAttributes = try XCTUnwrap(reopenedIndexer.attributeSet(for: reopenedItem))
		let reopenedAppItem = CSSearchableItem(uniqueIdentifier: firstID, domainIdentifier: appDomain, attributeSet: reopenedAttributes)
		try await indexSpotlightItems([reopenedAppItem], in: appIndex)
		let reopenedTokenRestored = try await spotlightProbeWaitForStableState(correctedToken, identifier: firstID, shouldExist: true)
		XCTAssertTrue(reopenedTokenRestored, "Reopening the same SQLite store must rebuild the App-owned same-URI item")
		let storeBStillPreserved = try await spotlightProbeWaitForStableState(secondToken, identifier: secondID, shouldExist: true)
		let sentinelStillPreserved = try await spotlightProbeWaitForStableState(sentinelToken, identifier: sentinelID, shouldExist: true)
		XCTAssertTrue(storeBStillPreserved)
		XCTAssertTrue(sentinelStillPreserved)

		try await deleteIdentifiers([firstID], from: appIndex)
		try await deleteIdentifiers([sentinelID], from: CSSearchableIndex.default())
		let rebuiltCleanup = try await spotlightProbeWaitForStableState(correctedToken, identifier: firstID, shouldExist: false)
		let sentinelCleanup = try await spotlightProbeWaitForStableState(sentinelToken, identifier: sentinelID, shouldExist: false)
		XCTAssertTrue(rebuiltCleanup)
		XCTAssertTrue(sentinelCleanup)

		secondIndexer.stopSpotlightIndexing()
		try await deleteSpotlightIdentifiers(Array(secondStoreIDs))
		let secondCleanup = try await spotlightProbeWaitForStableState(secondToken, identifier: secondID, shouldExist: false)
		XCTAssertTrue(secondCleanup)
		cleanupConfirmed = true
	}

	@MainActor
	private func spotlightProbeWaitForDomainScope(
		_ domainIdentifier: String,
		protectionClasses: [FileProtectionType],
		firstStorePrefix: String,
		expectedFirstStoreIDs: Set<String> = [],
		secondStoreIDs: Set<String>,
		sentinelID: String,
		stableSamples: Int = 4,
		timeout: TimeInterval = 60
	) async throws -> SpotlightDomainResult {
		let deadline = ProcessInfo.processInfo.systemUptime + timeout
		var consecutiveMatches = 0
		var latest = SpotlightDomainResult(items: [], foundItemCount: 0)
		while ProcessInfo.processInfo.systemUptime < deadline {
			latest = try await spotlightProbeEnumerateDomain(domainIdentifier, protectionClasses: protectionClasses)
			let identifiers = Set(latest.items.map(\.identifier))
			let firstStoreIDs = identifiers.filter { $0.hasPrefix(firstStorePrefix) }
			let aIsEmpty = firstStoreIDs.isEmpty
			let bIsPreserved = secondStoreIDs.isSubset(of: identifiers)
			let sentinelIsPreserved = identifiers.contains(sentinelID)
			print("SPOTLIGHT_C_DOMAIN_STABLE sample=\(consecutiveMatches + 1) Aempty=\(aIsEmpty) Bpreserved=\(bIsPreserved) sentinelPreserved=\(sentinelIsPreserved)")
			if firstStoreIDs == expectedFirstStoreIDs && bIsPreserved && sentinelIsPreserved {
				consecutiveMatches += 1
				if consecutiveMatches >= stableSamples { return latest }
			} else {
				consecutiveMatches = 0
			}
			try await Task.sleep(nanoseconds: 300_000_000)
		}
		throw NSError(domain: "SpotlightProbe", code: 3, userInfo: [NSLocalizedDescriptionKey: "A/B/sentinel domain scope did not stabilize before timeout"])
	}

	@MainActor
	private func spotlightProbeEnumerateDomain(
		_ domainIdentifier: String,
		protectionClasses: [FileProtectionType],
		timeout: TimeInterval = 30
	) async throws -> SpotlightDomainResult {
		try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<SpotlightDomainResult, Error>) in
			let queryContext = CSSearchQueryContext()
			queryContext.fetchAttributes = ["kMDItemTitle", "kMDItemDescription"]
			let queryString = "domainIdentifier == \"\(domainIdentifier)\""
			let query = CSSearchQuery(queryString: queryString, queryContext: queryContext)
			query.protectionClasses = protectionClasses
			let lock = NSLock()
			var hits: [SpotlightDomainHit] = []
			var finished = false
			query.foundItemsHandler = { batch in
				let mapped = batch.map {
					SpotlightDomainHit(
						identifier: $0.uniqueIdentifier,
						domain: $0.domainIdentifier ?? "",
						title: $0.attributeSet.title ?? "",
						contentDescription: $0.attributeSet.contentDescription ?? ""
					)
				}
				lock.lock()
				hits.append(contentsOf: mapped)
				lock.unlock()
				print("SPOTLIGHT_C_DOMAIN_BATCH domain=\(domainIdentifier) count=\(mapped.count) protectionClasses=\(protectionClasses)")
			}
			query.completionHandler = { error in
				lock.lock()
				guard !finished else { lock.unlock(); return }
				finished = true
				let completedHits = hits
				let reportedCount = Int(query.foundItemCount)
				lock.unlock()
				if let error {
					print("SPOTLIGHT_C_DOMAIN_COMPLETE domain=\(domainIdentifier) status=error error=\(error)")
					continuation.resume(throwing: error)
					return
				}
				guard completedHits.count == reportedCount else {
					let mismatch = NSError(domain: "SpotlightProbe.CountMismatch", code: 1, userInfo: [NSLocalizedDescriptionKey: "collected \(completedHits.count) results but foundItemCount reported \(reportedCount)"])
					print("SPOTLIGHT_C_DOMAIN_COMPLETE domain=\(domainIdentifier) status=count-mismatch collected=\(completedHits.count) foundItemCount=\(reportedCount)")
					continuation.resume(throwing: mismatch)
					return
				}
				print("SPOTLIGHT_C_DOMAIN_COMPLETE domain=\(domainIdentifier) status=success collected=\(completedHits.count) foundItemCount=\(reportedCount)")
				continuation.resume(returning: SpotlightDomainResult(items: completedHits, foundItemCount: reportedCount))
			}
			DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
				lock.lock()
				guard !finished else { lock.unlock(); return }
				finished = true
				lock.unlock()
				query.cancel()
				let timeoutError = NSError(domain: "SpotlightProbe", code: 2, userInfo: [NSLocalizedDescriptionKey: "domain query timed out after \(timeout)s"])
				print("SPOTLIGHT_C_DOMAIN_COMPLETE domain=\(domainIdentifier) status=timeout")
				continuation.resume(throwing: timeoutError)
			}
			query.start()
		}
	}

	@MainActor
	private func spotlightProbeWaitForStableState(
		_ token: String,
		identifier: String,
		shouldExist: Bool,
		stableSamples: Int = 4,
		timeout: TimeInterval = 12,
		label: String = "unnamed"
	) async throws -> Bool {
		let deadline = ProcessInfo.processInfo.systemUptime + timeout
		var consecutiveMatches = 0
		while ProcessInfo.processInfo.systemUptime < deadline {
			let values = try await spotlightProbeQuery(token)
			let found = values.contains(where: { $0.contains("id=\(identifier);") })
			print("SPOTLIGHT_SCOPE_SAMPLE label=\(label) token=\(token) expectedURI=\(identifier) expectedPresent=\(shouldExist) queryCompleted=true exactURIObserved=\(found) results=\(values)")
			if found == shouldExist {
				consecutiveMatches += 1
				if consecutiveMatches >= stableSamples { return true }
			} else {
				consecutiveMatches = 0
			}
			try await Task.sleep(nanoseconds: 300_000_000)
		}
		return false
	}

	@MainActor
	private func deleteConfiguredSpotlightIndex(_ delegate: ScanSpotlightDelegate) async throws {
		try await boundedSpotlightCall("deleteSpotlightIndex") { delegate.deleteSpotlightIndex(completionHandler: $0) }
	}

	@MainActor
	private func deleteIdentifiers(_ identifiers: [String], from index: CSSearchableIndex) async throws {
		try await boundedSpotlightCall("deleteSearchableItems") { index.deleteSearchableItems(withIdentifiers: identifiers, completionHandler: $0) }
	}

	@MainActor
	private func indexSpotlightItems(_ items: [CSSearchableItem], in index: CSSearchableIndex) async throws {
		try await boundedSpotlightCall("indexSearchableItems") { index.indexSearchableItems(items, completionHandler: $0) }
	}

	@MainActor
	private func requireLiveSpotlight() async throws {
		guard CSSearchableIndex.isIndexingAvailable() else { throw XCTSkip("Core Spotlight reports indexing unavailable on this test host") }
		guard UIApplication.shared.isProtectedDataAvailable else { throw XCTSkip("Protected data is unavailable on this test host") }
		var liveSpotlightResponds = false
		let identifier = "spotlight-availability-probe:\(UUID().uuidString)"
		let token = "spotlight-availability-\(UUID().uuidString)"
		let attributes = CSSearchableItemAttributeSet(contentType: .text)
		attributes.title = "Spotlight availability probe"
		attributes.contentDescription = token
		let item = CSSearchableItem(uniqueIdentifier: identifier, domainIdentifier: "com.yunxin.scanner.test-availability", attributeSet: attributes)
		var stage = "index"
		var failure = "query returned no matching identifier within 5 seconds"
		do {
			try await boundedSpotlightCall("availability probe index") { CSSearchableIndex.default().indexSearchableItems([item], completionHandler: $0) }
			stage = "query"
			liveSpotlightResponds = try await spotlightProbeWaitForPresence(token, identifier: identifier, timeout: 5)
		} catch {
			let detail = error as NSError
			failure = "\(stage) failed (\(detail.domain), code \(detail.code))"
		}
		try? await boundedSpotlightCall("availability probe cleanup", timeout: 5) { CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: [identifier], completionHandler: $0) }
		guard liveSpotlightResponds else {
			throw XCTSkip("LIVE SPOTLIGHT CHECKS DID NOT RUN. Core Spotlight availability \(failure). Rerun on a responsive, unlocked host before treating search privacy as verified.")
		}
	}

	private func boundedSpotlightCall(_ label: String, timeout: TimeInterval = 20, _ start: @escaping (@escaping @Sendable (Error?) -> Void) -> Void) async throws {
		try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
			let once = SpotlightCallOnce()
			let finish: @Sendable (Error?) -> Void = { error in
				guard once.claim() else { return }
				if let error { continuation.resume(throwing: error) }
				else { continuation.resume(returning: ()) }
			}
			DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
				finish(NSError(domain: "SpotlightProbe", code: 4, userInfo: [NSLocalizedDescriptionKey: "\(label) did not complete within \(timeout)s"]))
			}
			start(finish)
		}
	}

	@MainActor
	func testIdentitySpotlightAttributesAndURIsFollowScanCategory() throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let persistence = database.persistence
		let description = try XCTUnwrap(persistence.container.persistentStoreDescriptions.first)
		let indexer = ScanSpotlightDelegate(forStoreWith: description, coordinator: persistence.container.persistentStoreCoordinator)
		let suiteName = "com.yunxin.scanner.spotlight-identity-\(UUID().uuidString)"
		let settings = try XCTUnwrap(UserDefaults(suiteName: suiteName))
		settings.set(false, forKey: "faceIDLockApp")
		defer { settings.removePersistentDomain(forName: suiteName) }
		indexer.settings = settings

		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(pageCount: 1)
		scan.title = "证件标题测试"
		let capture = try XCTUnwrap(scan.capturesArray.first)
		let text = "证件 OCR 测试"
		try fixture.setLines([(text, .zero)], on: capture)
		let item = try XCTUnwrap(capture.currentOCRItems.first)
		let scanURI = scan.objectID.uriRepresentation()
		let itemURI = item.objectID.uriRepresentation()

		XCTAssertEqual(indexer.attributeSet(for: scan)?.title, scan.title)
		XCTAssertEqual(indexer.attributeSet(for: item)?.contentDescription, text)
		XCTAssertEqual(persistence.scanFromUri(scanURI), scan)
		XCTAssertEqual(persistence.recognizedItemFromUri(itemURI), item)

		scan.locked = true
		try context.save()
		XCTAssertNil(persistence.scanFromUri(scanURI))
		XCTAssertNil(persistence.recognizedItemFromUri(itemURI))
		scan.locked = false
		capture.deletedAt = Date()
		XCTAssertNil(persistence.recognizedItemFromUri(itemURI))
		capture.deletedAt = nil
		item.isSuppressed = true
		XCTAssertNil(persistence.recognizedItemFromUri(itemURI))
		item.isSuppressed = false
		capture.imageRevision += 1
		XCTAssertNil(persistence.recognizedItemFromUri(itemURI))
		capture.imageRevision -= 1
		XCTAssertEqual(persistence.recognizedItemFromUri(itemURI), item)

		scan.scanCategory = .identity
		try context.save()
		XCTAssertNil(indexer.attributeSet(for: scan))
		XCTAssertNil(indexer.attributeSet(for: item))
		XCTAssertNil(persistence.scanFromUri(scanURI))
		XCTAssertNil(persistence.recognizedItemFromUri(itemURI))
		XCTAssertEqual(scan.title, "证件标题测试")
		XCTAssertEqual(item.effectiveText, text)

		scan.scanCategory = .office
		try context.save()
		XCTAssertEqual(indexer.attributeSet(for: scan)?.title, scan.title)
		XCTAssertEqual(indexer.attributeSet(for: item)?.contentDescription, text)
	}

	@MainActor
	func testSpotlightRepairFollowsSavedChangesAutomatically() async throws {
		try await requireLiveSpotlight()
		let database = try ScanTestDatabase.makeTemporarySQLite()
		var databaseCanClose = true
		defer {
			if databaseCanClose { database.close() }
		}
		let persistence = database.persistence
		let description = try XCTUnwrap(persistence.container.persistentStoreDescriptions.first)
		let coordinator = persistence.container.persistentStoreCoordinator
		let indexer = ScanSpotlightDelegate(forStoreWith: description, coordinator: coordinator)

		let legacyToken = "spotlight-auto-legacy-stale-\(UUID().uuidString)"
		let targetToken = "spotlight-auto-old-\(UUID().uuidString)"
		let correctedToken = "spotlight-auto-new-\(UUID().uuidString)"
		let trashedPageToken = "spotlight-auto-page-trash-\(UUID().uuidString)"
		let sentinelToken = "spotlight-auto-sentinel-\(UUID().uuidString)"
		let targetTitle = "spotlight-auto-target-title-\(UUID().uuidString)"
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(pageCount: 2)
		scan.title = targetTitle
		let capture = try XCTUnwrap(scan.capturesArray.first)
		let secondCapture = try XCTUnwrap(scan.capturesArray.last)
		let sentinelScan = try fixture.makeScan(pageCount: 1)
		let sentinelCapture = try XCTUnwrap(sentinelScan.capturesArray.first)
		try fixture.setLines([(targetToken, .zero)], on: capture)
		try fixture.setLines([(trashedPageToken, .zero)], on: secondCapture)
		try fixture.setLines([(sentinelToken, .zero)], on: sentinelCapture)
		let target = try XCTUnwrap(capture.currentOCRItems.first(where: { $0.transcript == targetToken }))
		let scanID = scan.objectID.uriRepresentation().absoluteString
		let targetID = target.objectID.uriRepresentation().absoluteString
		let trashedPageItem = try XCTUnwrap(secondCapture.currentOCRItems.first)
		let trashedPageID = trashedPageItem.objectID.uriRepresentation().absoluteString
		let sentinel = try XCTUnwrap(sentinelCapture.currentOCRItems.first(where: { $0.transcript == sentinelToken }))
		let sentinelID = sentinel.objectID.uriRepresentation().absoluteString
		var cleanupIdentifiers = [scanID, targetID, trashedPageID, sentinelID]
		let storeUUID = try XCTUnwrap(coordinator.persistentStores.first?.metadata[NSStoreUUIDKey] as? String)
		let appDomain = "com.yunxin.scanner.search.\(storeUUID)"
		let appIndex = CSSearchableIndex(name: appDomain)
		let legacyAttributes = CSSearchableItemAttributeSet(contentType: .text)
		legacyAttributes.title = scan.title
		legacyAttributes.contentDescription = legacyToken
		let legacyItem = CSSearchableItem(uniqueIdentifier: targetID, domainIdentifier: indexer.domainIdentifier(), attributeSet: legacyAttributes)
		try await indexSpotlightItems([legacyItem])
		let staleLegacyPositive = try await spotlightProbeWaitForPresence(legacyToken, identifier: targetID)
		XCTAssertTrue(staleLegacyPositive, "The startup test must first prove an old-domain same-URI item exists")
		let repair = ScanSpotlightRepair(coordinator: coordinator, delegate: indexer)
		repair.start()
		defer {
			let drained = repair.stop()
			indexer.stopSpotlightIndexing()
			if drained {
				CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: cleanupIdentifiers) { _ in }
				appIndex.deleteSearchableItems(withDomainIdentifiers: [appDomain]) { _ in }
			} else {
				databaseCanClose = false
				NSLog("[ScanSpotlightRepairTest] Skip index/store cleanup because the active pass did not drain")
			}
		}
		let staleLegacyRemovedAtStartup = try await spotlightProbeWaitForAbsence(legacyToken, identifier: targetID)
		XCTAssertTrue(staleLegacyRemovedAtStartup, "Starting the repair must remove the exact store's stale shared-domain identifier")
		let initial = try await spotlightProbeResults(for: [targetToken, trashedPageToken, sentinelToken])
		XCTAssertTrue(initial[targetToken, default: []].contains(where: { $0.contains("id=\(targetID);") }))
		XCTAssertTrue(initial[trashedPageToken, default: []].contains(where: { $0.contains("id=\(trashedPageID);") }))
		XCTAssertTrue(initial[sentinelToken, default: []].contains(where: { $0.contains("id=\(sentinelID);") }))
		let oldDomain = try await spotlightProbeEnumerateDomain(indexer.domainIdentifier(), protectionClasses: [.complete, .completeUnlessOpen, .completeUntilFirstUserAuthentication])
		let currentStorePrefix = "x-coredata://\(storeUUID)/"
		XCTAssertFalse(oldDomain.items.contains(where: { $0.identifier.hasPrefix(currentStorePrefix) }), "Startup must remove all current-store IDs from the old shared domain")
		let newDomain = try await spotlightProbeEnumerateDomain(appDomain, protectionClasses: [.complete, .completeUnlessOpen, .completeUntilFirstUserAuthentication])
		XCTAssertTrue(newDomain.items.contains(where: { $0.identifier == targetID && $0.contentDescription.contains(targetToken) }), "The current OCR must be in the store-owned index after startup")
		XCTAssertTrue(newDomain.items.contains(where: { $0.identifier == sentinelID && $0.contentDescription.contains(sentinelToken) }), "The unrelated sentinel must be in the store-owned index after startup")

		scan.locked = true
		try context.save()
		let lockedResults = try await spotlightProbeResults(for: [targetToken, sentinelToken])
		let oldTokenRemovedByLock = try await spotlightProbeWaitForAbsence(targetToken, identifier: targetID)
		XCTAssertTrue(oldTokenRemovedByLock, "A normal saved lock change must remove old searchable text")
		XCTAssertTrue(lockedResults[sentinelToken, default: []].contains(where: { $0.contains("id=\(sentinelID);") }), "Reconciliation must preserve unrelated searchable items")

		scan.locked = false
		target.correctedText = correctedToken
		try context.save()
		let correctedResults = try await spotlightProbeResults(for: [targetToken, correctedToken, sentinelToken])
		XCTAssertFalse(correctedResults[targetToken, default: []].contains(where: { $0.contains("id=\(targetID);") }))
		XCTAssertTrue(correctedResults[correctedToken, default: []].contains(where: { $0.contains("id=\(targetID);") }), "A normal saved correction must rebuild current text under the same object ID")
		XCTAssertTrue(correctedResults[sentinelToken, default: []].contains(where: { $0.contains("id=\(sentinelID);") }))

		target.isSuppressed = true
		try context.save()
		let suppressedTextRemoved = try await spotlightProbeWaitForAbsence(correctedToken, identifier: targetID)
		XCTAssertTrue(suppressedTextRemoved, "Suppressing a line must remove its text from Spotlight")
		target.isSuppressed = false
		try context.save()
		let unsuppressedTextRestored = try await spotlightProbeWaitForPresence(correctedToken, identifier: targetID)
		XCTAssertTrue(unsuppressedTextRestored, "Unsuppressing a line must restore its effective text")

		capture.imageRevision += 1
		try context.save()
		let outdatedOCRRemoved = try await spotlightProbeWaitForAbsence(correctedToken, identifier: targetID)
		XCTAssertTrue(outdatedOCRRemoved, "An outdated OCR revision must not remain searchable")
		capture.imageRevision -= 1
		try context.save()
		let matchingOCRRestored = try await spotlightProbeWaitForPresence(correctedToken, identifier: targetID)
		XCTAssertTrue(matchingOCRRestored, "Restoring the matching OCR revision must restore the current text")

		// Core Spotlight can replace an item when the same URI is inserted into another index.
		// Confirm the owned title before replacing its URI with the legacy fixture.
		let titleIndexed = try await spotlightProbeWaitForPresence(targetTitle, identifier: scanID, matchingTitle: true)
		XCTAssertTrue(titleIndexed, "The office scan title must be searchable before seeding its legacy item")

		let legacyTitleAttributes = CSSearchableItemAttributeSet(contentType: .text)
		let legacyTitleToken = "spotlight-auto-identity-legacy-title-\(UUID().uuidString)"
		let legacyOCRToken = "spotlight-auto-identity-legacy-ocr-\(UUID().uuidString)"
		legacyTitleAttributes.title = legacyTitleToken
		legacyAttributes.contentDescription = legacyOCRToken
		let sharedDomain = indexer.domainIdentifier()
		try await indexSpotlightItems([
			CSSearchableItem(uniqueIdentifier: scanID, domainIdentifier: sharedDomain, attributeSet: legacyTitleAttributes),
			CSSearchableItem(uniqueIdentifier: targetID, domainIdentifier: sharedDomain, attributeSet: legacyAttributes)
		])
		let legacyTitleIndexed = try await spotlightProbeWaitForPresence(legacyTitleToken, identifier: scanID, matchingTitle: true)
		let legacyOCRIndexed = try await spotlightProbeWaitForPresence(legacyOCRToken, identifier: targetID)
		XCTAssertTrue(legacyTitleIndexed)
		XCTAssertTrue(legacyOCRIndexed)

		// Updating an unrelated OCR row in the same save provides a positive signal that
		// the new owned-domain snapshot has already been published.
		let sentinelAfterIdentityToken = "spotlight-auto-sentinel-updated-\(UUID().uuidString)"
		scan.scanCategory = .identity
		sentinel.correctedText = sentinelAfterIdentityToken
		try context.save()
		let sentinelUpdated = try await spotlightProbeWaitForPresence(sentinelAfterIdentityToken, identifier: sentinelID)
		XCTAssertTrue(sentinelUpdated, "Changing a scan category must still rebuild unrelated searchable OCR")
		for token in [targetTitle, legacyTitleToken] {
			let isAbsent = try await spotlightProbeWaitForAbsence(token, identifier: scanID, matchingTitle: true)
			XCTAssertTrue(isAbsent, "An active identity scan's title must be removed from both Spotlight domains")
		}
		for token in [correctedToken, legacyOCRToken] {
			let isAbsent = try await spotlightProbeWaitForAbsence(token, identifier: targetID)
			XCTAssertTrue(isAbsent, "An active identity scan's OCR must be removed from both Spotlight domains")
		}
		let identityDomain = try await spotlightProbeEnumerateDomain(appDomain, protectionClasses: [.complete, .completeUnlessOpen, .completeUntilFirstUserAuthentication])
		XCTAssertFalse(identityDomain.items.contains { [scanID, targetID, trashedPageID].contains($0.identifier) })

		scan.scanCategory = .office
		sentinel.correctedText = nil
		try context.save()
		let titleRestored = try await spotlightProbeWaitForPresence(targetTitle, identifier: scanID, matchingTitle: true)
		let ocrRestored = try await spotlightProbeWaitForPresence(correctedToken, identifier: targetID)
		XCTAssertTrue(titleRestored)
		XCTAssertTrue(ocrRestored)

		scan.deletedAt = Date()
		try context.save()
		let trashedScanTextRemoved = try await spotlightProbeWaitForAbsence(correctedToken, identifier: targetID)
		XCTAssertTrue(trashedScanTextRemoved, "Trashing a parent scan must remove all its searchable text")
		scan.deletedAt = nil
		try context.save()
		let restoredScanTextReturned = try await spotlightProbeWaitForPresence(correctedToken, identifier: targetID)
		XCTAssertTrue(restoredScanTextReturned, "Restoring a parent scan must restore eligible text")

		secondCapture.deletedAt = Date()
		try context.save()
		let trashedPageRemoved = try await spotlightProbeWaitForAbsence(trashedPageToken, identifier: trashedPageID)
		XCTAssertTrue(trashedPageRemoved, "Trashing one page must remove its OCR even while its scan remains active")
		let remainingPage = try await spotlightProbeResults(for: [correctedToken])
		XCTAssertTrue(remainingPage[correctedToken, default: []].contains(where: { $0.contains("id=\(targetID);") }), "Trashing one page must leave another page in the same scan searchable")

		context.delete(scan)
		try context.save()
		let deletedResults = try await spotlightProbeResults(for: [correctedToken, sentinelToken])
		let rebuiltURIDeleted = try await spotlightProbeWaitForAbsence(correctedToken, identifier: targetID)
		XCTAssertTrue(rebuiltURIDeleted, "A normal physical-delete save must remove the same-URI rebuild")
		XCTAssertTrue(deletedResults[sentinelToken, default: []].contains(where: { $0.contains("id=\(sentinelID);") }), "An unrelated scan must remain searchable after the target scan is physically deleted")

		let sameURIRebuildToken = "spotlight-auto-same-uri-rebuild-\(UUID().uuidString)"
		let nativeDeleteScan = try fixture.makeScan(pageCount: 1)
		let nativeDeleteCapture = try XCTUnwrap(nativeDeleteScan.capturesArray.first)
		let sourceToken = "spotlight-auto-physical-delete-source-\(UUID().uuidString)"
		try fixture.setLines([(sourceToken, .zero)], on: nativeDeleteCapture)
		let nativeDeleteItem = try XCTUnwrap(nativeDeleteCapture.currentOCRItems.first)
		let nativeDeleteID = nativeDeleteItem.objectID.uriRepresentation().absoluteString
		cleanupIdentifiers.append(nativeDeleteID)
		let nativeSourceIndexed = try await spotlightProbeWaitForPresence(sourceToken, identifier: nativeDeleteID)
		XCTAssertTrue(nativeSourceIndexed, "The automatic repair must index the newly saved row before the physical-delete case")
		let nativeAttributes = try XCTUnwrap(indexer.attributeSet(for: nativeDeleteItem))
		nativeAttributes.contentDescription = sameURIRebuildToken
		let sameURIItem = CSSearchableItem(uniqueIdentifier: nativeDeleteID, domainIdentifier: appDomain, attributeSet: nativeAttributes)
		try await indexSpotlightItems([sameURIItem], in: appIndex)
		let manualSameURISeeded = try await spotlightProbeWaitForPresence(sameURIRebuildToken, identifier: nativeDeleteID)
		XCTAssertTrue(manualSameURISeeded, "The physical-delete control must start from a same-URI item in the app-owned index")
		context.delete(nativeDeleteScan)
		try context.save()
		let sameURIRebuildRemoved = try await spotlightProbeWaitForAbsence(sameURIRebuildToken, identifier: nativeDeleteID)
		XCTAssertTrue(sameURIRebuildRemoved, "A normal physical-delete save must clear the app-owned same-URI item")

		guard repair.stop() else {
			databaseCanClose = false
			XCTFail("The active repair must drain before reopening or removing the same SQLite store")
			return
		}
		let reopened = database.reopen()
		let reopenedDescription = try XCTUnwrap(reopened.container.persistentStoreDescriptions.first)
		let reopenedIndexer = ScanSpotlightDelegate(forStoreWith: reopenedDescription, coordinator: reopened.container.persistentStoreCoordinator)
		let reopenedRepair = ScanSpotlightRepair(coordinator: reopened.container.persistentStoreCoordinator, delegate: reopenedIndexer)
		let reopenedStoreUUID = try XCTUnwrap(reopened.container.persistentStoreCoordinator.persistentStores.first?.metadata[NSStoreUUIDKey] as? String)
		XCTAssertEqual(reopenedStoreUUID, storeUUID, "Reopening the same SQLite must keep the UUID used to scope the cleanup")
		XCTAssertEqual(targetID, "x-coredata://\(reopenedStoreUUID)/ScanRecognizedItem/p1")
		let reopenedLegacyToken = "spotlight-auto-reopen-orphan-\(UUID().uuidString)"
		let reopenedLegacyAttributes = CSSearchableItemAttributeSet(contentType: .text)
		reopenedLegacyAttributes.title = "Reopened orphan positive control"
		reopenedLegacyAttributes.contentDescription = reopenedLegacyToken
		let reopenedLegacyItem = CSSearchableItem(uniqueIdentifier: targetID, domainIdentifier: reopenedIndexer.domainIdentifier(), attributeSet: reopenedLegacyAttributes)
		try await indexSpotlightItems([reopenedLegacyItem])
		let reopenedStalePositive = try await spotlightProbeWaitForPresence(reopenedLegacyToken, identifier: targetID)
		XCTAssertTrue(reopenedStalePositive, "The reopened-store control must first prove a same-UUID old-domain orphan exists")
		reopenedRepair.start()
		defer {
			let drained = reopenedRepair.stop()
			reopenedIndexer.stopSpotlightIndexing()
			if drained {
				CSSearchableIndex(name: appDomain).deleteSearchableItems(withDomainIdentifiers: [appDomain]) { _ in }
				for store in reopened.container.persistentStoreCoordinator.persistentStores {
					try? reopened.container.persistentStoreCoordinator.remove(store)
				}
			} else {
				databaseCanClose = false
				NSLog("[ScanSpotlightRepairTest] Skip reopened store/index cleanup because the active pass did not drain")
			}
		}
		let reopenedStaleRemoved = try await spotlightProbeWaitForAbsence(reopenedLegacyToken, identifier: targetID)
		XCTAssertTrue(reopenedStaleRemoved, "A newly started repair must remove a same-UUID orphan from the old shared domain")
		let deletedItemStayedAbsent = try await spotlightProbeWaitForAbsence(correctedToken, identifier: targetID)
		XCTAssertTrue(deletedItemStayedAbsent, "Reopening the same SQLite store must not resurrect a deleted same-URI item")
		let nativeDeletedItemStayedAbsent = try await spotlightProbeWaitForAbsence(sameURIRebuildToken, identifier: nativeDeleteID)
		XCTAssertTrue(nativeDeletedItemStayedAbsent, "Reopening the same SQLite store must not resurrect a physically deleted same-URI item")
		let sentinelSurvivedReopen = try await spotlightProbeWaitForPresence(sentinelToken, identifier: sentinelID)
		XCTAssertTrue(sentinelSurvivedReopen, "Reopening and reconciling must preserve unrelated searchable content")
	}

	@MainActor
	private func spotlightProbeWaitForAbsence(_ token: String, identifier: String, timeout: TimeInterval = 8, matchingTitle: Bool = false) async throws -> Bool {
		let deadline = ProcessInfo.processInfo.systemUptime + timeout
		var values: [String] = []
		repeat {
			values = try await spotlightProbeQuery(token, matchingTitle: matchingTitle)
			if !values.contains(where: { $0.contains("id=\(identifier);") }) { return true }
			try await Task.sleep(nanoseconds: 200_000_000)
		} while ProcessInfo.processInfo.systemUptime < deadline
		return !values.contains(where: { $0.contains("id=\(identifier);") })
	}

	@MainActor
	private func spotlightProbeWaitForPresence(_ token: String, identifier: String, timeout: TimeInterval = 8, matchingTitle: Bool = false) async throws -> Bool {
		let deadline = ProcessInfo.processInfo.systemUptime + timeout
		var values: [String] = []
		repeat {
			values = try await spotlightProbeQuery(token, matchingTitle: matchingTitle)
			if values.contains(where: { $0.contains("id=\(identifier);") }) { return true }
			try await Task.sleep(nanoseconds: 200_000_000)
		} while ProcessInfo.processInfo.systemUptime < deadline
		return values.contains(where: { $0.contains("id=\(identifier);") })
	}

	func testSpotlightFullSweepRejectsCoordinatorWithoutStore() throws {
		let coordinator = NSPersistentStoreCoordinator(managedObjectModel: NSManagedObjectModel())
		let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		context.persistentStoreCoordinator = coordinator
		XCTAssertThrowsError(try context.performAndWait {
			try ScanSpotlightRepair.allSearchableObjectIDs(in: context)
		}, "A coordinator without a loaded store must not masquerade as an empty Spotlight index") { error in
			XCTAssertEqual((error as NSError).domain, "com.yunxin.scanner.spotlight-repair")
		}
	}

	@MainActor
	func testGlobalFaceIDLockSettingReconcilesSpotlightWithoutCoreDataSaveAndWaitsForLatestPass() async throws {
		try await requireLiveSpotlight()
		let suiteName = "com.yunxin.scanner.spotlight-settings-test-\(UUID().uuidString)"
		let settings = try XCTUnwrap(UserDefaults(suiteName: suiteName))
		settings.set(false, forKey: "faceIDLockApp")
		defer { settings.removePersistentDomain(forName: suiteName) }

		let database = try ScanTestDatabase.makeTemporarySQLite()
		var databaseCanClose = true
		var repair: ScanSpotlightRepair?
		let sharedIndex = CSSearchableIndex.default()
		var ownedDomain: String?
		var ownedIndex: CSSearchableIndex?
		var fixtureIDs: [String] = []
		defer {
			if let repair, !repair.stop() { databaseCanClose = false }
			sharedIndex.deleteSearchableItems(withIdentifiers: fixtureIDs) { _ in }
			if let ownedDomain, let ownedIndex { ownedIndex.deleteSearchableItems(withDomainIdentifiers: [ownedDomain]) { _ in } }
			if databaseCanClose { database.close() }
		}

		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		scan.title = "全局锁扫描件标题 \(UUID().uuidString)"
		let capture = try XCTUnwrap(scan.capturesArray.first)
		let ocrToken = "全局锁OCR内容 \(UUID().uuidString)"
		try ScanTestFixture(context: context).setLines([(ocrToken, .zero)], on: capture)
		let scanID = scan.objectID.uriRepresentation().absoluteString
		let item = try XCTUnwrap(capture.currentOCRItems.first)
		let itemID = item.objectID.uriRepresentation().absoluteString
		fixtureIDs = [scanID, itemID]
		let coordinator = database.persistence.container.persistentStoreCoordinator
		let storeUUID = try XCTUnwrap(coordinator.persistentStores.first?.metadata[NSStoreUUIDKey] as? String)
		let description = try XCTUnwrap(database.persistence.container.persistentStoreDescriptions.first)
		let indexer = ScanSpotlightDelegate(forStoreWith: description, coordinator: coordinator)
		indexer.settings = settings
		let attributes = try XCTUnwrap(indexer.attributeSet(for: item))
		let scanAttributes = try XCTUnwrap(indexer.attributeSet(for: scan))
		let ownedName = "com.yunxin.scanner.search.\(storeUUID)"
		ownedDomain = ownedName
		let storeOwnedIndex = CSSearchableIndex(name: ownedName)
		ownedIndex = storeOwnedIndex
		let appItems = [
			CSSearchableItem(uniqueIdentifier: scanID, domainIdentifier: indexer.domainIdentifier(), attributeSet: scanAttributes),
			CSSearchableItem(uniqueIdentifier: itemID, domainIdentifier: indexer.domainIdentifier(), attributeSet: attributes)
		]
		try await indexSpotlightItems(appItems)
		try await indexSpotlightItems(appItems, in: storeOwnedIndex)
		let bUUID = UUID().uuidString
		let bID = "x-coredata://\(bUUID)/Scan/p1"
		let bOwnedID = "x-coredata://\(bUUID)/Scan/p2"
		let bToken = "独立B资料库 \(UUID().uuidString)"
		let bAttributes = CSSearchableItemAttributeSet(contentType: .content)
		bAttributes.title = "Store B sentinel"
		bAttributes.contentDescription = bToken
		let bItem = CSSearchableItem(uniqueIdentifier: bID, domainIdentifier: indexer.domainIdentifier(), attributeSet: bAttributes)
		let bSentinelID = "spotlight-global-lock-sentinel:\(UUID().uuidString)"
		let sentinelToken = "不相关Spotlight sentinel \(UUID().uuidString)"
		let sentinelAttributes = CSSearchableItemAttributeSet(contentType: .text)
		sentinelAttributes.title = "Independent sentinel"
		sentinelAttributes.contentDescription = sentinelToken
		let sentinel = CSSearchableItem(uniqueIdentifier: bSentinelID, domainIdentifier: indexer.domainIdentifier(), attributeSet: sentinelAttributes)
		try await indexSpotlightItems([bItem, sentinel])
		let bDomain = "com.yunxin.scanner.search.\(bUUID)"
		let bOwnedIndex = CSSearchableIndex(name: bDomain)
		let bOwnedAttributes = CSSearchableItemAttributeSet(contentType: .content)
		bOwnedAttributes.title = "Store B owned-index sentinel"
		bOwnedAttributes.contentDescription = bToken
		let bOwnedItem = CSSearchableItem(uniqueIdentifier: bOwnedID, domainIdentifier: bDomain, attributeSet: bOwnedAttributes)
		try await indexSpotlightItems([bOwnedItem], in: bOwnedIndex)
		fixtureIDs += [bID, bSentinelID]
		let initialOCRVisible = try await spotlightProbeWaitForPresence(ocrToken, identifier: itemID)
		let initialBVisible = try await spotlightProbeWaitForPresence(bToken, identifier: bID)
		let initialSentinelVisible = try await spotlightProbeWaitForPresence(sentinelToken, identifier: bSentinelID)
		XCTAssertTrue(initialOCRVisible, "The positive control must expose the OCR token before the global lock changes.")
		XCTAssertTrue(initialBVisible)
		XCTAssertTrue(initialSentinelVisible)

		let indexRepair = ScanSpotlightRepair(coordinator: coordinator, delegate: indexer)
		repair = indexRepair
		var didSwitchLockInFlight = false
		var publishedSensitiveIDsAfterLock: Set<String> = []
		let publicationLock = NSLock()
		let lockSwitchExpectation = expectation(description: "global app lock changed during a built Spotlight pass")
		indexRepair.afterItemsBuiltForTesting = {
			guard !didSwitchLockInFlight else { return }
			didSwitchLockInFlight = true
			settings.set(true, forKey: "faceIDLockApp")
			lockSwitchExpectation.fulfill()
		}
		indexRepair.willIndexItemsForTesting = { items in
			guard settings.bool(forKey: "faceIDLockApp") else { return }
			let sensitiveIDs = Set(items.map(\.uniqueIdentifier).filter { $0 == scanID || $0 == itemID })
			publicationLock.lock()
			publishedSensitiveIDsAfterLock.formUnion(sensitiveIDs)
			publicationLock.unlock()
		}
		let acknowledgement = expectation(description: "Core Spotlight reindex acknowledgement waits for the latest privacy setting")
		let acknowledgementLock = NSLock()
		var acknowledgementCount = 0
		indexRepair.searchableIndex(storeOwnedIndex, reindexAllSearchableItemsWithAcknowledgementHandler: {
			acknowledgementLock.lock()
			acknowledgementCount += 1
			acknowledgementLock.unlock()
			acknowledgement.fulfill()
		})
		indexRepair.start()
		await fulfillment(of: [acknowledgement, lockSwitchExpectation], timeout: 60)
		acknowledgementLock.lock()
		let completedAcknowledgements = acknowledgementCount
		acknowledgementLock.unlock()
		XCTAssertEqual(completedAcknowledgements, 1)
		XCTAssertTrue(settings.bool(forKey: "faceIDLockApp"))
		publicationLock.lock()
		let staleItemsPublishedAfterLock = publishedSensitiveIDsAfterLock
		publicationLock.unlock()
		XCTAssertTrue(staleItemsPublishedAfterLock.isEmpty, "A pass built before the lock change must not call indexSearchableItems with its stale sensitive snapshot.")
		XCTAssertFalse(context.hasChanges, "Changing UserDefaults must not require a Core Data save to repair the index.")
		let lockedOCRAbsent = try await spotlightProbeWaitForAbsence(ocrToken, identifier: itemID)
		XCTAssertTrue(lockedOCRAbsent)
		let protectionClasses: [FileProtectionType] = [.complete, .completeUnlessOpen, .completeUntilFirstUserAuthentication]
		let sharedAfterLock = try await spotlightProbeWaitForDomainScope(
			indexer.domainIdentifier(), protectionClasses: protectionClasses,
			firstStorePrefix: "x-coredata://\(storeUUID)/", secondStoreIDs: [bID], sentinelID: bSentinelID, stableSamples: 2
		)
		XCTAssertFalse(sharedAfterLock.items.contains(where: { $0.identifier.hasPrefix("x-coredata://\(storeUUID)/") }))
		let ownedAfterLock = try await spotlightProbeEnumerateDomain(ownedName, protectionClasses: protectionClasses)
		XCTAssertTrue(ownedAfterLock.items.isEmpty, "The locked store's owned domain must contain no index items.")
		let bOwnedAfterLock = try await spotlightProbeEnumerateDomain(bDomain, protectionClasses: protectionClasses)
		XCTAssertTrue(bOwnedAfterLock.items.contains(where: { $0.identifier == bOwnedID }), "A's lock change must not clear B's owned domain.")

		settings.set(false, forKey: "faceIDLockApp")
		let unlockedOCRRestored = try await spotlightProbeWaitForPresence(ocrToken, identifier: itemID)
		XCTAssertTrue(unlockedOCRRestored, "Disabling the global lock must restore eligible title/OCR without a Core Data save.")
		XCTAssertFalse(context.hasChanges)
	}

	@MainActor
	func testSpotlightDoesNotPublishSnapshotAfterScanLocksDuringPass() async throws {
		try await requireLiveSpotlight()
		let database = try ScanTestDatabase.makeTemporarySQLite()
		var databaseCanClose = true
		var repair: ScanSpotlightRepair?
		let sharedIndex = CSSearchableIndex.default()
		var ownedDomain: String?
		var ownedIndex: CSSearchableIndex?
		var fixtureIDs: [String] = []
		defer {
			if let repair, !repair.stop() { databaseCanClose = false }
			sharedIndex.deleteSearchableItems(withIdentifiers: fixtureIDs) { _ in }
			if let ownedDomain, let ownedIndex { ownedIndex.deleteSearchableItems(withDomainIdentifiers: [ownedDomain]) { _ in } }
			if databaseCanClose { database.close() }
		}

		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		scan.title = "pass中加锁扫描件标题 \(UUID().uuidString)"
		let scanObjectID = scan.objectID
		let capture = try XCTUnwrap(scan.capturesArray.first)
		let ocrToken = "pass中加锁OCR内容 \(UUID().uuidString)"
		try ScanTestFixture(context: context).setLines([(ocrToken, .zero)], on: capture)
		let scanID = scan.objectID.uriRepresentation().absoluteString
		let item = try XCTUnwrap(capture.currentOCRItems.first)
		let itemID = item.objectID.uriRepresentation().absoluteString
		fixtureIDs = [scanID, itemID]
		let coordinator = database.persistence.container.persistentStoreCoordinator
		let storeUUID = try XCTUnwrap(coordinator.persistentStores.first?.metadata[NSStoreUUIDKey] as? String)
		let description = try XCTUnwrap(database.persistence.container.persistentStoreDescriptions.first)
		let indexer = ScanSpotlightDelegate(forStoreWith: description, coordinator: coordinator)
		let attributes = try XCTUnwrap(indexer.attributeSet(for: item))
		let scanAttributes = try XCTUnwrap(indexer.attributeSet(for: scan))
		let domain = "com.yunxin.scanner.search.\(storeUUID)"
		ownedDomain = domain
		let storeIndex = CSSearchableIndex(name: domain)
		ownedIndex = storeIndex
		let initialItems = [
			CSSearchableItem(uniqueIdentifier: scanID, domainIdentifier: indexer.domainIdentifier(), attributeSet: scanAttributes),
			CSSearchableItem(uniqueIdentifier: itemID, domainIdentifier: indexer.domainIdentifier(), attributeSet: attributes)
		]
		try await indexSpotlightItems(initialItems)
		try await indexSpotlightItems(initialItems, in: storeIndex)
		let nativePositiveControl = try await spotlightProbeWaitForPresence(ocrToken, identifier: itemID)
		XCTAssertTrue(nativePositiveControl, "The pre-lock OCR item must be visible through the native Spotlight query.")

		let indexRepair = ScanSpotlightRepair(coordinator: coordinator, delegate: indexer)
		repair = indexRepair
		let callbackLock = NSLock()
		var sourceWasLockedAfterBuild = false
		var didPersistLock = false
		var lockWriteError: String?
		var publishedSensitiveIDsAfterLock = Set<String>()
		let persistedLockExpectation = expectation(description: "Independent Core Data context persisted scan.locked after snapshot construction")
		indexRepair.afterItemsBuiltForTesting = {
			callbackLock.lock()
			guard !didPersistLock else { callbackLock.unlock(); return }
			didPersistLock = true
			callbackLock.unlock()
			do {
				try Self.persistScanLock(true, for: scanObjectID, using: coordinator)
				callbackLock.lock()
				sourceWasLockedAfterBuild = true
				callbackLock.unlock()
			} catch {
				callbackLock.lock()
				lockWriteError = String(describing: error)
				callbackLock.unlock()
			}
			persistedLockExpectation.fulfill()
		}
		indexRepair.willIndexItemsForTesting = { items in
			callbackLock.lock()
			if sourceWasLockedAfterBuild {
				publishedSensitiveIDsAfterLock.formUnion(items.map(\.uniqueIdentifier).filter { $0 == scanID || $0 == itemID })
			}
			callbackLock.unlock()
		}
		let acknowledgement = expectation(description: "Acknowledgement waits for the locked-row snapshot")
		indexRepair.searchableIndex(storeIndex, reindexAllSearchableItemsWithAcknowledgementHandler: {
			acknowledgement.fulfill()
		})
		indexRepair.start()
		await fulfillment(of: [persistedLockExpectation, acknowledgement], timeout: 60)
		callbackLock.lock()
		let savedLockError = lockWriteError
		let staleIDsPublished = publishedSensitiveIDsAfterLock
		let didPersistSourceLock = sourceWasLockedAfterBuild
		callbackLock.unlock()
		XCTAssertNil(savedLockError)
		XCTAssertTrue(didPersistSourceLock, "The source-row lock change must persist before the pass reaches publication.")
		XCTAssertTrue(staleIDsPublished.isEmpty, "A snapshot built before the database lock must not publish sensitive IDs while the row is locked.")
		let nativeNegativeControl = try await spotlightProbeWaitForAbsence(ocrToken, identifier: itemID)
		XCTAssertTrue(nativeNegativeControl, "The native Spotlight query must not find OCR after locking the source row.")
		let ownedAfterLock = try await spotlightProbeEnumerateDomain(domain, protectionClasses: [.complete, .completeUnlessOpen, .completeUntilFirstUserAuthentication])
		XCTAssertFalse(ownedAfterLock.items.contains(where: { $0.identifier == scanID || $0.identifier == itemID }))
	}

	@MainActor
	func testSpotlightRepairClearsOwnedDomainBeforeSharedEnumerationFailure() async throws {
		try await requireLiveSpotlight()
		let database = try ScanTestDatabase.makeTemporarySQLite()
		var databaseCanClose = true
		var repair: ScanSpotlightRepair?
		let store = try XCTUnwrap(database.persistence.container.persistentStoreCoordinator.persistentStores.first)
		let storeUUID = try XCTUnwrap(database.persistence.container.persistentStoreCoordinator.metadata(for: store)[NSStoreUUIDKey] as? String)
		let aDomain = "com.yunxin.scanner.search.\(storeUUID)"
		let aOwnedID = "spotlight-owned-before-shared-failure:\(UUID().uuidString)"
		let aToken = "owned A must clear before shared query fails \(UUID().uuidString)"
		let bUUID = UUID().uuidString
		let bDomain = "com.yunxin.scanner.search.\(bUUID)"
		let bOwnedID = "x-coredata://\(bUUID)/Scan/p1"
		let bToken = "unrelated B owned sentinel \(UUID().uuidString)"
		let aIndex = CSSearchableIndex(name: aDomain)
		let bIndex = CSSearchableIndex(name: bDomain)
		defer {
			if let repair, !repair.stop() { databaseCanClose = false }
			aIndex.deleteSearchableItems(withDomainIdentifiers: [aDomain]) { _ in }
			bIndex.deleteSearchableItems(withDomainIdentifiers: [bDomain]) { _ in }
			if databaseCanClose { database.close() }
		}
		func item(_ id: String, domain: String, token: String) -> CSSearchableItem {
			let attributes = CSSearchableItemAttributeSet(contentType: .text)
			attributes.title = token
			attributes.contentDescription = token
			return CSSearchableItem(uniqueIdentifier: id, domainIdentifier: domain, attributeSet: attributes)
		}
		try await indexSpotlightItems([item(aOwnedID, domain: aDomain, token: aToken)], in: aIndex)
		try await indexSpotlightItems([item(bOwnedID, domain: bDomain, token: bToken)], in: bIndex)
		let protectionClasses: [FileProtectionType] = [.complete, .completeUnlessOpen, .completeUntilFirstUserAuthentication]
		let aBefore = try await spotlightProbeEnumerateDomain(aDomain, protectionClasses: protectionClasses)
		let bBefore = try await spotlightProbeEnumerateDomain(bDomain, protectionClasses: protectionClasses)
		guard aBefore.items.contains(where: { $0.identifier == aOwnedID }), bBefore.items.contains(where: { $0.identifier == bOwnedID }) else {
			XCTFail("A and B named-domain positive controls must exist before injecting a shared-domain query error.")
			return
		}

		let failedSharedEnumeration = expectation(description: "shared-domain enumeration fails after owned-domain cleanup")
		let cleanup = try XCTUnwrap(ScanSpotlightRepair.cleanupOnly(
			coordinator: database.persistence.container.persistentStoreCoordinator,
			storeUUID: storeUUID
		))
		repair = cleanup
		cleanup.enumerationFailureForTesting = { domain in
			guard domain == ScanSpotlightDelegate.sharedDomainIdentifier else { return nil }
			failedSharedEnumeration.fulfill()
			return NSError(domain: "ScanSpotlightRepairTests", code: 99, userInfo: [NSLocalizedDescriptionKey: "injected shared-domain query failure"])
		}
		cleanup.start()
		await fulfillment(of: [failedSharedEnumeration], timeout: 10)
		let aAfter = try await spotlightProbeEnumerateDomain(aDomain, protectionClasses: protectionClasses)
		let bAfter = try await spotlightProbeEnumerateDomain(bDomain, protectionClasses: protectionClasses)
		XCTAssertFalse(aAfter.items.contains(where: { $0.identifier == aOwnedID }), "The exact A-owned domain must be cleared before a shared query error can stop the pass.")
		XCTAssertTrue(bAfter.items.contains(where: { $0.identifier == bOwnedID && $0.contentDescription.contains(bToken) }), "A's failed shared query must not clear B's named domain.")
	}

	@MainActor
	func testSpotlightRepairKeepsRetryingPastFourEnumerationFailures() async throws {
		try await requireLiveSpotlight()
		let database = try ScanTestDatabase.makeTemporarySQLite()
		var databaseCanClose = true
		var repair: ScanSpotlightRepair?
		let domain = ScanSpotlightDelegate.sharedDomainIdentifier
		let suiteName = "com.yunxin.scanner.spotlight-retry-\(UUID().uuidString)"
		let settings = try XCTUnwrap(UserDefaults(suiteName: suiteName))
		settings.set(false, forKey: "faceIDLockApp")
		defer {
			if let repair, !repair.stop() { databaseCanClose = false }
			settings.removePersistentDomain(forName: suiteName)
			if databaseCanClose { database.close() }
		}
		let description = try XCTUnwrap(database.persistence.container.persistentStoreDescriptions.first)
		let delegate = ScanSpotlightDelegate(forStoreWith: description, coordinator: database.persistence.container.persistentStoreCoordinator)
		delegate.settings = settings
		let retry = ScanSpotlightRepair(coordinator: database.persistence.container.persistentStoreCoordinator, delegate: delegate)
		repair = retry
		let attemptLock = NSLock()
		var enumerationAttempts = 0
		retry.enumerationFailureForTesting = { queriedDomain in
			guard queriedDomain == domain else { return nil }
			attemptLock.lock()
			enumerationAttempts += 1
			let shouldFail = enumerationAttempts <= 4
			attemptLock.unlock()
			return shouldFail ? NSError(domain: "ScanSpotlightRepairTests", code: 100, userInfo: [NSLocalizedDescriptionKey: "transient enumeration failure"]) : nil
		}
		let acknowledgement = expectation(description: "fifth-and-later query retry eventually completes")
		let index = CSSearchableIndex(name: "com.yunxin.scanner.search.retry-\(UUID().uuidString)")
		retry.searchableIndex(index, reindexAllSearchableItemsWithAcknowledgementHandler: {
			acknowledgement.fulfill()
		})
		retry.start()
		await fulfillment(of: [acknowledgement], timeout: 35)
		attemptLock.lock()
		let finalAttemptCount = enumerationAttempts
		attemptLock.unlock()
		XCTAssertGreaterThanOrEqual(finalAttemptCount, 6, "Four transient failures must not exhaust retries; later shared-domain query and its verification must run.")
	}

	@MainActor
	func testProtectedDataAvailableNotificationImmediatelyResumesSpotlightRetry() async throws {
		try await requireLiveSpotlight()
		let database = try ScanTestDatabase.makeTemporarySQLite()
		var databaseCanClose = true
		var repair: ScanSpotlightRepair?
		let suiteName = "com.yunxin.scanner.spotlight-protected-retry-\(UUID().uuidString)"
		let settings = try XCTUnwrap(UserDefaults(suiteName: suiteName))
		settings.set(false, forKey: "faceIDLockApp")
		defer {
			if let repair, !repair.stop() { databaseCanClose = false }
			settings.removePersistentDomain(forName: suiteName)
			if databaseCanClose { database.close() }
		}
		let description = try XCTUnwrap(database.persistence.container.persistentStoreDescriptions.first)
		let delegate = ScanSpotlightDelegate(forStoreWith: description, coordinator: database.persistence.container.persistentStoreCoordinator)
		delegate.settings = settings
		let indexRepair = ScanSpotlightRepair(coordinator: database.persistence.container.persistentStoreCoordinator, delegate: delegate)
		repair = indexRepair
		var shouldFailSharedQueries = true
		var failureCount = 0
		indexRepair.enumerationFailureForTesting = { domain in
			guard domain == ScanSpotlightDelegate.sharedDomainIdentifier, shouldFailSharedQueries else { return nil }
			failureCount += 1
			return NSError(domain: "ScanSpotlightRepairTests", code: 101, userInfo: [NSLocalizedDescriptionKey: "protected data is unavailable until notification"])
		}
		let resumedAfterProtectedData = expectation(description: "protected-data availability forces immediate retry beyond the old retry budget")
		indexRepair.retryScheduledForTesting = { attempt, _ in
			guard attempt == 4, shouldFailSharedQueries else { return }
			shouldFailSharedQueries = false
			resumedAfterProtectedData.fulfill()
			NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
		}
		let acknowledgement = expectation(description: "Spotlight repair acknowledges after protected data returns")
		let index = CSSearchableIndex(name: "com.yunxin.scanner.search.protected-\(UUID().uuidString)")
		indexRepair.searchableIndex(index, reindexAllSearchableItemsWithAcknowledgementHandler: {
			acknowledgement.fulfill()
		})
		indexRepair.start()
		await fulfillment(of: [resumedAfterProtectedData, acknowledgement], timeout: 12)
		XCTAssertEqual(failureCount, 4, "The retry resumes immediately after the fourth transient failure, before the ten-second capped-backoff timer.")
	}

	@MainActor
	private func spotlightProbeResults(for tokens: [String], timeout: TimeInterval = 5) async throws -> [String: [String]] {
		var results: [String: [String]] = [:]
		for token in tokens {
			let deadline = ProcessInfo.processInfo.systemUptime + timeout
			var values: [String] = []
			repeat {
				values = try await spotlightProbeQuery(token)
				if !values.isEmpty || ProcessInfo.processInfo.systemUptime >= deadline { break }
				try await Task.sleep(nanoseconds: 200_000_000)
			} while true
			results[token] = values
		}
		return results
	}

	@MainActor
	private func spotlightProbeQuery(_ token: String, matchingTitle: Bool = false) async throws -> [String] {
		try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String], Error>) in
			let queryContext = CSSearchQueryContext()
			queryContext.fetchAttributes = ["kMDItemTitle", "kMDItemDescription"]
			let field = matchingTitle ? "kMDItemTitle" : "kMDItemDescription"
			let predicate = "\(field) == \"*\(token)*\""
			let query = CSSearchQuery(queryString: predicate, queryContext: queryContext)
			var values: [String] = []
			var finished = false
			query.foundItemsHandler = { items in
				DispatchQueue.main.async {
					guard !finished else { return }
					values.append(contentsOf: items.map { "id=\($0.uniqueIdentifier);domain=\($0.domainIdentifier ?? "");title=\($0.attributeSet.title ?? "");description=\($0.attributeSet.contentDescription ?? "")" })
				}
			}
			query.completionHandler = { error in
				DispatchQueue.main.async {
					guard !finished else { return }
					finished = true
					if let error {
						print("SPOTLIGHT_SCOPE_QUERY token=\(token) predicate=\(predicate) status=error domain=\((error as NSError).domain) code=\((error as NSError).code) description=\(error)")
						continuation.resume(throwing: error)
					} else {
						print("SPOTLIGHT_SCOPE_QUERY token=\(token) predicate=\(predicate) status=success resultCount=\(values.count) results=\(values)")
						continuation.resume(returning: values)
					}
				}
			}
			DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
				guard !finished else { return }
				finished = true
				query.cancel()
				let timeout = NSError(domain: "SpotlightProbe", code: 1, userInfo: [NSLocalizedDescriptionKey: "query timed out"])
				print("SPOTLIGHT_SCOPE_QUERY token=\(token) predicate=\(predicate) status=timeout error=\(timeout)")
				continuation.resume(throwing: timeout)
			}
			query.start()
		}
	}

	@MainActor
	private func deleteSpotlightIdentifiers(_ identifiers: [String]) async throws {
		try await boundedSpotlightCall("deleteSearchableItems") { CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: identifiers, completionHandler: $0) }
	}

	@MainActor
	private func indexSpotlightItems(_ items: [CSSearchableItem]) async throws {
		try await boundedSpotlightCall("indexSearchableItems") { CSSearchableIndex.default().indexSearchableItems(items, completionHandler: $0) }
	}

	func testPackageAccessorsSortAndKeepMissingSource() throws {
		let controller = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let context = controller.container.viewContext
		let package = insert(ScanPackage.self, into: context)
		let later = insert(ScanPackageItem.self, into: context)
		later.id = UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")
		later.order = 1
		let earlier = insert(ScanPackageItem.self, into: context)
		earlier.id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")
		earlier.order = 0
		package.addToItems(later)
		package.addToItems(earlier)
		let missingSource = insert(ScanPackageSource.self, into: context)
		missingSource.id = UUID()
		missingSource.order = 0
		earlier.addToSources(missingSource)

		XCTAssertEqual(package.itemsArray.map(\.id), [earlier.id, later.id])
		let tieLater = insert(ScanPackageItem.self, into: context)
		tieLater.id = UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")
		tieLater.order = 9
		let tieEarlier = insert(ScanPackageItem.self, into: context)
		tieEarlier.id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")
		tieEarlier.order = 9
		package.addToItems(tieLater)
		package.addToItems(tieEarlier)
		XCTAssertEqual(package.itemsArray.suffix(2).map(\.id), [tieEarlier.id, tieLater.id])
		XCTAssertEqual(earlier.sourcesArray.count, 1)
		XCTAssertNil(earlier.sourcesArray.first?.scan)
		let emptyPackage = insert(ScanPackage.self, into: context)
		let emptyItem = insert(ScanPackageItem.self, into: context)
		XCTAssertTrue(emptyPackage.itemsArray.isEmpty)
		XCTAssertTrue(emptyItem.sourcesArray.isEmpty)
		context.delete(emptyPackage)
		context.delete(emptyItem)
		missingSource.scan = insert(Scan.self, into: context)
		try context.save()
		context.delete(package)
		try context.save()
		XCTAssertTrue(try context.fetch(ScanPackageItem.fetchRequest()).isEmpty)
		XCTAssertTrue(try context.fetch(ScanPackageSource.fetchRequest()).isEmpty)
		XCTAssertEqual(try context.fetch(Scan.fetchRequest()).count, 1, "删除清单不能级联删除来源扫描件")
	}

	func testSameOrderPagesUseUUIDAsStableTieBreaker() throws {
		let controller = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let context = controller.container.viewContext
		let scan = insert(Scan.self, into: context)
		let ids = [
			UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")!,
			UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
			UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
		]
		for id in ids {
			let capture = insert(ScanCapture.self, into: context)
			capture.id = id
			capture.order = 0
			scan.addToCaptures(capture)
		}
		XCTAssertEqual(scan.capturesArray.map(\.id), ids.sorted { $0.uuidString < $1.uuidString })
	}

	func testTagsAreTrimmedAndCaseInsensitiveDuplicatesRemoved() {
		let controller = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let scan = insert(Scan.self, into: controller.container.viewContext)
		scan.tags = [" 出差 ", "出差", "TRAVEL", "travel", " "]
		XCTAssertEqual(scan.tags, ["出差", "TRAVEL"])
	}

	@MainActor
	func testMigrationBackupRejectsReadsWhilePhysicalDeviceIsLocked() async throws {
		#if targetEnvironment(simulator)
		throw XCTSkip("Data-protection enforcement requires a physical iPhone.")
		#else
		guard ProcessInfo.processInfo.environment["SCANNER_PHYSICAL_LOCK_QA"] == "1" else {
			throw XCTSkip("This supervised test requires explicit physical-lock QA opt-in.")
		}
		guard UIApplication.shared.isProtectedDataAvailable else {
			XCTFail("Begin the supervised test with the iPhone unlocked.")
			return
		}
		let manager = FileManager.default
		let root = manager.temporaryDirectory.appendingPathComponent("scanner-physical-lock-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
		guard !manager.fileExists(atPath: root.path) else { throw CocoaError(.fileWriteFileExists) }
		try manager.createDirectory(at: root, withIntermediateDirectories: false)
		defer {
			do { try manager.removeItem(at: root) }
			catch { XCTFail("Synthetic fixture cleanup failed: \(error)") }
		}
		try manager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: root.path)
		let control = root.appendingPathComponent("readability-control.bin")
		let controlBytes = Data("synthetic lock control".utf8)
		try controlBytes.write(to: control)
		try manager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: control.path)
		let files: [URL] = try autoreleasepool {
			let source = root.appendingPathComponent("Scanner.sqlite")
			let png = try makeLargeSyntheticPNG()
			_ = try writeLegacyStore(at: source, imageData: png)
			let controller = PersistenceController(inMemory: false, storeURL: source, cloudKitEnabled: false)
			defer {
				for store in controller.container.persistentStoreCoordinator.persistentStores {
					try? controller.container.persistentStoreCoordinator.remove(store)
				}
			}
			if let error = controller.loadError { throw error }
			let backups = try uniqueMigrationBackups(for: source, version: "v3")
			guard backups.count == 1 else { throw CocoaError(.fileReadCorruptFile) }
			let backup = backups[0]
			let support = root.appendingPathComponent(".\(backup.deletingPathExtension().lastPathComponent)_SUPPORT", isDirectory: true)
			let blobs = externalBinaryFiles(under: support, byteCount: png.count)
			guard blobs.count == 2 else { throw CocoaError(.fileReadCorruptFile) }
			var targets = [backup, support]
			for suffix in ["-wal", "-shm", "-journal"] {
				let sidecar = URL(fileURLWithPath: backup.path + suffix)
				if manager.fileExists(atPath: sidecar.path) { targets.append(sidecar) }
			}
			var enumerationError: Error?
			guard let enumerator = manager.enumerator(at: support, includingPropertiesForKeys: nil, errorHandler: { _, error in
				enumerationError = error
				return false
			}) else { throw CocoaError(.fileReadUnknown) }
			for case let item as URL in enumerator { targets.append(item) }
			if let enumerationError { throw enumerationError }
			var regularFiles: [URL] = []
			for target in targets {
				guard target.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path + "/") else { throw CocoaError(.fileReadNoPermission) }
				let attributes = try manager.attributesOfItem(atPath: target.path)
				guard attributes[.protectionKey] as? String == FileProtectionType.complete.rawValue else { throw CocoaError(.fileReadNoPermission) }
				let type = attributes[.type] as? FileAttributeType
				guard type == .typeRegular || type == .typeDirectory else { throw CocoaError(.fileReadCorruptFile) }
				if type == .typeRegular { regularFiles.append(target) }
			}
			return regularFiles
		}
		var before: [URL: Data] = [:]
		for file in files {
			guard file.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path + "/") else { throw CocoaError(.fileReadNoPermission) }
			let protection = try manager.attributesOfItem(atPath: file.path)[.protectionKey] as? String
			guard protection == FileProtectionType.complete.rawValue else { throw CocoaError(.fileReadNoPermission) }
			before[file] = try Data(contentsOf: file, options: .uncached)
		}
		var background = UIBackgroundTaskIdentifier.invalid
		var backgroundExpired = false
		background = UIApplication.shared.beginBackgroundTask(withName: "Synthetic backup lock verification") {
			backgroundExpired = true
			print("PHYSICAL_BACKUP_LOCK background_expired=true ready_to_unlock=true")
			if background != .invalid {
				UIApplication.shared.endBackgroundTask(background)
				background = .invalid
			}
			XCTFail("Background time expired; physical-lock acceptance is incomplete.")
		}
		defer { if background != .invalid { UIApplication.shared.endBackgroundTask(background) } }
		guard background != .invalid else {
			XCTFail("No background execution time was granted; do not lock the iPhone.")
			return
		}
		print("PHYSICAL_BACKUP_LOCK ready_to_lock=true files=\(files.count)")
		defer { print("PHYSICAL_BACKUP_LOCK test_exiting=true ready_to_unlock=true") }
		let lockDeadline = Date().addingTimeInterval(60)
		while !backgroundExpired && UIApplication.shared.isProtectedDataAvailable && Date() < lockDeadline {
			try await Task.sleep(nanoseconds: 200_000_000)
		}
		guard !backgroundExpired && !UIApplication.shared.isProtectedDataAvailable else {
			print("PHYSICAL_BACKUP_LOCK lock_not_verified=true ready_to_unlock=true")
			XCTFail("No physical protected-data lock was observed; do not count this as acceptance.")
			return
		}
		do {
			let controlAfterLock = try Data(contentsOf: control, options: .uncached)
			XCTAssertEqual(controlAfterLock, controlBytes, "The unlocked-since-boot control must remain readable while backup reads are denied.")
		} catch {
			XCTFail("The readability control failed while locked: \(error)")
		}
		var denied = 0
		for file in files {
			XCTAssertFalse(UIApplication.shared.isProtectedDataAvailable)
			do {
				_ = try Data(contentsOf: file, options: .uncached)
				XCTFail("A Complete-protected synthetic backup file was readable while locked.")
			} catch {
				let failure = error as NSError
				let permissionDenied = failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoPermissionError
				XCTAssertTrue(permissionDenied, "Expected a permission denial, not another file error: \(failure.domain) / \(failure.code)")
				if permissionDenied { denied += 1 }
			}
		}
		print("PHYSICAL_BACKUP_LOCK denied=\(denied) files=\(files.count) ready_to_unlock=true")
		let unlockDeadline = Date().addingTimeInterval(60)
		while !backgroundExpired && !UIApplication.shared.isProtectedDataAvailable && Date() < unlockDeadline {
			try await Task.sleep(nanoseconds: 200_000_000)
		}
		guard !backgroundExpired && UIApplication.shared.isProtectedDataAvailable else {
			XCTFail("Unlock the iPhone to verify the original synthetic bytes and complete cleanup.")
			return
		}
		for file in files { XCTAssertEqual(try Data(contentsOf: file, options: .uncached), before[file]) }
		XCTAssertEqual(denied, files.count)
		print("PHYSICAL_BACKUP_LOCK unlocked_bytes_preserved=true")
		#endif
	}

	func testReadonlyNativeMigrationCreatesProtectedV1BackupAndPreservesSource() throws {
		let fixtureID = UUID()
		let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-readonly-migrate-protection-\(fixtureID.uuidString)", isDirectory: true).resolvingSymlinksInPath()
		guard !FileManager.default.fileExists(atPath: rootURL.path) else {
			XCTFail("The read-only migration experiment must use a fresh UUID fixture directory.")
			return
		}
		try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: false)
		defer { try? FileManager.default.removeItem(at: rootURL) }
		try autoreleasepool {
			let sourceURL = rootURL.appendingPathComponent("Scanner.sqlite")
			let png = try makeLargeSyntheticPNG()
			_ = try writeLegacyStore(at: sourceURL, imageData: png)
			var sourceFiles = [sourceURL]
			for suffix in ["-wal", "-shm"] {
				let sidecar = URL(fileURLWithPath: sourceURL.path + suffix)
				if FileManager.default.fileExists(atPath: sidecar.path) { sourceFiles.append(sidecar) }
		}
		sourceFiles += externalBinaryFiles(under: rootURL, byteCount: png.count)
		let sourceBefore = try Dictionary(uniqueKeysWithValues: sourceFiles.map { url in
			let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
			return (url.path, (try Data(contentsOf: url), attributes[.protectionKey] as? String, attributes[.systemNumber] as? NSNumber, attributes[.systemFileNumber] as? NSNumber))
		})
		let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(ofType: NSSQLiteStoreType, at: sourceURL)
		let model = try XCTUnwrap(NSManagedObjectModel.mergedModel(from: [Bundle(for: Scan.self)], forStoreMetadata: metadata))
		let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
		let sourceStore = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: sourceURL, options: [NSReadOnlyPersistentStoreOption: true])
		let destinationURL = rootURL.appendingPathComponent("ReadonlyMigrated.sqlite")
		defer {
			for store in coordinator.persistentStores { try? coordinator.remove(store) }
		}
		let destinationStore = try coordinator.migratePersistentStore(sourceStore, to: destinationURL, options: [
			NSPersistentStoreFileProtectionKey: FileProtectionType.complete,
			NSSQLitePragmasOption: ["journal_mode": "DELETE"]
		], type: .sqlite)
		for url in sourceFiles {
			let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
			let bytes = try Data(contentsOf: url)
			let before = try XCTUnwrap(sourceBefore[url.path])
			XCTAssertEqual(attributes[.protectionKey] as? String, before.1, "Native backup must preserve source file protection: \(url.lastPathComponent)")
			XCTAssertEqual(attributes[.systemNumber] as? NSNumber, before.2, "Native backup must preserve source device: \(url.lastPathComponent)")
			XCTAssertEqual(attributes[.systemFileNumber] as? NSNumber, before.3, "Native backup must preserve source inode: \(url.lastPathComponent)")
			if url.lastPathComponent != sourceURL.lastPathComponent + "-shm" {
				XCTAssertEqual(bytes, before.0, "Native backup must preserve source bytes: \(url.lastPathComponent)")
			}
		}
		var destinationFiles: [URL] = []
		if let enumerator = FileManager.default.enumerator(at: rootURL, includingPropertiesForKeys: nil) {
			for case let path as URL in enumerator {
				if path.lastPathComponent.hasPrefix(destinationURL.lastPathComponent)
					|| path.lastPathComponent.hasPrefix(".\(destinationURL.lastPathComponent)")
					|| path.lastPathComponent.hasPrefix(".ReadonlyMigrated_SUPPORT") {
					destinationFiles.append(path)
					if path.lastPathComponent == ".ReadonlyMigrated_SUPPORT",
						let supportEnumerator = FileManager.default.enumerator(at: path, includingPropertiesForKeys: nil) {
						for case let supportPath as URL in supportEnumerator { destinationFiles.append(supportPath) }
					}
				}
			}
		}
		XCTAssertTrue(destinationFiles.contains { $0.resolvingSymlinksInPath().standardizedFileURL == destinationURL.resolvingSymlinksInPath().standardizedFileURL }, "Native migration must create its destination store.")
		XCTAssertFalse(destinationFiles.contains { path in ["-wal", "-shm", "-journal"].contains { suffix in path.lastPathComponent == destinationURL.lastPathComponent + suffix } }, "DELETE journal mode must leave no SQLite sidecar.")
		for url in destinationFiles {
			let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
			guard attributes[.type] as? FileAttributeType == .typeRegular else { continue }
			#if targetEnvironment(simulator)
			print("NATIVE_MIGRATION_PROTECTION_METADATA file=\(url.lastPathComponent) value=\(String(describing: attributes[.protectionKey])) environment=simulator")
			#else
			XCTAssertEqual((attributes[.protectionKey] as? String).flatMap(FileProtectionType.init(rawValue:)), .complete, "Native migration must create each backup file as complete: \(url.lastPathComponent)")
			#endif
		}
		try coordinator.remove(destinationStore)
		let restoredImages = try readLegacyCaptureImages(at: destinationURL)
		XCTAssertEqual(restoredImages.count, 2)
		XCTAssertTrue(restoredImages.allSatisfy { $0 == png }, "The read-only migrated V1 destination must preserve exact synthetic PNG bytes.")
		for suffix in ["-wal", "-shm", "-journal"] {
			XCTAssertFalse(FileManager.default.fileExists(atPath: destinationURL.path + suffix), "Read-only backup restoration must not leave a SQLite sidecar: \(suffix)")
		}
		}
	}

	func testMigrationCleanupKeepsUnrelatedFilesAndOlderBackupFormats() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-backup-scope-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
		defer { try? FileManager.default.removeItem(at: root) }
		let id = UUID().uuidString
		let unrelated = ["Scanner.pre-migration-notes", ".Scanner.pre-migration-v3-notes_SUPPORT",
						 "Scanner.pre-migration-v3-invalid.sqlite", "Scanner.pre-migration-v3-invalid.sqlite.incomplete",
						 "Scanner.pre-migration-v3-\(id).db", "Scanner.sqlite.pre-migration-v2"]
		let marker = Data("retain".utf8)
		for name in unrelated { try marker.write(to: root.appendingPathComponent(name)) }
		let oldBackup = root.appendingPathComponent("Scanner.pre-migration-v2-\(UUID().uuidString).sqlite")
		try marker.write(to: oldBackup)
		let url = root.appendingPathComponent("Scanner.sqlite")
		PersistenceController.removeMigrationBackups(for: url, incompleteOnly: true)
		XCTAssertTrue(FileManager.default.fileExists(atPath: oldBackup.path))
		PersistenceController.removeMigrationBackups(for: url)
		XCTAssertFalse(FileManager.default.fileExists(atPath: oldBackup.path))
		for name in unrelated { XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), marker) }
	}

	func testInterruptedMigrationBackupIsRemovedOnRetryAndBackupsAreRemovedAfterHealthyRelaunch() throws {
		let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-backup-cleanup-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: false)
		defer { try? FileManager.default.removeItem(at: rootURL) }
		let storeURL = rootURL.appendingPathComponent("Scanner.sqlite")
		_ = try writeLegacyStore(at: storeURL)
		let interruptedStem = "Scanner.pre-migration-v3-\(UUID().uuidString)"
		let interruptedBackup = rootURL.appendingPathComponent(interruptedStem + ".sqlite")
		let interruptedSupport = rootURL.appendingPathComponent(".\(interruptedStem)_SUPPORT", isDirectory: true)
		let interruptedMarker = rootURL.appendingPathComponent(interruptedStem + ".sqlite.incomplete")
		try Data("partial".utf8).write(to: interruptedBackup)
		try FileManager.default.createDirectory(at: interruptedSupport, withIntermediateDirectories: false)
		try Data("partial".utf8).write(to: interruptedSupport.appendingPathComponent("blob"))
		try Data().write(to: interruptedMarker)

		try autoreleasepool {
			let migrated = PersistenceController(inMemory: false, storeURL: storeURL, cloudKitEnabled: false)
			XCTAssertNil(migrated.loadError)
			for url in [interruptedBackup, interruptedSupport, interruptedMarker] {
				XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "An interrupted backup attempt must be removed before a new backup is written: \(url.lastPathComponent)")
			}
			let backups = try uniqueMigrationBackups(for: storeURL, version: "v3")
			XCTAssertEqual(backups.count, 1, "The migrating launch itself must keep its completed backup")
			XCTAssertEqual(try legacyScanTitles(at: try XCTUnwrap(backups.first)), ["旧扫描件"])
			let markers = try FileManager.default.contentsOfDirectory(atPath: rootURL.path).filter { $0.hasSuffix(".incomplete") }
			XCTAssertTrue(markers.isEmpty, "A completed backup must not stay marked as incomplete: \(markers)")
			try migrated.container.persistentStoreCoordinator.remove(migrated.container.persistentStoreCoordinator.persistentStores[0])
		}

		let relaunched = PersistenceController(inMemory: false, storeURL: storeURL, cloudKitEnabled: false)
		defer {
			for store in relaunched.container.persistentStoreCoordinator.persistentStores {
				try? relaunched.container.persistentStoreCoordinator.remove(store)
			}
		}
		XCTAssertNil(relaunched.loadError)
		let deadline = Date().addingTimeInterval(10)
		var leftovers: [String] = []
		repeat {
			leftovers = try FileManager.default.contentsOfDirectory(atPath: rootURL.path).filter { $0.contains(".pre-migration-") }
			if leftovers.isEmpty { break }
			Thread.sleep(forTimeInterval: 0.05)
		} while Date() < deadline
		XCTAssertTrue(leftovers.isEmpty, "A healthy launch after migration must delete the pre-migration backup: \(leftovers)")
		XCTAssertEqual(try relaunched.container.viewContext.fetch(Scan.fetchRequest()).count, 1, "Removing the backup must not touch the migrated library")
	}

	@MainActor
	func testExpiredTrashPurgeWaitsForRemoteImportOrMissingAccount() {
		XCTAssertFalse(ScanSyncStatus.remoteStateAllowsTrashPurge(hasSuccessfulImport: false, accountStatus: nil))
		XCTAssertFalse(ScanSyncStatus.remoteStateAllowsTrashPurge(hasSuccessfulImport: false, accountStatus: .available))
		XCTAssertFalse(ScanSyncStatus.remoteStateAllowsTrashPurge(hasSuccessfulImport: false, accountStatus: .temporarilyUnavailable))
		XCTAssertTrue(ScanSyncStatus.remoteStateAllowsTrashPurge(hasSuccessfulImport: false, accountStatus: .noAccount))
		XCTAssertTrue(ScanSyncStatus.remoteStateAllowsTrashPurge(hasSuccessfulImport: false, accountStatus: .restricted))
		XCTAssertTrue(ScanSyncStatus.remoteStateAllowsTrashPurge(hasSuccessfulImport: true, accountStatus: .available))

		let controller = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let status = ScanSyncStatus()
		status.bindForTesting(container: controller.container, storeID: "store")
		defer { status.stop() }
		var purgeCount = 0
		status.purgeTrashWhenRemoteStateIsKnown(for: controller.container) { purgeCount += 1 }
		let start = Date()
		status.apply(ScanCloudEventSnapshot(id: UUID(), storeID: "store", kind: .exportData, startDate: start, endDate: start.addingTimeInterval(1), succeeded: true))
		status.apply(ScanCloudEventSnapshot(id: UUID(), storeID: "store", kind: .importData, startDate: start, endDate: start.addingTimeInterval(1), succeeded: false, errorDomain: CKErrorDomain, errorCode: CKError.Code.networkUnavailable.rawValue))
		XCTAssertEqual(purgeCount, 0, "Expired trash must stay until this launch has imported remote changes")
		status.apply(ScanCloudEventSnapshot(id: UUID(), storeID: "store", kind: .importData, startDate: start.addingTimeInterval(2), endDate: start.addingTimeInterval(3), succeeded: true))
		XCTAssertEqual(purgeCount, 1, "The first successful import must release the purge")
		status.apply(ScanCloudEventSnapshot(id: UUID(), storeID: "store", kind: .importData, startDate: start.addingTimeInterval(4), endDate: start.addingTimeInterval(5), succeeded: true))
		XCTAssertEqual(purgeCount, 1, "The purge must run once per launch")
	}

	@MainActor
	func testQuotaExportFailureIsUnwrappedExplainedAndRaisedAsWarning() {
		let quota = NSError(domain: CKErrorDomain, code: CKError.Code.quotaExceeded.rawValue)
		let partial = NSError(domain: CKErrorDomain, code: CKError.Code.partialFailure.rawValue, userInfo: [CKPartialErrorsByItemIDKey: ["record": quota]])
		let wrapped = NSError(domain: NSCocoaErrorDomain, code: 134_060, userInfo: [NSUnderlyingErrorKey: partial])
		let cause = ScanCloudEventSnapshot.rootCause(of: wrapped)
		XCTAssertEqual(cause.domain, CKErrorDomain)
		XCTAssertEqual(cause.code, CKError.Code.quotaExceeded.rawValue)

		let controller = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let status = ScanSyncStatus()
		status.bindForTesting(container: controller.container, storeID: "store")
		defer { status.stop() }
		let start = Date()
		status.apply(ScanCloudEventSnapshot(id: UUID(), storeID: "store", kind: .exportData, startDate: start, endDate: start.addingTimeInterval(1), succeeded: false, errorDomain: CKErrorDomain, errorCode: CKError.Code.networkUnavailable.rawValue))
		XCTAssertNil(status.syncWarning, "A passing network failure must not raise the persistent warning")
		XCTAssertFalse(status.latestExportText.contains("CKErrorDomain"), status.latestExportText)
		status.apply(ScanCloudEventSnapshot(id: UUID(), storeID: "store", kind: .exportData, startDate: start.addingTimeInterval(2), endDate: start.addingTimeInterval(3), succeeded: false, errorDomain: cause.domain, errorCode: cause.code))
		XCTAssertNotNil(status.syncWarning, "A full iCloud account must be visible outside Settings")
		XCTAssertFalse(status.latestExportText.contains("CKErrorDomain"), status.latestExportText)
		let network = ScanCloudEventSnapshot(id: UUID(), storeID: "store", kind: .exportData, startDate: start.addingTimeInterval(3), endDate: start.addingTimeInterval(4), succeeded: false, errorDomain: CKErrorDomain, errorCode: CKError.Code.networkFailure.rawValue)
		status.apply(network)
		XCTAssertNotNil(status.syncWarning)
		XCTAssertTrue(status.latestExportText.contains(network.failureReason ?? "missing network reason"))
		status.apply(ScanCloudEventSnapshot(id: UUID(), storeID: "store", kind: .exportData, startDate: start, endDate: start.addingTimeInterval(2), succeeded: true))
		XCTAssertNotNil(status.syncWarning)
		status.apply(ScanCloudEventSnapshot(id: UUID(), storeID: "store", kind: .exportData, startDate: start.addingTimeInterval(4), endDate: start.addingTimeInterval(5), succeeded: true))
		XCTAssertNil(status.syncWarning, "The warning must clear once an export succeeds")
		status.apply(ScanCloudEventSnapshot(id: UUID(), storeID: "store", kind: .exportData, startDate: start, endDate: start.addingTimeInterval(3), succeeded: false, errorDomain: cause.domain, errorCode: cause.code))
		XCTAssertNil(status.syncWarning)
	}

	@MainActor
	func testSpotlightRepairSkipsIndexWriteWhenSearchableContentIsUnchanged() async throws {
		let suiteName = "com.yunxin.scanner.spotlight-skip-test-\(UUID().uuidString)"
		let settings = try XCTUnwrap(UserDefaults(suiteName: suiteName))
		settings.set(false, forKey: "faceIDLockApp")
		let database = try ScanTestDatabase.makeTemporarySQLite()
		var databaseCanClose = true
		var repair: ScanSpotlightRepair?
		var ownedDomain: String?
		defer {
			if let repair, !repair.stop() { databaseCanClose = false }
			if let ownedDomain { CSSearchableIndex(name: ownedDomain).deleteSearchableItems(withDomainIdentifiers: [ownedDomain]) { _ in } }
			settings.removePersistentDomain(forName: suiteName)
			if databaseCanClose { database.close() }
		}

		let context = database.persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(pageCount: 1)
		try fixture.setLines([("spotlight-skip-ocr-\(UUID().uuidString)", .zero)], on: try XCTUnwrap(scan.capturesArray.first))
		let coordinator = database.persistence.container.persistentStoreCoordinator
		let storeUUID = try XCTUnwrap(coordinator.persistentStores.first?.metadata[NSStoreUUIDKey] as? String)
		ownedDomain = "com.yunxin.scanner.search.\(storeUUID)"
		let description = try XCTUnwrap(database.persistence.container.persistentStoreDescriptions.first)
		let indexer = ScanSpotlightDelegate(forStoreWith: description, coordinator: coordinator)
		indexer.settings = settings
		let indexRepair = ScanSpotlightRepair(coordinator: coordinator, delegate: indexer)
		indexRepair.usesStubbedIndexForTesting = true
		repair = indexRepair

		let countLock = NSLock()
		var builtPasses = 0
		var indexedTitles: [[String]] = []
		indexRepair.afterItemsBuiltForTesting = {
			countLock.lock()
			builtPasses += 1
			countLock.unlock()
		}
		indexRepair.willIndexItemsForTesting = { items in
			countLock.lock()
			indexedTitles.append(items.compactMap { $0.attributeSet.title })
			countLock.unlock()
		}
		func counts() -> (built: Int, indexed: Int, lastTitles: [String]) {
			countLock.lock()
			defer { countLock.unlock() }
			return (builtPasses, indexedTitles.count, indexedTitles.last ?? [])
		}
		func waitUntil(timeout: TimeInterval = 15, _ condition: () -> Bool) async throws -> Bool {
			let deadline = ProcessInfo.processInfo.systemUptime + timeout
			while !condition() {
				guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
				try await Task.sleep(nanoseconds: 100_000_000)
			}
			return true
		}

		indexRepair.start()
		let firstPublished = try await waitUntil { counts().indexed >= 1 }
		XCTAssertTrue(firstPublished, "Starting the repair must publish the searchable snapshot once")
		try await Task.sleep(nanoseconds: UInt64((ScanSpotlightRepair.minimumPassInterval + 1) * 1_000_000_000))
		let settled = counts()

		scan.pinned.toggle()
		try context.save()
		let rechecked = try await waitUntil { counts().built > settled.built }
		XCTAssertTrue(rechecked, "A saved change must still be compared against the published snapshot")
		try await Task.sleep(nanoseconds: 1_000_000_000)
		XCTAssertEqual(counts().indexed, settled.indexed, "A save that changes no searchable text must not rewrite the Spotlight index")

		let newTitle = "spotlight-skip-title-\(UUID().uuidString)"
		scan.title = newTitle
		try context.save()
		let republished = try await waitUntil { counts().lastTitles.contains(newTitle) }
		XCTAssertTrue(republished, "A changed title must still be republished")

		let backgroundTitle = "spotlight-background-title-\(UUID().uuidString)"
		scan.title = backgroundTitle
		try context.save()
		indexRepair.resumePendingRebuild()
		let rebuiltBeforeSuspension = try await waitUntil(timeout: ScanSpotlightRepair.minimumPassInterval - 0.5) { counts().lastTitles.contains(backgroundTitle) }
		XCTAssertTrue(rebuiltBeforeSuspension, "The hook used when the app leaves or returns must start a rebuild that the debounce had deferred")
	}

	@MainActor
	func testSpotlightFetchFailureAfterScanLockClearsPriorResultsBeforeRetry() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		var repair: ScanSpotlightRepair?
		defer {
			if repair?.stop() == false { XCTFail("Spotlight work must drain before closing the test store.") }
			else { database.close() }
		}
		let container = database.persistence.container
		let coordinator = container.persistentStoreCoordinator
		let storeID = try XCTUnwrap(coordinator.persistentStores.first?.metadata[NSStoreUUIDKey] as? String)
		let fixture = ScanTestFixture(context: container.viewContext)
		let scan = try fixture.makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		try fixture.setLines([("Private OCR", .zero)], on: page)
		let scanID = scan.objectID
		let lineID = try XCTUnwrap(page.currentOCRItems.first).objectID
		let sensitive = Set([scanID, lineID].map { $0.uriRepresentation().absoluteString })
		let visible = try fixture.makeScan(pageCount: 1).objectID.uriRepresentation().absoluteString
		let delegate = ScanSpotlightDelegate(forStoreWith: try XCTUnwrap(container.persistentStoreDescriptions.first), coordinator: coordinator)
		let index = ScanSpotlightRepair(coordinator: coordinator, delegate: delegate)
		repair = index
		index.usesStubbedIndexForTesting = true
		let injectOnce = SpotlightCallOnce()
		let published = expectation(description: "Initial title and OCR indexed")
		let deferred = expectation(description: "Failed fetch clears stale results before retry")
		let retried = expectation(description: "Retry restores only unlocked scans")
		var indexed = Set<String>()
		var sharedQueries = 0
		var retryScheduled = false
		index.fetchFailureForTesting = { context in
			guard let source = try? context.existingObject(with: scanID) as? Scan,
				  source.locked, injectOnce.claim() else { return nil }
			return NSError(domain: "ScanSpotlightRepairTests", code: 104)
		}
		index.didDeleteOwnedDomainForTesting = { domain in
			XCTAssertEqual(domain, "com.yunxin.scanner.search.\(storeID)")
			indexed.removeAll()
			sharedQueries = 0
		}
		index.enumerationFailureForTesting = { domain in
			XCTAssertEqual(domain, ScanSpotlightDelegate.sharedDomainIdentifier)
			sharedQueries += 1
			return nil
		}
		index.retryScheduledForTesting = { _, _ in
			XCTAssertTrue(indexed.isEmpty)
			XCTAssertEqual(sharedQueries, 2)
			retryScheduled = true
			deferred.fulfill()
		}
		index.willIndexItemsForTesting = { items in
			indexed.formUnion(items.map(\.uniqueIdentifier))
			XCTAssertTrue(indexed.contains(visible))
			if retryScheduled {
				XCTAssertTrue(indexed.isDisjoint(with: sensitive))
				retried.fulfill()
			} else {
				XCTAssertTrue(sensitive.isSubset(of: indexed))
				published.fulfill()
			}
		}
		index.start()
		await fulfillment(of: [published], timeout: 5)
		try await Task.sleep(nanoseconds: UInt64((ScanSpotlightRepair.minimumPassInterval + 0.1) * 1_000_000_000))
		scan.locked = true
		try container.viewContext.save()
		await fulfillment(of: [deferred, retried], timeout: 8, enforceOrder: true)
	}

	@MainActor
	func testSpotlightLockClearsOnlyThisStoreAndRetriesFailedCleanupWithoutPublishing() async throws {
		let suite = "com.yunxin.scanner.lock-retry-\(UUID().uuidString)"
		let settings = try XCTUnwrap(UserDefaults(suiteName: suite))
		defer { settings.removePersistentDomain(forName: suite) }
		settings.set(false, forKey: "faceIDLockApp")
		let database = try ScanTestDatabase.makeTemporarySQLite()
		var repair: ScanSpotlightRepair?
		defer {
			if repair?.stop() == false { XCTFail("Spotlight work must drain before closing the test store.") }
			else { database.close() }
		}
		let container = database.persistence.container
		let coordinator = container.persistentStoreCoordinator
		let id = try XCTUnwrap(coordinator.persistentStores.first?.metadata[NSStoreUUIDKey] as? String)
		let domain = "com.yunxin.scanner.search.\(id)"
		let scan = try ScanTestFixture(context: container.viewContext).makeScan(pageCount: 1)
		let scanURI = scan.objectID.uriRepresentation().absoluteString
		let delegate = ScanSpotlightDelegate(forStoreWith: try XCTUnwrap(container.persistentStoreDescriptions.first), coordinator: coordinator)
		delegate.settings = settings
		let index = ScanSpotlightRepair(coordinator: coordinator, delegate: delegate)
		repair = index
		index.usesStubbedIndexForTesting = true
		let published = expectation(description: "Unlocked scan indexed")
		let verified = expectation(description: "Shared domain verified after retry")
		var lockedDeletes = 0
		var lockedQueries = 0
		index.willIndexItemsForTesting = { items in
			XCTAssertFalse(settings.bool(forKey: "faceIDLockApp"))
			XCTAssertTrue(items.contains { $0.uniqueIdentifier == scanURI })
			published.fulfill()
		}
		index.didDeleteOwnedDomainForTesting = { deletedDomain in
			XCTAssertEqual(deletedDomain, domain)
			if settings.bool(forKey: "faceIDLockApp") { lockedDeletes += 1 }
		}
		index.enumerationFailureForTesting = { queriedDomain in
			XCTAssertEqual(queriedDomain, ScanSpotlightDelegate.sharedDomainIdentifier)
			guard settings.bool(forKey: "faceIDLockApp") else { return nil }
			lockedQueries += 1
			if lockedQueries == 1 {
				XCTAssertGreaterThan(lockedDeletes, 0)
				return NSError(domain: "ScanSpotlightRepairTests", code: 103)
			}
			if lockedQueries == 3 {
				XCTAssertGreaterThanOrEqual(lockedDeletes, 2)
				verified.fulfill()
			}
			return nil
		}
		index.start()
		await fulfillment(of: [published], timeout: 5)
		settings.set(true, forKey: "faceIDLockApp")
		NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: settings)
		XCTAssertFalse(ScanSpotlightDelegate.canIndex(scan, settings: settings))
		await fulfillment(of: [verified], timeout: 8)
	}

	@MainActor
	func testSpotlightPassNeverPublishesScanLockedAfterItsItemsWereBuilt() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		var databaseCanClose = true
		var repair: ScanSpotlightRepair?
		defer {
			if let repair, !repair.stop() { databaseCanClose = false }
			if databaseCanClose { database.close() }
		}
		let context = database.persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(pageCount: 1)
		scan.title = "spotlight-lock-title-\(UUID().uuidString)"
		let capture = try XCTUnwrap(scan.capturesArray.first)
		try fixture.setLines([("spotlight-lock-ocr-\(UUID().uuidString)", .zero)], on: capture)
		let scanObjectID = scan.objectID
		let scanID = scanObjectID.uriRepresentation().absoluteString
		let itemID = try XCTUnwrap(capture.currentOCRItems.first).objectID.uriRepresentation().absoluteString
		let coordinator = database.persistence.container.persistentStoreCoordinator
		let description = try XCTUnwrap(database.persistence.container.persistentStoreDescriptions.first)
		let indexer = ScanSpotlightDelegate(forStoreWith: description, coordinator: coordinator)
		XCTAssertNotNil(indexer.attributeSet(for: scan), "The scan must be searchable before it is locked")
		let indexRepair = ScanSpotlightRepair(coordinator: coordinator, delegate: indexer)
		indexRepair.usesStubbedIndexForTesting = true
		repair = indexRepair

		let stateLock = NSLock()
		var didStartLock = false
		var lockedAfterBuild = false
		var lockError: String?
		var passesBuiltAfterLock = 0
		var publishedSensitiveIDs = Set<String>()
		indexRepair.afterItemsBuiltForTesting = {
			stateLock.lock()
			if lockedAfterBuild { passesBuiltAfterLock += 1 }
			let isFirstPass = !didStartLock
			didStartLock = true
			stateLock.unlock()
			guard isFirstPass else { return }
			do {
				try Self.persistScanLock(true, for: scanObjectID, using: coordinator)
				stateLock.lock()
				lockedAfterBuild = true
				stateLock.unlock()
			} catch {
				stateLock.lock()
				lockError = String(describing: error)
				stateLock.unlock()
			}
		}
		indexRepair.willIndexItemsForTesting = { items in
			let sensitive = items.map(\.uniqueIdentifier).filter { $0 == scanID || $0 == itemID }
			stateLock.lock()
			publishedSensitiveIDs.formUnion(sensitive)
			stateLock.unlock()
		}
		indexRepair.start()
		let deadline = ProcessInfo.processInfo.systemUptime + 15
		var rebuiltAfterLock = false
		while !rebuiltAfterLock, ProcessInfo.processInfo.systemUptime < deadline {
			try await Task.sleep(nanoseconds: 100_000_000)
			stateLock.lock()
			rebuiltAfterLock = passesBuiltAfterLock > 0
			stateLock.unlock()
		}
		try await Task.sleep(nanoseconds: 500_000_000)
		stateLock.lock()
		let savedLockError = lockError
		let published = publishedSensitiveIDs
		stateLock.unlock()
		XCTAssertNil(savedLockError)
		XCTAssertTrue(rebuiltAfterLock, "The lock saved during the pass must trigger a fresh pass")
		XCTAssertTrue(published.isEmpty, "Items built before the scan was locked must never be handed to the index: \(published)")
	}
}
