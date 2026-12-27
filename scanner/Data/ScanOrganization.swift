import Foundation
import CoreData
import SwiftUI

extension FetchRequest where Result: NSManagedObject {
	init(librarySort: [NSSortDescriptor], predicate: NSPredicate? = nil, animation: Animation? = nil) {
		let request = NSFetchRequest<Result>(entityName: String(describing: Result.self))
		request.sortDescriptors = librarySort
		request.predicate = predicate
		self.init(fetchRequest: request, animation: animation)
	}
}

enum ScanBulkFolderChange {
	case unchanged
	case assign(ScanFolder?)
}

struct ScanLibraryFilter {
	var query = ""
	var category: ScanCategory?
	var startDate: Date?
	var endDate: Date?
	var folderID: UUID?
	var tags: [String] = []
	var textMatches: Set<NSManagedObjectID>?

	func matches(_ scan: Scan, canReadProtectedMetadata: Bool = false) -> Bool {
		guard scan.deletedAt == nil else { return false }
		if let category, scan.scanCategory != category { return false }
		if scan.locked && !canReadProtectedMetadata && (folderID != nil || !tags.isEmpty) { return false }
		if let folderID, scan.folder?.id != folderID { return false }
		if let timestamp = scan.timestamp {
			if let startDate, timestamp < Calendar.current.startOfDay(for: startDate) { return false }
			if let endDate, timestamp >= Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: endDate)) ?? endDate { return false }
		} else if startDate != nil || endDate != nil { return false }
		let scanTags = Set(scan.tags.map(Self.tagKey))
		guard tags.allSatisfy({ scanTags.contains(Self.tagKey($0)) }) else { return false }
		if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
		guard let textMatches else { return scan.containsText(query) }
		return scan.containsText(query, testTitleOnly: true) || (!scan.locked && textMatches.contains(scan.objectID))
	}

	static func tagKey(_ value: String) -> String {
		value.trimmingCharacters(in: .whitespacesAndNewlines).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
	}
}

struct ScanSearchMatch {
	let page: ScanPageReference
	let itemID: UUID
	let rect: CGRect
	let snippet: String

	func current(in scan: Scan) -> ScanSearchMatch? {
		guard !scan.locked, !scan.isDeleted, scan.deletedAt == nil, scan.id == page.scanID,
			let capture = scan.capturesArray.first(where: { $0.id == page.pageID }),
			let item = capture.currentOCRItems.first(where: { $0.id == itemID }),
			let text = item.effectiveText?.trimmingCharacters(in: .whitespacesAndNewlines),
			!text.isEmpty, text == snippet else { return nil }
		return ScanSearchMatch(page: page, itemID: itemID, rect: item.displayBounds, snippet: text)
	}
}

enum ScanLibraryTools {
	static func splitTags(_ value: String) -> [String] {
		value.components(separatedBy: CharacterSet(charactersIn: ",，、;；"))
			.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
			.filter { !$0.isEmpty }
	}

	static func tags(from scans: [Scan], canReadProtectedMetadata: (Scan) -> Bool) -> [String] {
		var seen = Set<String>()
		return scans
			.filter { !$0.isDeleted && $0.deletedAt == nil && canReadProtectedMetadata($0) }
			.flatMap(\.tags)
			.compactMap { tag -> String? in
				let key = tag.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
				return seen.insert(key).inserted ? tag : nil
			}
			.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
	}

	static func tagFilter(_ selected: [String], retainingTagsOf scans: [Scan]) -> [String] {
		let readable = Set(tags(from: scans) { !$0.locked }.map(ScanLibraryFilter.tagKey))
		return selected.filter { readable.contains(ScanLibraryFilter.tagKey($0)) }
	}

	static func textMatches(for query: String, coordinator: NSPersistentStoreCoordinator) async throws -> Set<NSManagedObjectID> {
		let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		context.persistentStoreCoordinator = coordinator
		let candidates = try await context.perform { () throws -> [NSManagedObjectID] in
			let request = NSFetchRequest<NSManagedObjectID>(entityName: "Scan")
			request.resultType = .managedObjectIDResultType
			request.predicate = NSPredicate(format: "deletedAt == nil")
			return try context.fetch(request)
		}
		var matches = Set<NSManagedObjectID>()
		for objectID in candidates {
			try Task.checkCancellation()
			let matched = await context.perform { () -> Bool in
				defer { context.reset() }
				guard let scan = try? context.existingObject(with: objectID) as? Scan else { return false }
				return scan.deletedAt == nil && !scan.locked && scan.containsText(query)
			}
			if matched { matches.insert(objectID) }
		}
		return matches
	}

