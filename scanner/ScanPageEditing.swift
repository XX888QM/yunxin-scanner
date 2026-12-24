import CoreData
import UIKit

enum ScanDetailPageOrdering {
	static func moved(_ pages: [ScanCapture], page: ScanCapture, by delta: Int) -> [ScanCapture]? {
		guard let index = pages.firstIndex(of: page), pages.indices.contains(index + delta) else { return nil }
		var reordered = pages
		reordered.swapAt(index, index + delta)
		return reordered
	}
}

enum ScanPageEditError: LocalizedError {
	case missingPage, missingScan, overflow, lastPage, invalidInput, stale, undoExpired

	var errorDescription: String? {
		switch self {
		case .missingPage: return L10n.t("这一页已经不在了，可能已被删除。", "This page is no longer available. It may have been deleted.")
		case .missingScan: return L10n.t("这份扫描件已经不在了，可能已被删除。", "This scan is no longer available. It may have been deleted.")
		case .overflow: return L10n.t("这一页改动次数已到上限，无法继续修改。", "This page has reached its edit limit and can’t be changed again.")
		case .lastPage: return L10n.t("扫描件至少要保留一页，不能删除最后一页。", "A scan needs at least one page, so the last page can’t be deleted.")
		case .invalidInput: return L10n.t("这次操作的内容无效，没有做任何改动。", "That request wasn’t valid, so nothing was changed.")
		case .stale: return L10n.t("页面内容刚刚发生了变化，这次没有改动。请再试一次。", "The pages just changed, so nothing was modified. Try again.")
		case .undoExpired: return L10n.t("此页已无法撤销删除。", "This page can no longer be restored.")
		}
	}
}

enum ScanPageTransaction {
	#if DEBUG
	static var beforeSaveForTesting: (() throws -> Void)?
	static var afterSaveBeforeMergeForTesting: (() -> Void)?
	#endif

	static func validateNoPendingPageEdits(_ pages: [ScanCapture]) throws {
		let pageFields: Set<String> = ["id", "parent", "imageData", "thumbnailData", "imageRevision", "contentRevision", "ocrRevision", "rotationQuarterTurns", "deletedAt", "order", "timestamp", "recognizedItems"]
		let itemFields: Set<String> = ["transcript", "correctedText", "isSuppressed", "boxX", "boxY", "boxWidth", "boxHeight", "order", "parent"]
		guard pages.allSatisfy({ pageFields.isDisjoint(with: $0.changedValues().keys) }),
		      pages.allSatisfy({ $0.recognizedItemsArray.allSatisfy { itemFields.isDisjoint(with: $0.changedValues().keys) } }) else {
			throw ScanPageEditError.stale
		}
	}

	static func insert<T: NSManagedObject>(_ type: T.Type, into context: NSManagedObjectContext) throws -> T {
		let name = String(describing: type)
		guard let entity = context.persistentStoreCoordinator?.managedObjectModel.entitiesByName[name],
		      let object = NSManagedObject(entity: entity, insertInto: context) as? T else { throw ScanPageEditError.invalidInput }
		return object
	}

	static func perform<T>(coordinator: NSPersistentStoreCoordinator, mergingInto contexts: [NSManagedObjectContext], save: ((NSManagedObjectContext) throws -> Void)? = nil, _ body: (NSManagedObjectContext) throws -> T) throws -> T {
		let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		context.persistentStoreCoordinator = coordinator
		context.mergePolicy = NSErrorMergePolicy
		context.retainsRegisteredObjects = true
		var result: Result<T, Error>!
		var savedChanges: [AnyHashable: Any]?
		context.performAndWait {
			do {
				let value = try body(context)
				for object in context.registeredObjects where !object.isInserted && !object.isDeleted {
					context.detectConflicts(for: object)
				}
				try ScanSave.requireDurable(context)
				let updated = Array(context.updatedObjects)
				let inserted = Array(context.insertedObjects)
				let deleted = Array(context.deletedObjects)
				#if DEBUG
				try beforeSaveForTesting?()
				#endif
				if context.hasChanges {
					if let save { try save(context) } else { _ = try ScanSave.persistOnCurrentQueue(context) }
				}
				result = .success(value)
				let updatedIDs = updated.map(\.objectID)
				let insertedIDs = inserted.map(\.objectID)
				let deletedIDs = deleted.map(\.objectID)
				if !updatedIDs.isEmpty || !insertedIDs.isEmpty || !deletedIDs.isEmpty {
					var changes: [AnyHashable: Any] = [:]
					if !updatedIDs.isEmpty { changes[NSUpdatedObjectsKey] = updatedIDs }
					if !insertedIDs.isEmpty { changes[NSInsertedObjectsKey] = insertedIDs }
					if !deletedIDs.isEmpty { changes[NSDeletedObjectsKey] = deletedIDs }
					savedChanges = changes
				}
			} catch {
				context.rollback()
				result = .failure(error)
			}
		}
		#if DEBUG
		afterSaveBeforeMergeForTesting?()
		#endif
		if let savedChanges {
			for target in contexts {
				target.performAndWait { NSManagedObjectContext.mergeChanges(fromRemoteContextSave: savedChanges, into: [target]) }
			}
		}
		return try result.get()
	}
}

