//
//  Persistence.swift
//  云鑫全能扫描
//
//  Created by Slaven Radic on 2024-09-01.
//

import CoreData
import CoreSpotlight

/// 只把未删除、未加锁的内容交给系统搜索。
/// 默认委托会把回收站里的、以及加了面容锁的扫描件全文索引进 Spotlight，
/// 等于绕过 App 内的锁。
final class ScanSpotlightDelegate: NSCoreDataCoreSpotlightDelegate {
	override func domainIdentifier() -> String {
		"com.yunxin.scanner.scans"
	}
	
	override func attributeSet(for object: NSManagedObject) -> CSSearchableItemAttributeSet? {
		switch object {
		case let scan as Scan:
			guard scan.deletedAt == nil, !scan.locked else { return nil }
			let attributes = CSSearchableItemAttributeSet(contentType: .content)
			attributes.title = scan.title
			attributes.contentDescription = scan.scanCategory.title
			return attributes
		case let item as ScanRecognizedItem:
			guard let scan = item.parent?.parent, scan.deletedAt == nil, !scan.locked else { return nil }
			let attributes = CSSearchableItemAttributeSet(contentType: .text)
			attributes.title = scan.title
			attributes.contentDescription = item.transcript
			return attributes
		default:
			return nil
		}
	}
}

struct PersistenceController {
	static let shared = PersistenceController()
	
	private var spotlightIndexer: ScanSpotlightDelegate?
	
	let container: NSPersistentCloudKitContainer
	/// store 打不开时为 true。此时界面要提示，而不是崩溃。
	private(set) var loadError: NSError?
	
	init(inMemory: Bool = false) {
		container = NSPersistentCloudKitContainer(name: "scanner")
		
		let description = container.persistentStoreDescriptions.first
		description?.type = NSSQLiteStoreType
		description?.setOption(true as NSNumber, forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey)
		description?.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
		description?.shouldMigrateStoreAutomatically = true
		description?.shouldInferMappingModelAutomatically = true
		
		if inMemory {
			description?.url = URL(fileURLWithPath: "/dev/null")
			description?.cloudKitContainerOptions = nil
		}
		
		var failure: NSError?
		container.loadPersistentStores { _, error in
			failure = error as NSError?
		}
		loadError = failure
		
		if failure != nil {
			// 打不开就退到内存库，让用户还能看到提示并联系我们，而不是每次启动都闪退。
			container.persistentStoreDescriptions.forEach {
				$0.url = URL(fileURLWithPath: "/dev/null")
				$0.cloudKitContainerOptions = nil
			}
			container.loadPersistentStores { _, _ in }
		}
		
		container.viewContext.automaticallyMergesChangesFromParent = true
		container.viewContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
		
		if failure == nil, !inMemory, let description {
			spotlightIndexer = ScanSpotlightDelegate(
				forStoreWith: description,
				coordinator: container.persistentStoreCoordinator
			)
			spotlightIndexer?.startSpotlightIndexing()
			purgeExpiredTrash()
		}
	}
	
	/// 回收站清理放到后台上下文，避免启动时在主线程遍历整库。
	func purgeExpiredTrash() {
		let context = container.newBackgroundContext()
		context.perform {
			let request = Scan.fetchRequest()
			let cutoff = Date().addingTimeInterval(-30 * 24 * 60 * 60)
			request.predicate = NSPredicate(format: "deletedAt != nil AND deletedAt < %@", cutoff as NSDate)
			guard let expired = try? context.fetch(request), !expired.isEmpty else { return }
			expired.forEach(context.delete)
			try? context.save()
		}
	}
	
	func scanFromUri(_ uri: URL) -> Scan? {
		guard let objectID = container.viewContext.persistentStoreCoordinator?.managedObjectID(forURIRepresentation: uri),
			  let scan = try? container.viewContext.existingObject(with: objectID) as? Scan,
			  scan.deletedAt == nil
		else {
			return nil
		}
		return scan
	}
	
	func recognizedItemFromUri(_ uri: URL) -> ScanRecognizedItem? {
		guard let objectID = container.viewContext.persistentStoreCoordinator?.managedObjectID(forURIRepresentation: uri),
			  let item = try? container.viewContext.existingObject(with: objectID) as? ScanRecognizedItem,
			  let scan = item.parent?.parent,
			  scan.deletedAt == nil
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