	static func createFolder(_ name: String, in context: NSManagedObjectContext) -> ScanFolder? {
		let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty, let entity = NSEntityDescription.entity(forEntityName: "ScanFolder", in: context) else { return nil }
		let folder = ScanFolder(entity: entity, insertInto: context)
		folder.id = UUID()
		folder.name = trimmed
		folder.createdAt = Date()
		return folder
	}

	static func createAndSaveFolder(_ name: String, in context: NSManagedObjectContext) -> Bool {
		guard let folder = createFolder(name, in: context) else { return false }
		guard ScanSave.context(context) else {
			if folder.isInserted && !folder.isDeleted { context.delete(folder) }
			return false
		}
		return true
	}

	private struct FolderReference {
		let objectID: NSManagedObjectID
		let id: UUID

		init(_ folder: ScanFolder, in context: NSManagedObjectContext) throws {
			guard folder.managedObjectContext === context, !folder.isDeleted, !folder.isInserted,
				!folder.objectID.isTemporaryID, let id = folder.id else { throw ScanFolderDeletionError.invalidFolder }
			self.objectID = folder.objectID
			self.id = id
		}

		func resolve(in context: NSManagedObjectContext) throws -> ScanFolder {
			guard let folder = try? context.existingObject(with: objectID) as? ScanFolder,
				!folder.isDeleted, folder.id == id else { throw ScanFolderDeletionError.stale }
			return folder
		}
	}

	@MainActor
	static func deleteFolder(_ folder: ScanFolder, access: ScanAccessSession, in context: NSManagedObjectContext) async throws {
		guard let coordinator = context.persistentStoreCoordinator else { throw ScanFolderDeletionError.invalidFolder }
		let reference = try FolderReference(folder, in: context)
		let members = Self.folderMembers(folder)
		guard !members.contains(where: { $0.isDeleted || $0.deletedAt != nil }) else { throw ScanFolderDeletionError.trashedMember }
		let frozen = try members.map { scan -> ScanFolderDeletionMember in
			guard scan.managedObjectContext === context, !scan.objectID.isTemporaryID,
				!scan.isDeleted, scan.deletedAt == nil, let scanID = scan.id else { throw ScanFolderDeletionError.stale }
			return ScanFolderDeletionMember(objectID: scan.objectID, id: scanID, locked: scan.locked)
		}
		guard Set(frozen.map(\.objectID)).count == frozen.count,
			Set(frozen.map(\.id)).count == frozen.count else { throw ScanFolderDeletionError.stale }

		if !members.isEmpty {
			let grant = try await access.authorize(scans: members, reason: L10n.t("删除资料夹", "Delete folder"))
			try access.validate(grant, scans: members)
		} else {
			try await access.authorizeLibrary(reason: L10n.t("删除空资料夹", "Delete empty folder"))
		}
		guard folder.managedObjectContext === context, !folder.isDeleted, folder.id == reference.id else { throw ScanFolderDeletionError.stale }
		let currentMembers = Self.folderMembers(folder)
		guard Set(currentMembers.map(\.objectID)) == Set(frozen.map(\.objectID)),
			currentMembers.allSatisfy({ current in
				guard let expected = frozen.first(where: { $0.objectID == current.objectID }) else { return false }
				return current.id == expected.id && current.locked == expected.locked && current.deletedAt == nil
			}) else {
			throw ScanFolderDeletionError.stale
		}

		do {
			try ScanPageTransaction.perform(coordinator: coordinator, mergingInto: [context]) { transaction in
				let persistedFolder = try reference.resolve(in: transaction)
				let persistedMembers = Self.folderMembers(persistedFolder)
				guard Set(persistedMembers.map(\.objectID)) == Set(frozen.map(\.objectID)),
					persistedMembers.count == frozen.count else { throw ScanFolderDeletionError.stale }
				for member in persistedMembers {
					guard let expected = frozen.first(where: { $0.objectID == member.objectID }),
						!member.isDeleted, member.deletedAt == nil, member.id == expected.id,
						member.locked == expected.locked else { throw ScanFolderDeletionError.stale }
				}
				transaction.delete(persistedFolder)
			}
		} catch let error as ScanFolderDeletionError {
			throw error
		} catch {
			throw ScanFolderDeletionError.saveFailed
		}
	}