@MainActor
final class ScanPageEdits {
	private let access: ScanAccessSession

	init(access: ScanAccessSession = .shared) { self.access = access }

	func rotate(_ pages: [ScanCapture], by quarters: Int16, grant: ScanAccessGrant) throws {
		try validate(pages, grant: grant)
		guard pages.allSatisfy({ $0.deletedAt == nil }) else { throw ScanPageEditError.invalidInput }
		let turns = ((Int(quarters) % 4) + 4) % 4
		guard turns != 0 else { return }
		let ids = pages.map(\.objectID)
		try transact(pages) { context in
			for id in ids {
				guard let page = try? context.existingObject(with: id) as? ScanCapture else { throw ScanPageEditError.missingPage }
				page.rotationQuarterTurns = Int16((Int(page.rotationQuarterTurns) + turns) % 4)
				page.contentRevision = try Self.increment(page.contentRevision)
				page.parent?.lastUpdate = Date()
			}
		}
	}

	func reorder(_ pages: [ScanCapture], in scan: Scan, grant: ScanAccessGrant) throws {
		try access.validate(grant, scans: [scan])
		let activeIDs = Set(scan.capturesArray.map(\.objectID))
		let orderedIDs = pages.map(\.objectID)
		guard !pages.isEmpty, pages.allSatisfy({ $0.parent?.objectID == scan.objectID && $0.deletedAt == nil }),
		      Set(orderedIDs).count == pages.count, Set(orderedIDs) == activeIDs else { throw ScanPageEditError.invalidInput }
		if pages.enumerated().allSatisfy({ Int($0.element.order) == $0.offset }) { return }
		let ids = pages.map(\.objectID)
		try transact(pages) { context in
			guard let localScan = try? context.existingObject(with: scan.objectID) as? Scan else { throw ScanPageEditError.missingScan }
			guard Set(localScan.capturesArray.map(\.objectID)) == Set(ids) else { throw ScanPageEditError.stale }
			for (index, id) in ids.enumerated() {
				guard let page = try? context.existingObject(with: id) as? ScanCapture else { throw ScanPageEditError.missingPage }
				page.order = Int32(index)
				page.contentRevision = try Self.increment(page.contentRevision)
			}
			localScan.lastUpdate = Date()
		}
	}

	func trash(_ page: ScanCapture, grant: ScanAccessGrant) throws {
		try validate([page], grant: grant)
		guard page.deletedAt == nil, let scan = page.parent, scan.capturesArray.count > 1 else { throw ScanPageEditError.lastPage }
		try transact([page]) { context in
			guard let local = try? context.existingObject(with: page.objectID) as? ScanCapture,
			      let localScan = try? context.existingObject(with: scan.objectID) as? Scan else { throw ScanPageEditError.missingPage }
			guard local.deletedAt == nil, localScan.activeCaptures.count > 1 else { throw ScanPageEditError.lastPage }
			local.deletedAt = Date()
			local.contentRevision = try Self.increment(local.contentRevision)
			localScan.lastUpdate = Date()
		}
	}

	func restore(_ page: ScanCapture, grant: ScanAccessGrant) throws {
		try validate([page], grant: grant)
		guard page.deletedAt != nil, let scan = page.parent else { throw ScanPageEditError.missingScan }
		let activePages = scan.capturesArray
		let activeIDs = Set(activePages.map(\.objectID))
		try transact(activePages + [page]) { context in
			guard let local = try? context.existingObject(with: page.objectID) as? ScanCapture,
			      let localScan = try? context.existingObject(with: scan.objectID) as? Scan else { throw ScanPageEditError.missingPage }
			guard let deletedAt = local.deletedAt, deletedAt >= PersistenceController.trashExpirationCutoff(),
			      local.imageData != nil else { throw ScanPageEditError.undoExpired }
			guard Set(localScan.activeCaptures.map(\.objectID)) == activeIDs else { throw ScanPageEditError.stale }
			local.deletedAt = nil
			var ordered = localScan.activeCaptures.filter { $0.objectID != local.objectID }
			ordered.insert(local, at: ordered.firstIndex(where: { $0.order >= local.order }) ?? ordered.count)
			for (index, capture) in ordered.enumerated() {
				if capture.order != Int32(index) || capture.objectID == local.objectID {
					capture.order = Int32(index)
					capture.contentRevision = try Self.increment(capture.contentRevision)
				}
			}
			localScan.lastUpdate = Date()
		}
	}