	private static func folderMembers(_ folder: ScanFolder) -> [Scan] {
		(folder.scans as? Set<Scan> ?? []).sorted {
			$0.objectID.uriRepresentation().absoluteString < $1.objectID.uriRepresentation().absoluteString
		}
	}

	static func renameFolder(_ folder: ScanFolder, to name: String, in context: NSManagedObjectContext) -> Bool {
		let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
		return !trimmed.isEmpty && updateFolder(folder, field: \.name, to: trimmed, in: context)
	}

	private static func updateFolder<Value: Equatable>(_ folder: ScanFolder, field: ReferenceWritableKeyPath<ScanFolder, Value>, to value: Value, in context: NSManagedObjectContext) -> Bool {
		guard let coordinator = context.persistentStoreCoordinator else { return false }
		do {
			let reference = try FolderReference(folder, in: context)
			let original = folder[keyPath: field]
			try ScanPageTransaction.perform(coordinator: coordinator, mergingInto: [context]) { transaction in
				let current = try reference.resolve(in: transaction)
				guard current[keyPath: field] == original else { throw ScanFolderDeletionError.stale }
				if original != value { current[keyPath: field] = value }
			}
			return true
		} catch { return false }
	}

	@MainActor
	static func canReadProtectedMetadata(_ scan: Scan, access: ScanAccessSession, grant: ScanAccessGrant?) -> Bool {
		guard !scan.isDeleted, scan.deletedAt == nil else { return false }
		do {
			_ = try access.ocrAccess(for: scan, grant: grant)
			return true
		} catch {
			return false
		}
	}

	@MainActor
	static func setFolder(_ folder: ScanFolder?, for scan: Scan, access: ScanAccessSession, grant: ScanAccessGrant?, in context: NSManagedObjectContext) throws -> Bool {
		guard scan.managedObjectContext === context, !scan.isDeleted, scan.deletedAt == nil else { return false }
		_ = try access.ocrAccess(for: scan, grant: grant)
		return (try? saveArchive([scan], folderChange: .assign(folder), tags: [], in: context)) != nil
	}

	@MainActor
	static func setTags(_ tags: [String], for scan: Scan, access: ScanAccessSession, grant: ScanAccessGrant?, in context: NSManagedObjectContext) -> Bool {
		guard scan.managedObjectContext === context, !scan.isDeleted, scan.deletedAt == nil,
			canReadProtectedMetadata(scan, access: access, grant: grant) else { return false }
		return (try? saveArchive([scan], folderChange: .unchanged, tags: tags, replacingTags: true, in: context)) != nil
	}

	@MainActor
	static func applyBulkArchive(to scans: [Scan], folderChange: ScanBulkFolderChange, addingTag: String?, access: ScanAccessSession, grant: ScanAccessGrant, in context: NSManagedObjectContext) throws {
		guard !scans.isEmpty,
			scans.allSatisfy({ $0.managedObjectContext === context && !$0.isDeleted && $0.deletedAt == nil }),
			scans.allSatisfy({ $0.id != nil }),
			Set(scans.compactMap(\.id)).count == scans.count else { throw ScanAccessError.denied }
		let tags = addingTag.map(splitTags) ?? []
		guard addingTag == nil || !tags.isEmpty else { throw ScanAccessError.denied }
		if tags.isEmpty, case .unchanged = folderChange { throw ScanAccessError.denied }
		try access.validate(grant, scans: scans)
		try saveArchive(scans, folderChange: folderChange, tags: tags, in: context)
	}