	func correct(_ item: ScanRecognizedItem, text: String?, suppressed: Bool, grant: ScanAccessGrant) throws {
		guard let page = item.parent else { throw ScanPageEditError.missingPage }
		try correct([(item: item, text: text, suppressed: suppressed)], on: page, expectedContentRevision: page.contentRevision, grant: grant)
	}

	func correct(_ corrections: [(item: ScanRecognizedItem, text: String?, suppressed: Bool)], on page: ScanCapture, expectedContentRevision: Int32, grant: ScanAccessGrant) throws {
		guard !corrections.isEmpty,
		      page.contentRevision == expectedContentRevision,
		      page.ocrRevision == page.imageRevision else { throw ScanPageEditError.stale }
		try validate([page], grant: grant)
		let itemIDs = corrections.map { $0.item.objectID }
		guard Set(itemIDs).count == itemIDs.count,
		      corrections.allSatisfy({ $0.item.parent?.objectID == page.objectID }),
		      Set(itemIDs).isSubset(of: Set(page.currentOCRItems.map(\.objectID))) else { throw ScanPageEditError.stale }
		let pageID = page.objectID
		let values = corrections.map { ($0.item.objectID, $0.text, $0.suppressed) }
		try transact([page]) { context in
			guard let localPage = try? context.existingObject(with: pageID) as? ScanCapture,
			      localPage.deletedAt == nil, localPage.contentRevision == expectedContentRevision,
			      localPage.ocrRevision == localPage.imageRevision,
			      localPage.contentRevision < Int32.max,
			      Set(localPage.currentOCRItems.map(\.objectID)).isSuperset(of: Set(itemIDs)) else { throw ScanPageEditError.stale }
			for (itemID, text, suppressed) in values {
				guard let localItem = try? context.existingObject(with: itemID) as? ScanRecognizedItem,
				      localItem.parent?.objectID == pageID else { throw ScanPageEditError.stale }
				localItem.correctedText = text
				localItem.isSuppressed = suppressed
			}
			localPage.contentRevision = expectedContentRevision + 1
			localPage.parent?.lastUpdate = Date()
		}
	}

	func copy(pages: [ScanCapture], title: String, in context: NSManagedObjectContext, grant: ScanAccessGrant) throws -> Scan {
		let scans = Array(Set(pages.compactMap(\.parent)))
		try access.validate(grant, scans: scans)
		guard !pages.isEmpty, pages.allSatisfy({ $0.deletedAt == nil && !$0.objectID.isTemporaryID }),
		      Set(pages.map(\.objectID)).count == pages.count,
		      let coordinator = context.persistentStoreCoordinator,
		      pages.allSatisfy({ $0.managedObjectContext?.persistentStoreCoordinator === coordinator }) else { throw ScanPageEditError.invalidInput }
		try ScanPageTransaction.validateNoPendingPageEdits(pages)
		let scanFields: Set<String> = ["locked", "categoryRaw", "watermarkText"]
		guard scans.allSatisfy({ scanFields.isDisjoint(with: $0.changedValues().keys) }) else { throw ScanPageEditError.stale }
		let pageIDs = pages.map(\.objectID)
		let scanIDs = scans.map(\.objectID)
		let id = UUID()
		let scanObjectID = try transact(pages, mergingInto: [context]) { transaction -> NSManagedObjectID in
			let sourceScans = try scanIDs.map { id -> Scan in
				guard let scan = try transaction.existingObject(with: id) as? Scan else { throw ScanPageEditError.missingScan }
				return scan
			}
			let result = try ScanPageTransaction.insert(Scan.self, into: transaction)
			result.id = id; result.title = title; result.timestamp = Date(); result.lastUpdate = Date()
			result.categoryRaw = sourceScans.contains(where: { $0.categoryRaw == ScanCategory.identity.rawValue })
				? ScanCategory.identity.rawValue
				: sourceScans.first?.categoryRaw ?? ScanCategory.office.rawValue
			result.locked = sourceScans.contains(where: \.locked)
			result.watermarkText = sourceScans.first?.watermarkText
			for (index, sourceID) in pageIDs.enumerated() {
				guard let source = try? transaction.existingObject(with: sourceID) as? ScanCapture,
				      source.deletedAt == nil, let imageData = source.imageData else { throw ScanPageEditError.stale }
				let page = try ScanPageTransaction.insert(ScanCapture.self, into: transaction)
				page.id = UUID(); page.order = Int32(index); page.timestamp = source.timestamp
				page.imageData = imageData; page.thumbnailData = source.thumbnailData
				page.rotationQuarterTurns = source.rotationQuarterTurns; page.imageRevision = source.imageRevision
				page.contentRevision = source.contentRevision; page.ocrRevision = source.ocrRevision
				result.addToCaptures(page)
				for sourceItem in source.currentOCRItems {
					let item = try ScanPageTransaction.insert(ScanRecognizedItem.self, into: transaction)
					item.id = UUID(); item.order = sourceItem.order; item.timestamp = sourceItem.timestamp
					item.transcript = sourceItem.transcript; item.correctedText = sourceItem.correctedText; item.isSuppressed = sourceItem.isSuppressed
					item.boxX = sourceItem.boxX; item.boxY = sourceItem.boxY; item.boxWidth = sourceItem.boxWidth; item.boxHeight = sourceItem.boxHeight
					page.addToRecognizedItems(item)
				}
			}
			try transaction.obtainPermanentIDs(for: [result])
			return result.objectID
		}
		return try context.performAndWait {
			guard let copy = try context.existingObject(with: scanObjectID) as? Scan else { throw ScanPageEditError.missingScan }
			return copy
		}
	}

	private func validate(_ pages: [ScanCapture], grant: ScanAccessGrant) throws {
		let scans = Array(Set(pages.compactMap(\.parent)))
		guard !pages.isEmpty,
		      pages.allSatisfy({ $0.parent != nil && !$0.objectID.isTemporaryID }),
		      Set(pages.map(\.objectID)).count == pages.count,
		      scans.count == Set(pages.compactMap({ $0.parent?.objectID })).count else { throw ScanPageEditError.missingScan }
		try access.validate(grant, scans: scans)
	}

	private func transact<T>(_ pages: [ScanCapture], mergingInto additionalContexts: [NSManagedObjectContext] = [], _ body: (NSManagedObjectContext) throws -> T) throws -> T {
		guard let coordinator = pages.first?.managedObjectContext?.persistentStoreCoordinator else { throw ScanPageEditError.missingPage }
		try ScanPageTransaction.validateNoPendingPageEdits(pages)
		let sourceFields: Set<String> = ["id", "locked", "deletedAt", "categoryRaw", "watermarkText"]
		guard pages.allSatisfy({ page in
			guard let scan = page.parent else { return false }
			return page.managedObjectContext?.persistentStoreCoordinator === coordinator
				&& sourceFields.isDisjoint(with: scan.changedValues().keys)
		}) else { throw ScanPageEditError.stale }
		let states = pages.map { page in
			(pageObjectID: page.objectID, pageID: page.id, revision: page.contentRevision, deletedAt: page.deletedAt,
			 scanObjectID: page.parent?.objectID, scanID: page.parent?.id, locked: page.parent?.locked,
			 category: page.parent?.categoryRaw, watermark: page.parent?.watermarkText)
		}
		let contexts = Array(Set(pages.compactMap(\.managedObjectContext) + additionalContexts))
		return try ScanPageTransaction.perform(coordinator: coordinator, mergingInto: contexts) { context in
			for state in states {
				guard let page = try? context.existingObject(with: state.pageObjectID) as? ScanCapture,
				      !page.isDeleted, page.id == state.pageID, page.contentRevision == state.revision,
				      page.deletedAt == state.deletedAt, let scan = page.parent,
				      scan.objectID == state.scanObjectID, scan.id == state.scanID, !scan.isDeleted,
				      scan.deletedAt == nil, scan.locked == state.locked,
				      scan.categoryRaw == state.category, scan.watermarkText == state.watermark else { throw ScanPageEditError.stale }
			}
			return try body(context)
		}
	}

	private static func increment(_ value: Int32) throws -> Int32 {
		guard value < Int32.max else { throw ScanPageEditError.overflow }
		return value + 1
	}
}