	private static func saveArchive(_ scans: [Scan], folderChange: ScanBulkFolderChange, tags: [String], replacingTags: Bool = false, in context: NSManagedObjectContext) throws {
		guard let coordinator = context.persistentStoreCoordinator else { throw ScanAccessError.denied }
		let destination: FolderReference?
		let changesFolder: Bool
		switch folderChange {
		case .unchanged:
			changesFolder = false
			destination = nil
		case .assign(let folder):
			changesFolder = true
			destination = try folder.map { try FolderReference($0, in: context) }
		}
		var fields: Set<String> = ["id", "locked", "deletedAt", "lastUpdate"]
		if changesFolder { fields.insert("folder") }
		if replacingTags || !tags.isEmpty { fields.insert("tagsJSON") }
		let originals = try scans.map { scan in
			guard !scan.isInserted, !scan.objectID.isTemporaryID, let id = scan.id,
				fields.isDisjoint(with: scan.changedValues().keys) else { throw ScanAccessError.denied }
			return (objectID: scan.objectID, id: id, locked: scan.locked,
				folderID: changesFolder ? scan.folder?.objectID : nil, tagsJSON: replacingTags ? scan.tagsJSON : nil)
		}
		try ScanPageTransaction.perform(coordinator: coordinator, mergingInto: [context]) { transaction in
			let target = try destination?.resolve(in: transaction)
			for original in originals {
				guard let scan = try? ScanPageIdentityValidation.uniqueScan(with: original.id, in: transaction, expectedObjectID: original.objectID),
					scan.deletedAt == nil, scan.locked == original.locked,
					!changesFolder || scan.folder?.objectID == original.folderID,
					!replacingTags || scan.tagsJSON == original.tagsJSON else { throw ScanAccessError.denied }
				if changesFolder { scan.folder = target }
				if replacingTags { scan.tags = tags }
				else if !tags.isEmpty { scan.tags.append(contentsOf: tags) }
				scan.lastUpdate = Date()
			}
		}
	}

	static func setPinned(_ pinned: Bool, for scan: Scan) {
		scan.pinned = pinned
	}

	static func setPinned(_ pinned: Bool, for folder: ScanFolder) {
		folder.pinned = pinned
	}

	@discardableResult
	static func setPinned(_ pinned: Bool, for folder: ScanFolder, in context: NSManagedObjectContext) -> Bool {
		updateFolder(folder, field: \.pinned, to: pinned, in: context)
	}

	static func sorted(_ scans: [Scan]) -> [Scan] {
		scans.sorted {
			if $0.pinned != $1.pinned { return $0.pinned && !$1.pinned }
			if $0.timestamp != $1.timestamp { return ($0.timestamp ?? .distantPast) > ($1.timestamp ?? .distantPast) }
			return ($0.id?.uuidString ?? "") < ($1.id?.uuidString ?? "")
		}
	}
}

struct ScanPackageTemplate: Codable, Equatable, Identifiable {
	struct Entry: Codable, Equatable {
		var title: String
		var required: Bool
	}

	var name: String
	var entries: [Entry]
	var id: String { name }
}

enum ScanPackageTemplateStore {
	private static let key = "scanPackageTemplatesJSON"

	static func load(from defaults: UserDefaults) -> [ScanPackageTemplate] {
		guard let data = defaults.data(forKey: key),
			let templates = try? JSONDecoder().decode([ScanPackageTemplate].self, from: data) else { return [] }
		return templates
	}

	static func save(_ template: ScanPackageTemplate, to defaults: UserDefaults) throws {
		let name = template.name.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !name.isEmpty, !template.entries.isEmpty,
			template.entries.allSatisfy({ !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { throw ScanPackageError.invalidTemplate }
		var templates: [ScanPackageTemplate]
		if let data = defaults.data(forKey: key) {
			templates = try JSONDecoder().decode([ScanPackageTemplate].self, from: data)
		} else {
			templates = []
		}
		guard !templates.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { throw ScanPackageError.invalidTemplate }
		templates.append(.init(name: name, entries: template.entries.map { .init(title: $0.title.trimmingCharacters(in: .whitespacesAndNewlines), required: $0.required) }))
		defaults.set(try JSONEncoder().encode(templates), forKey: key)
	}
}

struct ScanPackageExportSnapshot: Equatable {
	struct Page: Equatable {
		let reference: ScanPageReference
		let order: Int32
		let revision: Int64
		let imageRevision: Int32
		let rotation: Int16
	}
	struct Source: Equatable {
		let id: String
		let order: Int32
		let scanID: UUID?
		let scanTitle: String?
		let categoryRaw: String?
		let watermark: String?
		let locked: Bool
		let deletedAt: Date?
		let pages: [Page]
	}
	struct Item: Equatable {
		let id: String
		let order: Int32
		let title: String?
		let required: Bool
		let sources: [Source]
	}
	let packageID: UUID
	let name: String?
	let items: [Item]
}

enum ScanPackageError: Error {
	case invalidName, invalidTemplate, invalidRelationship, stale, saveFailed
}

enum ScanPackages {
	static func create(name: String, template: ScanPackageTemplate?, in context: NSManagedObjectContext) throws -> ScanPackage {
		let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !cleaned.isEmpty else { throw ScanPackageError.invalidName }
		guard template?.entries.allSatisfy({ !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? true else { throw ScanPackageError.invalidTemplate }
		guard !cleaned.isEmpty, let coordinator = context.persistentStoreCoordinator,
			let packageEntity = coordinator.managedObjectModel.entitiesByName["ScanPackage"],
			let itemEntity = coordinator.managedObjectModel.entitiesByName["ScanPackageItem"] else {
			throw ScanPackageError.invalidRelationship
		}
		let package = ScanPackage(entity: packageEntity, insertInto: context)
		package.id = UUID()
		package.name = cleaned
		package.createdAt = Date()
		package.updatedAt = package.createdAt
		for (order, entry) in (template?.entries ?? []).enumerated() {
			let item = ScanPackageItem(entity: itemEntity, insertInto: context)
			item.id = UUID()
			item.order = Int32(order)
			item.title = entry.title
			item.required = entry.required
			package.addToItems(item)
		}
		guard ScanSave.context(context) else {
			for item in package.itemsArray { context.delete(item) }
			context.delete(package)
			throw ScanPackageError.saveFailed
		}
		return package
	}

	@discardableResult
	static func addSource(_ scan: Scan, to item: ScanPackageItem, in context: NSManagedObjectContext) throws -> ScanPackageSource {
		guard scan.managedObjectContext === context, item.managedObjectContext === context,
			!scan.isDeleted, scan.deletedAt == nil, item.package?.managedObjectContext === context,
			let coordinator = context.persistentStoreCoordinator,
			let entity = coordinator.managedObjectModel.entitiesByName["ScanPackageSource"] else { throw ScanPackageError.invalidRelationship }
		let source = ScanPackageSource(entity: entity, insertInto: context)
		source.id = UUID()
		source.order = Int32(item.sourcesArray.count)
		let oldUpdatedAt = item.package?.updatedAt
		item.addToSources(source)
		source.scan = scan
		item.package?.updatedAt = Date()
		guard ScanSave.context(context) else {
			context.delete(source)
			item.package?.updatedAt = oldUpdatedAt
			throw ScanPackageError.saveFailed
		}
		return source
	}

	static func delete(_ package: ScanPackage, in context: NSManagedObjectContext) throws {
		guard package.managedObjectContext === context, !package.isDeleted else { throw ScanPackageError.invalidRelationship }
		let children = package.itemsArray.map { item in (item, item.sourcesArray.map { ($0, $0.scan) }) }
		context.delete(package)
		guard ScanSave.context(context) else {
			context.insert(package)
			for (item, sources) in children {
				if item.isDeleted { context.insert(item) }
				package.addToItems(item)
				for (source, scan) in sources {
					if source.isDeleted { context.insert(source) }
					item.addToSources(source)
					source.scan = scan
				}
			}
			throw ScanPackageError.saveFailed
		}
	}

	static func rename(_ package: ScanPackage, to name: String, in context: NSManagedObjectContext) throws {
		let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !cleaned.isEmpty, package.managedObjectContext === context, !package.isDeleted else { throw ScanPackageError.invalidName }
		guard package.name != cleaned else { return }
		let oldName = package.name; let oldUpdatedAt = package.updatedAt
		package.name = cleaned; package.updatedAt = Date()
		guard ScanSave.context(context) else {
			package.name = oldName; package.updatedAt = oldUpdatedAt
			throw ScanPackageError.saveFailed
		}
	}

	@discardableResult
	static func addItem(title: String, required: Bool = false, to package: ScanPackage, in context: NSManagedObjectContext) throws -> ScanPackageItem {
		let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !cleanTitle.isEmpty, package.managedObjectContext === context, !package.isDeleted,
			let entity = context.persistentStoreCoordinator?.managedObjectModel.entitiesByName["ScanPackageItem"] else { throw ScanPackageError.invalidRelationship }
		let oldUpdatedAt = package.updatedAt
		let item = ScanPackageItem(entity: entity, insertInto: context)
		item.id = UUID(); item.order = Int32(package.itemsArray.count); item.title = cleanTitle; item.required = required
		package.addToItems(item); package.updatedAt = Date()
		guard ScanSave.context(context) else {
			context.delete(item); package.updatedAt = oldUpdatedAt
			throw ScanPackageError.saveFailed
		}
		return item
	}

	static func update(_ item: ScanPackageItem, title: String, required: Bool, in context: NSManagedObjectContext) throws {
		let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !cleanTitle.isEmpty, item.managedObjectContext === context, !item.isDeleted,
			let package = item.package, !package.isDeleted else { throw ScanPackageError.invalidRelationship }
		let oldTitle = item.title; let oldRequired = item.required; let oldUpdatedAt = package.updatedAt
		item.title = cleanTitle; item.required = required; package.updatedAt = Date()
		guard ScanSave.context(context) else {
			item.title = oldTitle; item.required = oldRequired; package.updatedAt = oldUpdatedAt
			throw ScanPackageError.saveFailed
		}
	}

	static func moveItems(in package: ScanPackage, from offsets: IndexSet, to destination: Int, context: NSManagedObjectContext) throws {
		guard package.managedObjectContext === context, !package.isDeleted else { throw ScanPackageError.invalidRelationship }
		var items = package.itemsArray
		let moving = offsets.map { items[$0] }
		for offset in offsets.sorted(by: >) { items.remove(at: offset) }
		let insertion = max(0, min(destination - offsets.filter { $0 < destination }.count, items.count))
		items.insert(contentsOf: moving, at: insertion)
		let oldOrders = Dictionary(uniqueKeysWithValues: package.itemsArray.map { ($0.objectID, $0.order) })
		for (index, item) in items.enumerated() { item.order = Int32(index) }
		let oldUpdatedAt = package.updatedAt; package.updatedAt = Date()
		guard ScanSave.context(context) else {
			for item in package.itemsArray { item.order = oldOrders[item.objectID] ?? item.order }
			package.updatedAt = oldUpdatedAt
			throw ScanPackageError.saveFailed
		}
	}

	static func delete(_ item: ScanPackageItem, in context: NSManagedObjectContext) throws {
		guard item.managedObjectContext === context, !item.isDeleted, let package = item.package else { throw ScanPackageError.invalidRelationship }
		guard let coordinator = context.persistentStoreCoordinator else { throw ScanPackageError.invalidRelationship }
		let itemID = item.objectID
		let packageID = package.objectID
		do {
			try ScanPageTransaction.perform(coordinator: coordinator, mergingInto: [context]) { transaction in
				guard let localItem = try? transaction.existingObject(with: itemID) as? ScanPackageItem,
					let localPackage = try? transaction.existingObject(with: packageID) as? ScanPackage,
					localItem.package?.objectID == packageID else { throw ScanPackageError.invalidRelationship }
				localPackage.updatedAt = Date()
				transaction.delete(localItem)
				for (index, remaining) in localPackage.itemsArray.filter({ !$0.isDeleted }).enumerated() { remaining.order = Int32(index) }
			}
		} catch let error as ScanPackageError {
			throw error
		} catch {
			throw ScanPackageError.saveFailed
		}
	}

	static func removeSource(_ source: ScanPackageSource, in context: NSManagedObjectContext) throws {
		guard source.managedObjectContext === context, !source.isDeleted, let item = source.item,
			let package = item.package else { throw ScanPackageError.invalidRelationship }
		guard let coordinator = context.persistentStoreCoordinator else { throw ScanPackageError.invalidRelationship }
		let sourceID = source.objectID
		let itemID = item.objectID
		let packageID = package.objectID
		do {
			try ScanPageTransaction.perform(coordinator: coordinator, mergingInto: [context]) { transaction in
				guard let localSource = try? transaction.existingObject(with: sourceID) as? ScanPackageSource,
					let localItem = try? transaction.existingObject(with: itemID) as? ScanPackageItem,
					let localPackage = try? transaction.existingObject(with: packageID) as? ScanPackage,
					localSource.item?.objectID == itemID, localItem.package?.objectID == packageID else { throw ScanPackageError.invalidRelationship }
				transaction.delete(localSource)
				for (index, remaining) in localItem.sourcesArray.filter({ !$0.isDeleted }).enumerated() { remaining.order = Int32(index) }
				localPackage.updatedAt = Date()
			}
		} catch let error as ScanPackageError {
			throw error
		} catch {
			throw ScanPackageError.saveFailed
		}
	}

	static func moveSource(_ source: ScanPackageSource, in item: ScanPackageItem, to index: Int, context: NSManagedObjectContext) throws {
		guard source.item === item, item.managedObjectContext === context, let package = item.package else { throw ScanPackageError.invalidRelationship }
		var sources = item.sourcesArray
		guard let oldIndex = sources.firstIndex(where: { $0.objectID == source.objectID }), (0...sources.count).contains(index) else { throw ScanPackageError.invalidRelationship }
		sources.remove(at: oldIndex); sources.insert(source, at: min(index, sources.count))
		let oldOrders = Dictionary(uniqueKeysWithValues: item.sourcesArray.map { ($0.objectID, $0.order) })
		for (offset, value) in sources.enumerated() { value.order = Int32(offset) }
		let oldUpdatedAt = package.updatedAt; package.updatedAt = Date()
		guard ScanSave.context(context) else {
			for value in item.sourcesArray { value.order = oldOrders[value.objectID] ?? value.order }
			package.updatedAt = oldUpdatedAt
			throw ScanPackageError.saveFailed
		}
	}

	static func snapshot(_ package: ScanPackage, in context: NSManagedObjectContext) throws -> ScanPackageExportSnapshot {
		guard package.managedObjectContext === context, !package.isDeleted, !package.objectID.isTemporaryID, let packageID = package.id else { throw ScanPackageError.stale }
		var sourceIDs = Set<UUID>()
		let items = try package.itemsArray.map { item -> ScanPackageExportSnapshot.Item in
			guard !item.isDeleted, !item.objectID.isTemporaryID, let itemID = item.id else { throw ScanPackageError.stale }
			let sources = try item.sourcesArray.map { source -> ScanPackageExportSnapshot.Source in
				guard !source.isDeleted, !source.objectID.isTemporaryID, let sourceID = source.id,
					sourceIDs.insert(sourceID).inserted else { throw ScanPackageError.stale }
				guard let scan = source.scan, !scan.isDeleted else {
					return .init(id: sourceID.uuidString, order: source.order, scanID: nil, scanTitle: nil, categoryRaw: nil, watermark: nil, locked: false, deletedAt: nil, pages: [])
				}
				let pages: [ScanPackageExportSnapshot.Page]
				if scan.deletedAt == nil {
					do {
						let references = try ScanPageIdentityValidation.activeReferences(for: scan)
						pages = zip(scan.capturesArray, references).map { pair in
							.init(reference: pair.1, order: pair.0.order, revision: Int64(pair.0.contentRevision), imageRevision: pair.0.imageRevision, rotation: pair.0.rotationQuarterTurns)
						}
					} catch { throw ScanPackageError.stale }
				} else {
					pages = []
				}
				return .init(id: sourceID.uuidString, order: source.order, scanID: scan.id, scanTitle: scan.title, categoryRaw: scan.categoryRaw, watermark: scan.watermarkText, locked: scan.locked, deletedAt: scan.deletedAt, pages: pages)
			}
			return .init(id: itemID.uuidString, order: item.order, title: item.title, required: item.required, sources: sources)
		}
		return .init(packageID: packageID, name: package.name, items: items)
	}

	static func validate(_ snapshot: ScanPackageExportSnapshot, package: ScanPackage, in context: NSManagedObjectContext) throws {
		guard try Self.snapshot(package, in: context) == snapshot else { throw ScanPackageError.stale }
	}

	static func validateIdentityRequest(_ confirmed: ScanIdentityConfirmedRequest, in context: NSManagedObjectContext) throws {
		let request = confirmed.request
		let scanIDs = Set(request.pages.map(\.scanID))
		let pageIDs = request.pages.map(\.pageID)
		guard request.identityLayout != nil, scanIDs.count == 1, !pageIDs.isEmpty,
			Set(pageIDs).count == pageIDs.count,
			Set(confirmed.pageRevisions.keys) == Set(pageIDs),
			confirmed.pageRevisions == request.manualReviewRevisions else { throw ScanPackageError.stale }
		let scanID = scanIDs.first!
		let scan: Scan
		do { scan = try ScanPageIdentityValidation.uniqueScan(with: scanID, in: context) }
		catch { throw ScanPackageError.stale }
		guard scan.deletedAt == nil else { throw ScanPackageError.stale }
		do { _ = try ScanPageIdentityValidation.activeReferences(for: scan) }
		catch { throw ScanPackageError.stale }
		let selected = Set(pageIDs)
		let active = scan.capturesArray
		let currentSelectedIDs = active.compactMap(\.id).filter { selected.contains($0) }
		guard currentSelectedIDs == pageIDs else { throw ScanPackageError.stale }
		for pageID in pageIDs {
			guard let page = active.first(where: { $0.id == pageID }),
				confirmed.pageRevisions[pageID] == Int64(page.contentRevision) else { throw ScanPackageError.stale }
		}
	}

	static func missingRequiredItems(in package: ScanPackage) -> [ScanPackageItem] {
		package.itemsArray.filter { item in
			guard item.required else { return false }
			let sources = item.sourcesArray
			guard !sources.isEmpty else { return true }
			return sources.contains { association in
				guard let scan = association.scan, !scan.isDeleted, scan.deletedAt == nil else { return true }
				guard !scan.capturesArray.isEmpty else { return true }
				return (try? ScanPageIdentityValidation.activeReferences(for: scan)) == nil
			}
		}
	}

	static func orderedPages(in package: ScanPackage) throws -> [ScanPageReference] {
		var result: [ScanPageReference] = []
		for item in package.itemsArray {
			for association in item.sourcesArray {
				guard let scan = association.scan, !scan.isDeleted, scan.deletedAt == nil else { continue }
				do { result.append(contentsOf: try ScanPageIdentityValidation.activeReferences(for: scan)) }
				catch { throw ScanPackageError.stale }
			}
		}
		return result
	}
}

private struct ScanFolderDeletionMember {
	let objectID: NSManagedObjectID
	let id: UUID
	let locked: Bool
}

enum ScanFolderDeletionError: Error { case invalidFolder, trashedMember, stale, saveFailed }

extension Scan {
	var libraryTitle: String {
		if locked { return L10n.t("已锁定的扫描件", "Locked scan") }
		guard let title, !title.isEmpty else { return L10n.t("未命名", "Untitled") }
		return title
	}

	func searchMatches(_ query: String) -> [ScanSearchMatch] {
		let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !needle.isEmpty, !locked, !isDeleted, deletedAt == nil, let scanID = id else { return [] }
		return capturesArray.flatMap { page in
			guard let pageID = page.id else { return [ScanSearchMatch]() }
			return page.currentOCRItems.compactMap { item -> ScanSearchMatch? in
				guard let id = item.id, let text = item.effectiveText,
					text.localizedCaseInsensitiveContains(needle) else { return nil }
				return ScanSearchMatch(page: ScanPageReference(scanID: scanID, pageID: pageID), itemID: id, rect: item.displayBounds, snippet: text.trimmingCharacters(in: .whitespacesAndNewlines))
			}
		}
	}
}

extension Scan {
	var tags: [String] {
		get {
			guard let tagsJSON, let data = tagsJSON.data(using: .utf8),
				  let decoded = try? JSONDecoder().decode([String].self, from: data) else { return [] }
			return Self.normalizedTags(decoded)
		}
		set {
			let values = Self.normalizedTags(newValue)
			guard let data = try? JSONEncoder().encode(values) else { return }
			tagsJSON = String(decoding: data, as: UTF8.self)
		}
	}

	private static func normalizedTags(_ tags: [String]) -> [String] {
		var seen = Set<String>()
		return tags.compactMap { tag in
			let value = tag.trimmingCharacters(in: .whitespacesAndNewlines)
			let key = value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
			guard !value.isEmpty, seen.insert(key).inserted else { return nil }
			return value
		}
	}
}
