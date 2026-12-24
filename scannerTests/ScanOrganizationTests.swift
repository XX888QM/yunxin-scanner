import CoreData
import XCTest
@testable import scanner

private final class FailOnceSaveContext: NSManagedObjectContext {
	var saveCalls = 0
	var failNextSave = false
	var failOnSaveNumber: Int?

	override func save() throws {
		saveCalls += 1
		if failNextSave {
			failNextSave = false
			throw NSError(domain: "ScanOrganizationTests", code: 1)
		}
		if saveCalls == failOnSaveNumber {
			failOnSaveNumber = nil
			throw NSError(domain: "ScanOrganizationTests", code: 2)
		}
		try super.save()
	}
}

final class ScanOrganizationTests: XCTestCase {
	private struct PersistedPackageItem: Equatable {
		let id: UUID
		let order: Int32
		let sourceIDs: [UUID]
	}

	@MainActor
	func testBulkArchiveKeepsFoldersForTagOnlyAndRejectsChangedSelection() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let first = try fixture.makeScan(pageCount: 1)
		let second = try fixture.makeScan(pageCount: 1)
		let folder = try XCTUnwrap(ScanLibraryTools.createFolder("报销", in: context))
		let destination = try XCTUnwrap(ScanLibraryTools.createFolder("已归档", in: context))
		first.folder = folder
		second.folder = folder
		first.tags = ["差旅"]
		second.tags = ["发票"]
		XCTAssertTrue(ScanSave.context(context))

		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [first, second], reason: "test")
		try ScanLibraryTools.applyBulkArchive(to: [first, second], folderChange: .assign(destination), addingTag: nil, access: access, grant: grant, in: context)
		XCTAssertEqual(first.folder?.objectID, destination.objectID)
		XCTAssertEqual(second.folder?.objectID, destination.objectID)
		XCTAssertEqual(first.tags, ["差旅"])
		XCTAssertEqual(second.tags, ["发票"])

		let tagGrant = try await access.authorize(scans: [first, second], reason: "test")
		try ScanLibraryTools.applyBulkArchive(to: [first, second], folderChange: .unchanged, addingTag: "2026", access: access, grant: tagGrant, in: context)
		XCTAssertEqual(first.folder?.objectID, destination.objectID)
		XCTAssertEqual(second.folder?.objectID, destination.objectID)
		XCTAssertEqual(first.tags, ["差旅", "2026"])
		XCTAssertEqual(second.tags, ["发票", "2026"])

		let firstOnlyGrant = try await access.authorize(scans: [first], reason: "test")
		try ScanLibraryTools.applyBulkArchive(to: [first], folderChange: .assign(nil), addingTag: nil, access: access, grant: firstOnlyGrant, in: context)
		XCTAssertNil(first.folder)
		XCTAssertEqual(first.tags, ["差旅", "2026"])

		let firstTags = first.tags
		let secondTags = second.tags
		second.locked = true
		XCTAssertThrowsError(try ScanLibraryTools.applyBulkArchive(to: [first, second], folderChange: .assign(folder), addingTag: "不应写入", access: access, grant: tagGrant, in: context))
		XCTAssertNil(first.folder)
		XCTAssertEqual(second.folder?.objectID, destination.objectID)
		XCTAssertEqual(first.tags, firstTags)
		XCTAssertEqual(second.tags, secondTags)
	}

	@MainActor
	func testBulkArchiveSaveFailureRestoresFolderAndTags() async throws {
		let (persistence, context, storeURL) = try makeSaveFailureContext()
		defer { removeTestStore(storeURL, persistence: persistence) }
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(pageCount: 1)
		let originalFolder = try XCTUnwrap(ScanLibraryTools.createFolder("原资料夹", in: context))
		let destinationFolder = try XCTUnwrap(ScanLibraryTools.createFolder("目标资料夹", in: context))
		scan.folder = originalFolder
		scan.tags = ["原标签"]
		XCTAssertTrue(ScanSave.context(context))

		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "bulk archive save failure")
		context.failNextSave = true

		XCTAssertThrowsError(try ScanLibraryTools.applyBulkArchive(to: [scan], folderChange: .assign(destinationFolder), addingTag: "不应写入", access: access, grant: grant, in: context))
		XCTAssertEqual(scan.folder?.id, originalFolder.id)
		XCTAssertEqual(scan.tags, ["原标签"])

		XCTAssertTrue(ScanSave.context(context), "a later save must not persist the rejected batch archive")
		let readContext = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		readContext.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		var storedFolderID: UUID?
		var storedTags: [String] = []
		try readContext.performAndWait {
			let request = Scan.fetchRequest()
			request.fetchLimit = 1
			let stored = try XCTUnwrap(readContext.fetch(request).first)
			storedFolderID = stored.folder?.id
			storedTags = stored.tags
		}
		XCTAssertEqual(storedFolderID, originalFolder.id)
		XCTAssertEqual(storedTags, ["原标签"])
	}

	func testIncompleteExportIntentInvokesExplicitContinueForPDFAndZIP() {
		for format in [ScanPackageOutputFormat.pdf, .zip] {
			var state = ScanPackageExportRequestState()
			XCTAssertFalse(state.stage(format, hasMissingItems: true), "missing required items must ask before export")
			XCTAssertEqual(state.pendingFormat, format, "the action must be recorded after saving drafts")
			var resumed: ScanPackageOutputFormat?
			state.continueIncomplete { resumed = $0 }
			XCTAssertEqual(resumed, format, "explicit continue must invoke the same production start callback")
			XCTAssertTrue(state.allowsIncomplete)
		}
		var cancelled = ScanPackageExportRequestState()
		XCTAssertFalse(cancelled.stage(.pdf, hasMissingItems: true))
		cancelled.cancelOrInvalidate()
		var resumed = false
		cancelled.continueIncomplete { _ in resumed = true }
		XCTAssertFalse(resumed, "cancel returns to the checklist without exporting")
	}

	func testPackageImportOperationFreezesTargetCategoryAndRejectsObsoleteCompletions() throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let fixture = ScanTestFixture(context: persistence.container.viewContext)
		let first = try fixture.makeScan(pageCount: 0)
		let second = try fixture.makeScan(pageCount: 0)
		let firstID = first.objectID
		let secondID = second.objectID
		var state = ScanPackageImportState()
		let firstOperation = try XCTUnwrap(state.begin(targetItemID: firstID, category: .identity, kind: .photos))
		XCTAssertNil(state.begin(targetItemID: secondID, category: .receipt, kind: .files), "overlapping package imports are rejected")
		XCTAssertEqual(firstOperation.targetItemID, firstID)
		XCTAssertEqual(firstOperation.category, .identity)
		XCTAssertFalse(state.accepts(UUID()), "a stale cancellation/completion cannot match the active operation")
		XCTAssertEqual(state.finish(firstOperation.id), firstOperation)
		let secondOperation = try XCTUnwrap(state.begin(targetItemID: secondID, category: .receipt, kind: .files))
		XCTAssertNil(state.finish(firstOperation.id), "an obsolete callback cannot clear a newer target")
		XCTAssertTrue(state.accepts(secondOperation.id))
		XCTAssertEqual(secondOperation.category, .receipt)
	}

	func testSavedImportRemainsInLibraryWhenItsFrozenTargetItemWasDeleted() throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let package = try ScanPackages.create(name: "交接", template: .init(name: "Test", entries: [.init(title: "证件", required: true)]), in: context)
		let item = try XCTUnwrap(package.itemsArray.first)
		let frozenTarget = item.objectID
		try ScanPackages.delete(item, in: context)

		XCTAssertThrowsError(try ScanPackageImportTarget.associateSavedScan(scan, itemID: frozenTarget, in: context))
		XCTAssertFalse(scan.isDeleted, "a stale target never deletes the successfully imported source")
		XCTAssertEqual(try context.fetch(Scan.fetchRequest()).compactMap(\.id), [try XCTUnwrap(scan.id)])
	}

	func testPackageTaskIdentityDoesNotLetAnOldCompletionClearTheNewTask() {
		var state = ScanPackageTaskIdentityState()
		let oldTask = state.begin()
		let newTask = state.begin()
		XCTAssertFalse(state.finish(oldTask))
		XCTAssertEqual(state.currentID, newTask)
		XCTAssertEqual(state.cancel(), newTask)
		XCTAssertNil(state.currentID)
	}

	func testIdentityFormatPolicyKeepsOrdinaryFormatsAndForcesPackagePDF() {
		let jpeg = ScanExportRequest(pages: [], kind: .jpeg, options: ScanExportOptions(), targetBytes: nil, redactions: [], displayName: "test")
		XCTAssertEqual(ScanIdentityExportMode.ordinary.initialKind(seed: jpeg), .jpeg)
		XCTAssertTrue(ScanIdentityExportMode.ordinary.allowsFormatSelection)
		XCTAssertEqual(ScanIdentityExportMode.package.initialKind(seed: jpeg), .pdf)
		XCTAssertFalse(ScanIdentityExportMode.package.allowsFormatSelection)
	}

	func testPackageProvidedDefaultsAreLocalizedWithoutChangingUserValues() throws {
		let english = ScanPackageDefaults.templates(chinese: false)
		let chinese = ScanPackageDefaults.templates(chinese: true)
		XCTAssertEqual(english.map(\.name), ["Onboarding", "Enrollment", "Vehicle handover", "Reimbursement"])
		XCTAssertEqual(english[0].entries.map(\.title), ["Identity document", "Education certificate", "Bank card"])
		XCTAssertEqual(chinese[0].entries.map(\.title), ["身份证", "学历证明", "银行卡"])
		XCTAssertEqual(ScanPackageDefaults.incompleteSuffix(chinese: false), "-Incomplete")
		XCTAssertEqual(ScanPackageDefaults.incompleteSuffix(chinese: true), "-未齐全")
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let userTitle = "我自己的清单"
		let package = try ScanPackages.create(name: userTitle, template: .init(name: "自定义", entries: [.init(title: userTitle, required: true)]), in: persistence.container.viewContext)
		XCTAssertEqual(package.name, userTitle, "localizing defaults must not rewrite user-provided names")
		XCTAssertEqual(package.itemsArray.first?.title, userTitle, "localizing defaults must not rewrite user-provided checklist text")
	}

	func testSavedPackageTemplatePersistsStructureWithoutSourcesAndRejectsOverwrite() throws {
		let suite = "scanner-template-tests-\(UUID().uuidString)"
		let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
		defer { defaults.removePersistentDomain(forName: suite) }
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let source = try ScanTestFixture(context: persistence.container.viewContext).makeScan(pageCount: 1)
		let template = ScanPackageTemplate(name: "交接清单", entries: [
			.init(title: "驾驶证", required: true), .init(title: "车辆照片", required: false)
		])
		try ScanPackageTemplateStore.save(template, to: defaults)
		let restored = try XCTUnwrap(ScanPackageTemplateStore.load(from: defaults).first)
		XCTAssertEqual(restored.entries.map(\.title), ["驾驶证", "车辆照片"])
		XCTAssertEqual(restored.entries.map(\.required), [true, false])
		XCTAssertThrowsError(try ScanPackageTemplateStore.save(template, to: defaults))
		XCTAssertEqual(ScanPackageTemplateStore.load(from: defaults), [template])
		let package = try ScanPackages.create(name: "新交接", template: restored, in: persistence.container.viewContext)
		XCTAssertEqual(package.itemsArray.map { $0.title ?? "" }, ["驾驶证", "车辆照片"])
		XCTAssertEqual(package.itemsArray.map(\.required), [true, false])
		XCTAssertTrue(package.itemsArray.allSatisfy { $0.sourcesArray.isEmpty })
		XCTAssertEqual(source.capturesArray.count, 1)
		let malformedStoredValue = Data([0xFF])
		defaults.set(malformedStoredValue, forKey: "scanPackageTemplatesJSON")
		XCTAssertThrowsError(try ScanPackageTemplateStore.save(template, to: defaults))
		XCTAssertEqual(defaults.data(forKey: "scanPackageTemplatesJSON"), malformedStoredValue, "Rejected template saves preserve the previous stored data.")
	}

	func testDeletingPackagePreservesSources() throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let source = try ScanTestFixture(context: context).makeScan(pageCount: 2)
		let pages = source.capturesArray.map(\.imageData)
		let template = ScanPackageTemplate(name: "入职", entries: [.init(title: "身份证", required: true)])
		let package = try ScanPackages.create(name: "新员工", template: template, in: context)
		let item = try XCTUnwrap(package.itemsArray.first)
		try ScanPackages.addSource(source, to: item, in: context)

		try ScanPackages.delete(package, in: context)

		XCTAssertFalse(source.isDeleted)
		XCTAssertEqual(source.capturesArray.count, 2)
		XCTAssertEqual(source.capturesArray.map(\.imageData), pages)
		XCTAssertTrue(try context.fetch(ScanPackage.fetchRequest()).isEmpty)
		XCTAssertTrue(try context.fetch(ScanPackageItem.fetchRequest()).isEmpty)
		XCTAssertTrue(try context.fetch(ScanPackageSource.fetchRequest()).isEmpty)
	}

	func testTrashedSourceMakesChecklistIncomplete() throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let source = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let secondSource = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let template = ScanPackageTemplate(name: "入学", entries: [.init(title: "录取通知书", required: true)])
		let package = try ScanPackages.create(name: "入学材料", template: template, in: context)
		let item = try XCTUnwrap(package.itemsArray.first)
		try ScanPackages.addSource(source, to: item, in: context)
		try ScanPackages.addSource(secondSource, to: item, in: context)
		XCTAssertTrue(ScanPackages.missingRequiredItems(in: package).isEmpty)

		source.moveToTrash()

		XCTAssertEqual(ScanPackages.missingRequiredItems(in: package).count, 1)
	}

	func testTemplateDoesNotCarryPrivateAttachments() throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let source = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let template = ScanPackageTemplate(name: "报销", entries: [.init(title: "发票", required: true)])
		let first = try ScanPackages.create(name: "四月报销", template: template, in: context)
		try ScanPackages.addSource(source, to: try XCTUnwrap(first.itemsArray.first), in: context)

		let reused = try ScanPackages.create(name: "五月报销", template: template, in: context)

		XCTAssertEqual(reused.itemsArray.map(\.title), ["发票"])
		XCTAssertTrue(reused.itemsArray.allSatisfy { $0.sourcesArray.isEmpty })
		XCTAssertEqual(template.entries, [.init(title: "发票", required: true)])
	}

	func testPackagePagesPreserveRepeatedSourceOccurrencesAndPageOrder() throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let source = try ScanTestFixture(context: context).makeScan(pageCount: 2)
		let template = ScanPackageTemplate(name: "租车交接", entries: [
			.init(title: "交车照片", required: true), .init(title: "还车照片", required: false)
		])
		let package = try ScanPackages.create(name: "车辆交接", template: template, in: context)
		for item in package.itemsArray { try ScanPackages.addSource(source, to: item, in: context) }

		let references = try ScanPackages.orderedPages(in: package)

		XCTAssertEqual(references, [
			ScanPageReference(scanID: source.id!, pageID: source.capturesArray[0].id!),
			ScanPageReference(scanID: source.id!, pageID: source.capturesArray[1].id!),
			ScanPageReference(scanID: source.id!, pageID: source.capturesArray[0].id!),
			ScanPageReference(scanID: source.id!, pageID: source.capturesArray[1].id!)
		])
	}

	func testPackageSnapshotRejectsChecklistSourceAndPageChanges() throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 2)
		let package = try ScanPackages.create(name: "材料包", template: .init(name: "入职", entries: [.init(title: "证件", required: true)]), in: context)
		let item = try XCTUnwrap(package.itemsArray.first)
		try ScanPackages.addSource(scan, to: item, in: context)
		var snapshot = try ScanPackages.snapshot(package, in: context)
		XCTAssertNoThrow(try ScanPackages.validate(snapshot, package: package, in: context))

		try ScanPackages.update(item, title: "已更名", required: true, in: context)
		XCTAssertThrowsError(try ScanPackages.validate(snapshot, package: package, in: context))
		snapshot = try ScanPackages.snapshot(package, in: context)
		scan.capturesArray[0].rotationQuarterTurns = 1
		XCTAssertThrowsError(try ScanPackages.validate(snapshot, package: package, in: context), "page orientation contributes to rendered output")
	}

	func testPackageSnapshotAndOrderedPagesRejectLiveSourceAndPageIdentityLoss() throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 2)
		let package = try ScanPackages.create(name: "身份完整性", template: .init(name: "test", entries: [.init(title: "材料", required: true)]), in: context)
		let item = try XCTUnwrap(package.itemsArray.first)
		try ScanPackages.addSource(scan, to: item, in: context)

		let originalScanID = try XCTUnwrap(scan.id)
		scan.id = nil
		XCTAssertThrowsError(try ScanPackages.snapshot(package, in: context), "a live associated source without UUID must not become an empty/missing source")
		XCTAssertThrowsError(try ScanPackages.orderedPages(in: package))
		scan.id = originalScanID

		let firstPage = scan.capturesArray[0]
		let originalPageID = try XCTUnwrap(firstPage.id)
		firstPage.id = nil
		XCTAssertThrowsError(try ScanPackages.snapshot(package, in: context), "a live page without UUID must not be compact-mapped out")
		XCTAssertThrowsError(try ScanPackages.orderedPages(in: package))
		XCTAssertTrue(ScanPackages.missingRequiredItems(in: package).contains(where: { $0.objectID == item.objectID }), "a required source with an invalid live page identifier is never reported complete")
		firstPage.id = originalPageID

		scan.capturesArray[1].id = originalPageID
		XCTAssertThrowsError(try ScanPackages.snapshot(package, in: context), "duplicate page UUIDs make the output references ambiguous")
		XCTAssertThrowsError(try ScanPackages.orderedPages(in: package))
		scan.capturesArray[1].id = UUID()

		let source = try XCTUnwrap(item.sourcesArray.first)
		let unsavedScan = Scan(context: context)
		unsavedScan.createDefaults()
		unsavedScan.id = UUID()
		XCTAssertTrue(unsavedScan.objectID.isTemporaryID)
		source.scan = unsavedScan
		XCTAssertThrowsError(try ScanPackages.snapshot(package, in: context), "a UUID on a temporary source object is not a persistent identity")
		source.scan = scan
		context.delete(unsavedScan)

		let captureEntity = try XCTUnwrap(context.persistentStoreCoordinator?.managedObjectModel.entitiesByName["ScanCapture"])
		let temporaryPage = ScanCapture(entity: captureEntity, insertInto: context)
		temporaryPage.id = UUID()
		temporaryPage.parent = scan
		XCTAssertTrue(temporaryPage.objectID.isTemporaryID)
		XCTAssertThrowsError(try ScanPackages.snapshot(package, in: context), "a UUID on a temporary page object is not a persistent page identity")
		temporaryPage.parent = nil
		context.delete(temporaryPage)
	}

	func testPackageSnapshotRejectsDuplicateAssociationUUIDsAcrossItems() throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let package = try ScanPackages.create(name: "重复关联身份", template: .init(name: "test", entries: [
			.init(title: "第一项", required: true), .init(title: "第二项", required: false)
		]), in: context)
		let items = package.itemsArray
		let first = try ScanPackages.addSource(scan, to: try XCTUnwrap(items.first), in: context)
		let second = try ScanPackages.addSource(scan, to: try XCTUnwrap(items.last), in: context)
		XCTAssertNotEqual(first.id, second.id, "repeated use of one Scan is valid when associations have distinct UUIDs")
		second.id = first.id

		XCTAssertThrowsError(try ScanPackages.snapshot(package, in: context), "every association UUID in a package must be unique")
	}

	@MainActor
	func testPackageBuilderRejectsASecondStoredScanWithTheSameUUIDBeforeArtifacts() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let source = try fixture.makeScan(pageCount: 1)
		let duplicate = try fixture.makeScan(pageCount: 1)
		let scanID = try XCTUnwrap(source.id)
		let pageID = try XCTUnwrap(source.capturesArray.first?.id)
		try context.save()
		let package = try ScanPackages.create(name: "重复扫描件UUID", template: .init(name: "test", entries: [.init(title: "材料", required: true)]), in: context)
		try ScanPackages.addSource(source, to: try XCTUnwrap(package.itemsArray.first), in: context)
		let snapshot = try ScanPackages.snapshot(package, in: context)
		duplicate.id = scanID
		duplicate.capturesArray[0].id = pageID
		try context.save()
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [source], reason: "duplicate scan UUID test")
		let service = ScanExportService(access: access)

		do {
			_ = try await ScanPackageExportBuilder.prepare(package: package, snapshot: snapshot, sources: [source], identityRequests: [:], purpose: "测试", format: .pdf, grant: grant, context: context, exportService: service, validate: {})
			XCTFail("a UUID shared by two persisted Scan objects must not select either scan for export")
		} catch {}
	}

	func testConfirmedIdentityRequestRejectsAmbiguousStoredScanUUID() throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let source = try fixture.makeScan(pageCount: 1)
		let duplicate = try fixture.makeScan(pageCount: 1)
		source.scanCategory = .identity
		duplicate.scanCategory = .identity
		let scanID = try XCTUnwrap(source.id)
		let pageID = try XCTUnwrap(source.capturesArray.first?.id)
		duplicate.id = scanID
		duplicate.capturesArray[0].id = pageID
		try context.save()
		var request = ScanExportRequest(pages: [ScanPageReference(scanID: scanID, pageID: pageID)], kind: .pdf, options: ScanExportOptions(), targetBytes: nil, redactions: [], displayName: "identity")
		request.identityLayout = .pages
		request.manualReviewRevisions = [pageID: Int64(source.capturesArray[0].contentRevision)]
		let confirmed = ScanIdentityConfirmedRequest(request: request, pageRevisions: request.manualReviewRevisions)

		XCTAssertThrowsError(try ScanPackages.validateIdentityRequest(confirmed, in: context), "identity layout lookup must reject ambiguous stored Scan IDs")
	}

	@MainActor
	func testPackageBuilderRejectsPageIdentityLossBeforeProducingAnyArtifact() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let package = try ScanPackages.create(name: "构建身份校验", template: .init(name: "test", entries: [.init(title: "材料", required: true)]), in: context)
		try ScanPackages.addSource(scan, to: try XCTUnwrap(package.itemsArray.first), in: context)
		let snapshot = try ScanPackages.snapshot(package, in: context)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "package page identity test")
		scan.capturesArray[0].id = nil

		do {
			_ = try await ScanPackageExportBuilder.prepare(
				package: package,
				snapshot: snapshot,
				sources: [scan],
				identityRequests: [:],
				purpose: "交付",
				format: .pdf,
				grant: grant,
				context: context,
				exportService: ScanExportService(access: access),
				validate: {}
			)
			XCTFail("a stale package snapshot must stop the builder before creating output")
		} catch {}
	}

	@MainActor
	func testFolderDeletionNeedsLiveAuthorizationForEveryMemberAndRechecksMembershipAfterAwait() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let locked = try ScanTestFixture(context: context).makeScan(pageCount: 1, locked: true)
		let concurrent = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let folder = try XCTUnwrap(ScanLibraryTools.createFolder("受限资料夹", in: context))
		locked.folder = folder
		XCTAssertTrue(ScanSave.context(context))
		let denied = ScanAccessSession(authenticate: { _ in false }, isLibraryUnlocked: { true })
		do {
			try await ScanLibraryTools.deleteFolder(folder, access: denied, in: context)
			XCTFail("deleting a folder that contains a locked scan requires successful authorization")
		} catch {}
		XCTAssertFalse(folder.isDeleted)
		XCTAssertEqual(locked.folder?.id, folder.id)
		let access = ScanAccessSession(authenticate: { _ in
			concurrent.folder = folder
			_ = ScanSave.context(context)
			return true
		}, isLibraryUnlocked: { true })

		do {
			try await ScanLibraryTools.deleteFolder(folder, access: access, in: context)
			XCTFail("a source added while authorization is suspended must prevent folder deletion")
		} catch {}

		XCTAssertFalse(folder.isDeleted)
		XCTAssertEqual(locked.folder?.id, folder.id)
		XCTAssertEqual(concurrent.folder?.id, folder.id)
	}

	@MainActor
	func testFolderDeletionRejectsTrashedMembersAndAllowsEmptyFolder() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let folder = try XCTUnwrap(ScanLibraryTools.createFolder("含回收站成员", in: context))
		scan.folder = folder
		scan.deletedAt = Date()
		XCTAssertTrue(ScanSave.context(context))
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		do {
			try await ScanLibraryTools.deleteFolder(folder, access: access, in: context)
			XCTFail("a soft-deleted source cannot be authorized; deletion must not silently nullify it")
		} catch {}
		XCTAssertFalse(folder.isDeleted)
		XCTAssertEqual(scan.folder?.id, folder.id)

		let emptyFolder = try XCTUnwrap(ScanLibraryTools.createFolder("空资料夹", in: context))
		XCTAssertTrue(ScanSave.context(context))
		do { try await ScanLibraryTools.deleteFolder(emptyFolder, access: access, in: context) }
		catch { XCTFail("an empty folder has no protected members to authorize: \(error)") }
		XCTAssertTrue(emptyFolder.isDeleted)
	}

	@MainActor
	func testEmptyFolderDeletionRequiresLibraryAuthorizationAndPreservesFolderWhenDenied() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let folder = try XCTUnwrap(ScanLibraryTools.createFolder("锁定库中的空资料夹", in: context))
		XCTAssertTrue(ScanSave.context(context))
		var authenticationAttempts = 0
		let access = ScanAccessSession(authenticate: { _ in
			authenticationAttempts += 1
			return false
		}, isLibraryUnlocked: { false })

		do {
			try await ScanLibraryTools.deleteFolder(folder, access: access, in: context)
			XCTFail("an empty folder must still require library authorization while the library is locked")
		} catch {}

		XCTAssertEqual(authenticationAttempts, 1)
		XCTAssertFalse(folder.isDeleted)
		XCTAssertEqual(folder.name, "锁定库中的空资料夹")
		XCTAssertEqual(try persistedFolderNames(in: persistence), ["锁定库中的空资料夹"])
	}

	func testFailedFolderPinRestoresValueAndPreservesUnrelatedPendingEdit() throws {
		let (persistence, context, storeURL) = try makeSaveFailureContext()
		defer { removeTestStore(storeURL, persistence: persistence) }
		let folder = try XCTUnwrap(ScanLibraryTools.createFolder("置顶失败", in: context))
		XCTAssertTrue(ScanSave.context(context))
		let unrelated = try ScanTestFixture(context: context).makeScan(pageCount: 0)
		unrelated.title = "保留的其他更改"
		context.failNextSave = true

		XCTAssertFalse(ScanLibraryTools.setPinned(true, for: folder, in: context))

		XCTAssertFalse(folder.pinned)
		XCTAssertEqual(unrelated.title, "保留的其他更改")
		XCTAssertTrue(context.hasChanges)
		XCTAssertTrue(ScanSave.context(context))
		XCTAssertEqual(try persistedFolderPins(in: persistence), [false], "a later save must not persist the rejected pin")
	}

	private func makeSaveFailureContext() throws -> (PersistenceController, FailOnceSaveContext, URL) {
		let url = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-organization-retry-\(UUID().uuidString).sqlite")
		let persistence = PersistenceController(inMemory: false, storeURL: url, cloudKitEnabled: false)
		if let error = persistence.loadError { throw error }
		let context = FailOnceSaveContext(concurrencyType: .mainQueueConcurrencyType)
		context.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
		return (persistence, context, url)
	}

	private func removeTestStore(_ url: URL, persistence: PersistenceController) {
		if let store = persistence.container.persistentStoreCoordinator.persistentStores.first {
			try? persistence.container.persistentStoreCoordinator.remove(store)
		}
		for suffix in ["", "-shm", "-wal"] {
			try? FileManager.default.removeItem(atPath: url.path + suffix)
		}
		try? FileManager.default.removeItem(at: url.appendingPathExtension("normalized-v2"))
	}

	private func persistedFolderNames(in persistence: PersistenceController) throws -> [String] {
		let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		context.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		var names: [String] = []
		var fetchError: Error?
		context.performAndWait {
			do { names = try context.fetch(ScanFolder.fetchRequest()).compactMap(\.name) }
			catch { fetchError = error }
		}
		if let fetchError { throw fetchError }
		return names.sorted()
	}

	private func persistedFolderPins(in persistence: PersistenceController) throws -> [Bool] {
		let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		context.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		return try context.performAndWait { try context.fetch(ScanFolder.fetchRequest()).map(\.pinned) }
	}

	private func persistedScanTitles(in persistence: PersistenceController) throws -> [String] {
		let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		context.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		var titles: [String] = []
		var fetchError: Error?
		context.performAndWait {
			do { titles = try context.fetch(Scan.fetchRequest()).compactMap(\.title) }
			catch { fetchError = error }
		}
		if let fetchError { throw fetchError }
		return titles
	}

	private func persistedPackageItems(_ packageID: UUID, in persistence: PersistenceController) throws -> [PersistedPackageItem] {
		let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		context.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		return try context.performAndWait {
			let request = ScanPackage.fetchRequest()
			request.predicate = NSPredicate(format: "id == %@", packageID as NSUUID)
			guard let package = try context.fetch(request).first else { return [] }
			return package.itemsArray.map { item in PersistedPackageItem(id: item.id!, order: item.order, sourceIDs: item.sourcesArray.compactMap { $0.id }) }
		}
	}

	private func persistedPageData(for scanIDs: Set<UUID>, in persistence: PersistenceController) throws -> [UUID: [Data]] {
		let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		context.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		return try context.performAndWait {
			let scans = try context.fetch(Scan.fetchRequest())
			return Dictionary(uniqueKeysWithValues: scans.compactMap { scan -> (UUID, [Data])? in
				guard let id = scan.id, scanIDs.contains(id) else { return nil }
				return (id, scan.capturesArray.compactMap(\.imageData))
			})
		}
	}

	func testDeletingPackageItemAndCompactingOrderUsesOneSave() throws {
		let (persistence, context, storeURL) = try makeSaveFailureContext()
		defer { removeTestStore(storeURL, persistence: persistence); ScanPageTransaction.beforeSaveForTesting = nil }
		let fixture = ScanTestFixture(context: context)
		let firstScan = try fixture.makeScan(pageCount: 1)
		let secondScan = try fixture.makeScan(pageCount: 2)
		let originalPageData = [try XCTUnwrap(firstScan.id): firstScan.capturesArray.compactMap(\.imageData), try XCTUnwrap(secondScan.id): secondScan.capturesArray.compactMap(\.imageData)]
		let package = try ScanPackages.create(name: "单次删除", template: .init(name: "test", entries: [
			.init(title: "删除", required: true), .init(title: "保留A", required: false), .init(title: "保留B", required: true)
		]), in: context)
		let items = package.itemsArray
		try ScanPackages.addSource(firstScan, to: items[0], in: context)
		try ScanPackages.addSource(secondScan, to: items[0], in: context)
		try ScanPackages.addSource(firstScan, to: items[2], in: context)
		let packageID = try XCTUnwrap(package.id)
		let removedItemID = try XCTUnwrap(items[0].id)
		let beforeUpdatedAt = package.updatedAt
		var saveBoundaryCalls = 0
		ScanPageTransaction.beforeSaveForTesting = { saveBoundaryCalls += 1 }

		try ScanPackages.delete(items[0], in: context)

		XCTAssertEqual(saveBoundaryCalls, 1, "deleting an item and compacting order is one durable operation")
		XCTAssertEqual(package.itemsArray.compactMap(\.id), Array(items.dropFirst()).compactMap(\.id))
		XCTAssertEqual(package.itemsArray.map(\.order), [0, 1])
		XCTAssertNotEqual(package.updatedAt, beforeUpdatedAt)
		XCTAssertEqual(try persistedPackageItems(packageID, in: persistence).map(\.id), Array(items.dropFirst()).compactMap(\.id))
		XCTAssertFalse(firstScan.isDeleted)
		XCTAssertFalse(secondScan.isDeleted)
		XCTAssertTrue(try context.fetch(Scan.fetchRequest()).contains(where: { $0.id == firstScan.id }))
		XCTAssertTrue(try context.fetch(Scan.fetchRequest()).contains(where: { $0.id == secondScan.id }))
		XCTAssertEqual(try persistedPageData(for: Set(originalPageData.keys), in: persistence), originalPageData)
		XCTAssertNotEqual(removedItemID, package.itemsArray.first?.id)
	}

	func testRemovingPackageSourceAndCompactingOrderUsesOneSave() throws {
		let (persistence, context, storeURL) = try makeSaveFailureContext()
		defer { removeTestStore(storeURL, persistence: persistence); ScanPageTransaction.beforeSaveForTesting = nil }
		let fixture = ScanTestFixture(context: context)
		let scans = try (0..<3).map { _ in try fixture.makeScan(pageCount: 1) }
		let originalPageData = Dictionary(uniqueKeysWithValues: scans.map { ($0.id!, $0.capturesArray.compactMap(\.imageData)) })
		let package = try ScanPackages.create(name: "单次移除来源", template: .init(name: "test", entries: [.init(title: "证件", required: true)]), in: context)
		let item = try XCTUnwrap(package.itemsArray.first)
		for scan in scans { try ScanPackages.addSource(scan, to: item, in: context) }
		let packageID = try XCTUnwrap(package.id)
		let itemID = try XCTUnwrap(item.id)
		let sourceIDs = item.sourcesArray.compactMap(\.id)
		let beforeUpdatedAt = package.updatedAt
		var saveBoundaryCalls = 0
		ScanPageTransaction.beforeSaveForTesting = { saveBoundaryCalls += 1 }

		try ScanPackages.removeSource(try XCTUnwrap(item.sourcesArray.first), in: context)

		XCTAssertEqual(saveBoundaryCalls, 1, "unlinking and compacting source order is one durable operation")
		XCTAssertEqual(item.sourcesArray.compactMap(\.id), Array(sourceIDs.dropFirst()))
		XCTAssertEqual(item.sourcesArray.map(\.order), [0, 1])
		XCTAssertNotEqual(package.updatedAt, beforeUpdatedAt)
		let persisted = try XCTUnwrap(persistedPackageItems(packageID, in: persistence).first(where: { $0.id == itemID }))
		XCTAssertEqual(persisted.sourceIDs, Array(sourceIDs.dropFirst()))
		for scan in scans { XCTAssertFalse(scan.isDeleted) }
		XCTAssertEqual(Set(try context.fetch(Scan.fetchRequest()).compactMap(\.id)), Set(scans.compactMap(\.id)))
		XCTAssertEqual(try persistedPageData(for: Set(originalPageData.keys), in: persistence), originalPageData)
	}

	func testFailedPackageItemDeleteRestoresItemsAndSourcesBeforeLaterSave() throws {
		let (persistence, context, storeURL) = try makeSaveFailureContext()
		defer { removeTestStore(storeURL, persistence: persistence); ScanPageTransaction.beforeSaveForTesting = nil }
		let fixture = ScanTestFixture(context: context)
		let sourceA = try fixture.makeScan(pageCount: 1)
		let sourceB = try fixture.makeScan(pageCount: 1)
		let package = try ScanPackages.create(name: "删除失败回滚", template: .init(name: "test", entries: [.init(title: "删除", required: true), .init(title: "保留", required: false)]), in: context)
		let items = package.itemsArray
		try ScanPackages.addSource(sourceA, to: items[0], in: context)
		try ScanPackages.addSource(sourceB, to: items[0], in: context)
		let packageID = try XCTUnwrap(package.id)
		let oldItemRows = try persistedPackageItems(packageID, in: persistence)
		let unrelated = try fixture.makeScan(pageCount: 0)
		unrelated.title = "失败删除之外的更改"
		ScanPageTransaction.beforeSaveForTesting = { throw CocoaError(.fileWriteUnknown) }

		XCTAssertThrowsError(try ScanPackages.delete(items[0], in: context))
		ScanPageTransaction.beforeSaveForTesting = nil

		XCTAssertFalse(items[0].isDeleted)
		XCTAssertEqual(package.itemsArray.map(\.id), items.compactMap(\.id))
		XCTAssertEqual(package.itemsArray.map(\.order), [0, 1])
		XCTAssertEqual(items[0].sourcesArray.compactMap(\.scan?.id), [sourceA.id, sourceB.id])
		XCTAssertFalse(sourceA.isDeleted)
		XCTAssertFalse(sourceB.isDeleted)
		XCTAssertEqual(try persistedPackageItems(packageID, in: persistence), oldItemRows)
		XCTAssertTrue(ScanSave.context(context), "an unrelated save after the failure remains possible")
		XCTAssertEqual(try persistedPackageItems(packageID, in: persistence), oldItemRows, "the rejected item delete must not leak into the unrelated save")
		XCTAssertEqual(try persistedScanTitles(in: persistence).filter { $0 == "失败删除之外的更改" }.count, 1)
	}

	func testFailedPackageSourceRemovalRestoresAssociationsBeforeLaterSave() throws {
		let (persistence, context, storeURL) = try makeSaveFailureContext()
		defer { removeTestStore(storeURL, persistence: persistence); ScanPageTransaction.beforeSaveForTesting = nil }
		let fixture = ScanTestFixture(context: context)
		let sourceA = try fixture.makeScan(pageCount: 1)
		let sourceB = try fixture.makeScan(pageCount: 1)
		let package = try ScanPackages.create(name: "来源移除回滚", template: .init(name: "test", entries: [.init(title: "项目", required: true)]), in: context)
		let item = try XCTUnwrap(package.itemsArray.first)
		try ScanPackages.addSource(sourceA, to: item, in: context)
		try ScanPackages.addSource(sourceB, to: item, in: context)
		let packageID = try XCTUnwrap(package.id)
		let oldItemRows = try persistedPackageItems(packageID, in: persistence)
		let firstSource = try XCTUnwrap(item.sourcesArray.first)
		let unrelated = try fixture.makeScan(pageCount: 0)
		unrelated.title = "来源移除之外的更改"
		ScanPageTransaction.beforeSaveForTesting = { throw CocoaError(.fileWriteUnknown) }

		XCTAssertThrowsError(try ScanPackages.removeSource(firstSource, in: context))
		ScanPageTransaction.beforeSaveForTesting = nil

		XCTAssertFalse(firstSource.isDeleted)
		XCTAssertEqual(item.sourcesArray.compactMap(\.id), oldItemRows.first?.sourceIDs)
		XCTAssertEqual(item.sourcesArray.map(\.order), [0, 1])
		XCTAssertEqual(item.sourcesArray.compactMap(\.scan?.id), [sourceA.id, sourceB.id])
		XCTAssertFalse(sourceA.isDeleted)
		XCTAssertFalse(sourceB.isDeleted)
		XCTAssertTrue(ScanSave.context(context))
		XCTAssertEqual(try persistedPackageItems(packageID, in: persistence), oldItemRows, "the failed unlink must not be saved by a later unrelated save")
		XCTAssertEqual(try persistedScanTitles(in: persistence).filter { $0 == "来源移除之外的更改" }.count, 1)
	}

	func testFailedFolderRenameRestoresNameWithoutLosingUnrelatedEdit() throws {
		let (persistence, context, storeURL) = try makeSaveFailureContext()
		defer { removeTestStore(storeURL, persistence: persistence) }
		let folder = try XCTUnwrap(ScanLibraryTools.createFolder("原名", in: context))
		XCTAssertTrue(ScanSave.context(context))
		let unrelated = try ScanTestFixture(context: context).makeScan(pageCount: 0)
		unrelated.title = "保留未提交标题"
		context.failNextSave = true

		XCTAssertFalse(ScanLibraryTools.renameFolder(folder, to: "新名", in: context))

		XCTAssertEqual(folder.name, "原名")
		XCTAssertEqual(unrelated.title, "保留未提交标题")
		XCTAssertTrue(context.hasChanges)
		XCTAssertTrue(ScanSave.context(context))
		XCTAssertEqual(try persistedFolderNames(in: persistence), ["原名"], "a later unrelated save cannot persist the failed rename")
		XCTAssertEqual(try persistedScanTitles(in: persistence), ["保留未提交标题"])
	}

	@MainActor
	func testFailedFolderAssignmentAndTagSaveRestoreOnlyTheirChanges() async throws {
		let (persistence, context, storeURL) = try makeSaveFailureContext()
		defer { removeTestStore(storeURL, persistence: persistence) }
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let originalFolder = try XCTUnwrap(ScanLibraryTools.createFolder("原资料夹", in: context))
		let replacementFolder = try XCTUnwrap(ScanLibraryTools.createFolder("替换资料夹", in: context))
		scan.folder = originalFolder
		scan.tags = ["原标签"]
		XCTAssertTrue(ScanSave.context(context))
		let oldLastUpdate = scan.lastUpdate
		let oldTagsJSON = scan.tagsJSON
		let unrelated = try ScanTestFixture(context: context).makeScan(pageCount: 0)
		unrelated.title = "未提交的其他更改"
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "organization save failure")
		context.failNextSave = true

		XCTAssertFalse(try ScanLibraryTools.setFolder(replacementFolder, for: scan, access: access, grant: grant, in: context))

		XCTAssertEqual(scan.folder?.id, originalFolder.id)
		XCTAssertEqual(scan.lastUpdate, oldLastUpdate)
		XCTAssertEqual(unrelated.title, "未提交的其他更改")
		XCTAssertTrue(context.hasChanges)
		context.failNextSave = true

		XCTAssertFalse(ScanLibraryTools.setTags(["新标签", "第二标签"], for: scan, access: access, grant: grant, in: context))

		XCTAssertEqual(scan.tagsJSON, oldTagsJSON)
		XCTAssertEqual(scan.lastUpdate, oldLastUpdate)
		XCTAssertEqual(unrelated.title, "未提交的其他更改")
		XCTAssertTrue(ScanSave.context(context))
		let storedContext = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		storedContext.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		try storedContext.performAndWait {
			let stored = try XCTUnwrap(try storedContext.existingObject(with: scan.objectID) as? Scan)
			let savedUnrelated = try XCTUnwrap(try storedContext.existingObject(with: unrelated.objectID) as? Scan)
			XCTAssertEqual(stored.folder?.id, originalFolder.id)
			XCTAssertEqual(stored.tagsJSON, oldTagsJSON)
			XCTAssertEqual(stored.lastUpdate, oldLastUpdate)
			XCTAssertEqual(savedUnrelated.title, "未提交的其他更改")
		}
	}

	@MainActor
	func testFailedFolderDeleteRestoresFolderAndAssignmentsBeforeLaterSave() async throws {
		let (persistence, context, storeURL) = try makeSaveFailureContext()
		defer { removeTestStore(storeURL, persistence: persistence); ScanPageTransaction.beforeSaveForTesting = nil }
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 2)
		let sourceTitle = try XCTUnwrap(scan.title)
		let scanID = try XCTUnwrap(scan.id)
		let pageData = scan.capturesArray.compactMap(\.imageData)
		let folder = try XCTUnwrap(ScanLibraryTools.createFolder("需保留", in: context))
		scan.folder = folder
		let pageBytes = scan.capturesArray.compactMap(\.imageData)
		XCTAssertTrue(ScanSave.context(context))
		let unrelated = try ScanTestFixture(context: context).makeScan(pageCount: 0)
		unrelated.title = "保留其他写入"
		ScanPageTransaction.beforeSaveForTesting = { throw CocoaError(.fileWriteUnknown) }
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })

		do {
			try await ScanLibraryTools.deleteFolder(folder, access: access, in: context)
			XCTFail("a failed isolated deletion transaction must report failure")
		} catch {}
		ScanPageTransaction.beforeSaveForTesting = nil

		XCTAssertFalse(folder.isDeleted)
		XCTAssertEqual(scan.folder?.id, folder.id)
		XCTAssertEqual(scan.capturesArray.compactMap(\.imageData), pageBytes)
		XCTAssertEqual(unrelated.title, "保留其他写入")
		XCTAssertTrue(ScanSave.context(context), "a following unrelated save remains possible")
		XCTAssertEqual(try persistedFolderNames(in: persistence), ["需保留"], "the failed delete must not be committed later")
		XCTAssertEqual(Set(try persistedScanTitles(in: persistence)), Set([sourceTitle, "保留其他写入"]))
		XCTAssertEqual(try persistedPageData(for: [scanID], in: persistence)[scanID], pageData)
	}

	func testFailedFolderCreationRetryCommitsOneFolderAndUnrelatedEdit() throws {
		let (persistence, context, storeURL) = try makeSaveFailureContext()
		defer { removeTestStore(storeURL, persistence: persistence) }
		context.failNextSave = true
		let draft = "重试资料夹"
		XCTAssertFalse(ScanLibraryTools.createAndSaveFolder(draft, in: context))
		XCTAssertEqual(context.saveCalls, 1)
		XCTAssertEqual(draft, "重试资料夹")
		XCTAssertFalse(context.insertedObjects.contains { $0 is ScanFolder && !$0.isDeleted })

		let scanEntity = try XCTUnwrap(context.persistentStoreCoordinator?.managedObjectModel.entitiesByName["Scan"])
		let unrelated = Scan(entity: scanEntity, insertInto: context)
		unrelated.createDefaults()
		unrelated.title = "保留的其他修改"
		XCTAssertTrue(ScanSave.context(context))
		XCTAssertEqual(context.saveCalls, 2)
		XCTAssertEqual(try persistedFolderNames(in: persistence), [], "an unrelated save must not commit the failed folder")

		XCTAssertTrue(ScanLibraryTools.createAndSaveFolder(draft, in: context), "explicit retry should create A once")
		XCTAssertTrue(ScanLibraryTools.createAndSaveFolder("B", in: context))
		XCTAssertEqual(context.saveCalls, 4)
		XCTAssertEqual(try persistedFolderNames(in: persistence), ["B", "重试资料夹"])
		XCTAssertEqual(try persistedScanTitles(in: persistence), ["保留的其他修改"])
	}

	func testFailedFolderCreationCannotBeCommittedByUnrelatedSave() throws {
		let (persistence, context, storeURL) = try makeSaveFailureContext()
		defer { removeTestStore(storeURL, persistence: persistence) }
		XCTAssertTrue(ScanLibraryTools.createAndSaveFolder("固定A", in: context))
		context.failNextSave = true
		XCTAssertFalse(ScanLibraryTools.createAndSaveFolder("失败A", in: context))
		XCTAssertFalse(context.insertedObjects.contains { $0 is ScanFolder && !$0.isDeleted })
		let scanEntity = try XCTUnwrap(context.persistentStoreCoordinator?.managedObjectModel.entitiesByName["Scan"])
		let unrelated = Scan(entity: scanEntity, insertInto: context)
		unrelated.createDefaults()
		unrelated.title = "其他更改"
		XCTAssertTrue(ScanSave.context(context), "an unrelated save must leave no failed folder intent behind")
		XCTAssertEqual(try persistedFolderNames(in: persistence), ["固定A"])

		XCTAssertTrue(ScanLibraryTools.createAndSaveFolder("B", in: context))
		XCTAssertEqual(try persistedFolderNames(in: persistence), ["B", "固定A"])
		XCTAssertEqual(try persistedScanTitles(in: persistence), ["其他更改"])
	}

	func testFailedFolderRenameRetryCallsSaveAndPersistsName() throws {
		let (persistence, context, storeURL) = try makeSaveFailureContext()
		defer { removeTestStore(storeURL, persistence: persistence) }
		let folder = try XCTUnwrap(ScanLibraryTools.createFolder("原名称", in: context))
		XCTAssertTrue(ScanSave.context(context))
		let startingCalls = context.saveCalls
		context.failNextSave = true
		XCTAssertFalse(ScanLibraryTools.renameFolder(folder, to: "新名称", in: context))
		XCTAssertEqual(context.saveCalls, startingCalls + 1)
		XCTAssertEqual(try persistedFolderNames(in: persistence), ["原名称"])

		XCTAssertTrue(ScanLibraryTools.renameFolder(folder, to: "新名称", in: context))
		XCTAssertEqual(context.saveCalls, startingCalls + 2, "same-name retry must call save again")
		XCTAssertEqual(try persistedFolderNames(in: persistence), ["新名称"])
	}

	@MainActor
	func testTagAggregationRequiresForegroundAndGlobalLibraryAccessForUnlockedScans() throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		scan.tags = ["可见标签"]
		var libraryUnlocked = true
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { libraryUnlocked })
		let availableTags = { ScanLibraryTools.tags(from: [scan]) { item in
			ScanLibraryTools.canReadProtectedMetadata(item, access: access, grant: nil)
		} }
		access.sceneDidChange(.active)
		XCTAssertEqual(availableTags(), ["可见标签"])
		access.sceneDidChange(.inactive)
		XCTAssertEqual(availableTags(), [])
		access.sceneDidChange(.active)
		libraryUnlocked = false
		XCTAssertEqual(availableTags(), [])
	}

	@MainActor
	func testFolderDeletionOnlyRemovesClassification() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 2)
		let folder = ScanLibraryTools.createFolder("项目", in: context)!
		let pages = scan.capturesArray
		try ScanTestFixture(context: context).setLines([("保留的识别文字", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1))], on: pages[0])
		let ocrItem = try XCTUnwrap(pages[0].recognizedItemsArray.first)
		let pageData = pages.map(\.imageData)
		scan.folder = folder
		XCTAssertTrue(ScanSave.context(context))
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		try await ScanLibraryTools.deleteFolder(folder, access: access, in: context)
		try context.save()
		XCTAssertFalse(scan.isDeleted)
		XCTAssertEqual(scan.capturesArray.count, 2)
		XCTAssertEqual(scan.capturesArray.map(\.imageData), pageData)
		XCTAssertEqual(scan.capturesArray[0].recognizedItemsArray.map(\.objectID), [ocrItem.objectID])
		XCTAssertEqual(scan.capturesArray[0].currentOCRItems.first?.effectiveText, "保留的识别文字")
		XCTAssertNil(scan.folder)
	}

	func testSearchMatchesUseFreshUnlockedOCRAndRotatedStableIDs() throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(pageCount: 2)
		let stalePage = scan.capturesArray[0]
		try fixture.setLines([("旧文字", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1))], on: stalePage)
		stalePage.imageRevision += 1
		let matchPage = scan.capturesArray[1]
		matchPage.rotationQuarterTurns = 1
		try fixture.setLines([("  Hello 世界 \n", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1))], on: matchPage)
		let item = try XCTUnwrap(matchPage.recognizedItemsArray.first)
		let results = scan.searchMatches("HELLO")
		XCTAssertEqual(results.map(\.page), [ScanPageReference(scanID: scan.id!, pageID: matchPage.id!)])
		XCTAssertEqual(results.map(\.itemID), [item.id!])
		XCTAssertEqual(results.first?.rect, CGRect(x: 0.2, y: 0.6, width: 0.1, height: 0.3))
		XCTAssertEqual(results.first?.snippet, "Hello 世界")
		let savedMatch = try XCTUnwrap(results.first)
		XCTAssertEqual(savedMatch.current(in: scan)?.snippet, "Hello 世界", "Current highlights must trim surrounding OCR whitespace the same way search results do.")
		matchPage.rotationQuarterTurns = 3
		let updatedMatch = try XCTUnwrap(savedMatch.current(in: scan))
		XCTAssertEqual(updatedMatch.rect.minX, 0.7, accuracy: 0.000001)
		XCTAssertEqual(updatedMatch.rect.minY, 0.1, accuracy: 0.000001)
		XCTAssertEqual(updatedMatch.rect.width, 0.1, accuracy: 0.000001)
		XCTAssertEqual(updatedMatch.rect.height, 0.3, accuracy: 0.000001)
		matchPage.imageRevision += 1
		XCTAssertNil(savedMatch.current(in: scan), "stale OCR must not keep a previous highlight")
		matchPage.imageRevision -= 1
		XCTAssertTrue(scan.searchMatches("旧文字").isEmpty)
		scan.moveToTrash()
		XCTAssertTrue(scan.searchMatches("Hello").isEmpty)
		scan.restoreFromTrash()
		scan.locked = true
		XCTAssertTrue(scan.searchMatches("Hello").isEmpty)
	}

	@MainActor
	func testLockedTagsRequireLiveAccessAndStaleGrantCannotChangeFolder() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1, locked: true)
		let original = try XCTUnwrap(ScanLibraryTools.createFolder("受限", in: context))
		let replacement = try XCTUnwrap(ScanLibraryTools.createFolder("替换", in: context))
		scan.tags = ["机密标签"]
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "测试")
		XCTAssertTrue(try ScanLibraryTools.setFolder(original, for: scan, access: access, grant: grant, in: context))
		XCTAssertTrue(ScanSave.context(context))
		XCTAssertTrue(ScanLibraryTools.canReadProtectedMetadata(scan, access: access, grant: grant))
		XCTAssertEqual(ScanLibraryTools.tags(from: [scan]) { ScanLibraryTools.canReadProtectedMetadata($0, access: access, grant: grant) }, ["机密标签"])
		access.invalidate()
		XCTAssertFalse(ScanLibraryTools.canReadProtectedMetadata(scan, access: access, grant: grant))
		XCTAssertEqual(ScanLibraryTools.tags(from: [scan]) { ScanLibraryTools.canReadProtectedMetadata($0, access: access, grant: grant) }, [])
		XCTAssertFalse(ScanLibraryFilter(tags: ["机密标签"]).matches(scan))
		XCTAssertFalse(ScanLibraryFilter(folderID: original.id).matches(scan))
		do {
			_ = try ScanLibraryTools.setFolder(replacement, for: scan, access: access, grant: grant, in: context)
			XCTFail("stale access grant must not change a locked scan folder")
		} catch {}
		XCTAssertEqual(scan.folder?.id, original.id)
	}

	func testLockedTagsAreHiddenFromAggregationAndFiltersWithoutAccess() throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1, locked: true)
		let folder = try XCTUnwrap(ScanLibraryTools.createFolder("受限", in: context))
		scan.folder = folder
		scan.tags = ["机密标签"]
		XCTAssertEqual(ScanLibraryTools.tags(from: [scan]) { _ in false }, [])
		XCTAssertFalse(ScanLibraryFilter(tags: ["机密标签"]).matches(scan))
		XCTAssertFalse(ScanLibraryFilter(folderID: folder.id).matches(scan))
		XCTAssertEqual(ScanLibraryTools.tags(from: [scan]) { _ in true }, ["机密标签"])
		XCTAssertTrue(ScanLibraryFilter(tags: ["机密标签"]).matches(scan, canReadProtectedMetadata: true))
		XCTAssertTrue(ScanLibraryFilter(folderID: folder.id).matches(scan, canReadProtectedMetadata: true))
	}

	@MainActor
	func testFolderAssignmentRemovalAndRenamePersistOnlyValidNames() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let folder = try XCTUnwrap(ScanLibraryTools.createFolder("工作", in: context))
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "测试")
		XCTAssertTrue(try ScanLibraryTools.setFolder(folder, for: scan, access: access, grant: grant, in: context))
		XCTAssertEqual(scan.folder?.id, folder.id)
		XCTAssertFalse(ScanLibraryTools.renameFolder(folder, to: " \n ", in: context))
		XCTAssertEqual(folder.name, "工作")
		XCTAssertTrue(ScanLibraryTools.renameFolder(folder, to: "  项目  ", in: context))
		XCTAssertEqual(folder.name, "项目")
		XCTAssertTrue(try ScanLibraryTools.setFolder(nil, for: scan, access: access, grant: grant, in: context))
		XCTAssertNil(scan.folder)
		XCTAssertTrue(ScanSave.context(context))
	}

	func testAspectFillHighlightTracksCropForEveryQuarterTurn() {
		let source = CGSize(width: 400, height: 200)
		let displayed = [
			CGRect(x: 0.1, y: 0.2, width: 0.15, height: 0.1),
			CGRect(x: 0.2, y: 0.75, width: 0.1, height: 0.15),
			CGRect(x: 0.75, y: 0.7, width: 0.15, height: 0.1),
			CGRect(x: 0.1, y: 0.1, width: 0.1, height: 0.15),
		]
		let expected = [
			CGRect(x: -35.2, y: 58.8, width: 25.2, height: 8.4),
			CGRect(x: 12.8, y: -9.2, width: 6.4, height: 19.2),
			CGRect(x: 74, y: 16.8, width: 25.2, height: 8.4),
			CGRect(x: 6.4, y: 74, width: 6.4, height: 19.2),
		]
		for turn in 0..<4 {
			let actual = ScanPageGeometry.aspectFillRect(displayed[turn], sourceSize: source, clockwiseQuarterTurns: Int16(turn), containerSize: CGSize(width: 64, height: 84))
			XCTAssertEqual(actual.origin.x, expected[turn].origin.x, accuracy: 0.000001)
			XCTAssertEqual(actual.origin.y, expected[turn].origin.y, accuracy: 0.000001)
			XCTAssertEqual(actual.width, expected[turn].width, accuracy: 0.000001)
			XCTAssertEqual(actual.height, expected[turn].height, accuracy: 0.000001)
		}
	}


	func testFilterCombinesCaseInsensitiveQueryInclusiveDatesAndTags() throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		scan.title = "Work 计划"
		scan.timestamp = Date(timeIntervalSince1970: 1_700_000_000)
		scan.tags = [" Work ", "work", "客户"]
		let filter = ScanLibraryFilter(query: "WORK", startDate: scan.timestamp, endDate: scan.timestamp, tags: ["客户", "work"])
		XCTAssertTrue(filter.matches(scan))
		XCTAssertTrue(ScanLibraryFilter(query: "计划").matches(scan))
		XCTAssertEqual(scan.tags, ["Work", "客户"])
		var outside = filter
		outside.endDate = Calendar.current.date(byAdding: .day, value: -1, to: scan.timestamp!)
		XCTAssertFalse(outside.matches(scan))
		XCTAssertFalse(ScanLibraryFilter(query: "other").matches(scan))
	}

	func testFolderNamesTrimRejectEmptyAndPinDoesNotChangeFavorite() throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		XCTAssertNil(ScanLibraryTools.createFolder("  \n ", in: context))
		let folder = try XCTUnwrap(ScanLibraryTools.createFolder("  工作  ", in: context))
		XCTAssertEqual(folder.name, "工作")
		scan.fave = true
		ScanLibraryTools.setPinned(true, for: scan)
		XCTAssertTrue(scan.pinned)
		XCTAssertTrue(scan.fave)
	}

	func testTagInputSplitsOnChineseAndAsciiSeparators() throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		scan.tags = ScanLibraryTools.splitTags("发票，报销、 差旅;2026；work, 发票")
		XCTAssertEqual(scan.tags, ["发票", "报销", "差旅", "2026", "work"])
		XCTAssertTrue(ScanLibraryFilter(tags: ["发票"]).matches(scan))
		XCTAssertEqual(ScanLibraryTools.splitTags("单个标签"), ["单个标签"])
	}

	@MainActor
	func testLibraryTextSearchRunsOffTheViewContextAndKeepsLockedTextPrivate() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let open = try fixture.makeScan(pageCount: 1)
		let locked = try fixture.makeScan(pageCount: 1, locked: true)
		let other = try fixture.makeScan(pageCount: 1)
		open.title = "甲"
		locked.title = "发票 乙"
		other.title = "丙"
		let box = CGRect(x: 0, y: 0, width: 0.5, height: 0.1)
		try fixture.setLines([("发票号码 12345", box)], on: try XCTUnwrap(open.capturesArray.first))
		try fixture.setLines([("发票号码 67890", box)], on: try XCTUnwrap(locked.capturesArray.first))
		try fixture.setLines([("租车合同", box)], on: try XCTUnwrap(other.capturesArray.first))

		let matches = try await ScanLibraryTools.textMatches(for: "发票号码", coordinator: persistence.container.persistentStoreCoordinator)
		XCTAssertEqual(matches, [open.objectID])

		let pending = ScanLibraryFilter(query: "发票号码", textMatches: [])
		XCTAssertFalse(pending.matches(open))
		XCTAssertTrue(ScanLibraryFilter(query: "发票", textMatches: []).matches(locked))
		let ready = ScanLibraryFilter(query: "发票号码", textMatches: [open.objectID, locked.objectID])
		XCTAssertTrue(ready.matches(open))
		XCTAssertFalse(ready.matches(locked))
		XCTAssertFalse(ready.matches(other))
		XCTAssertTrue(ScanLibraryFilter(query: "发票号码").matches(open))
		XCTAssertFalse(ScanLibraryFilter(query: "发票号码").matches(locked))
	}

	func testTagFilterSurvivesAccessResetExceptTagsOnlyOnLockedScans() throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let open = try fixture.makeScan(pageCount: 1)
		let locked = try fixture.makeScan(pageCount: 1, locked: true)
		open.tags = ["Work"]
		locked.tags = ["机密标签", "work"]
		XCTAssertEqual(ScanLibraryTools.tagFilter(["work", "机密标签"], retainingTagsOf: [open, locked]), ["work"])
		XCTAssertEqual(ScanLibraryTools.tagFilter(["work"], retainingTagsOf: [locked]), [])
	}

	func testDetailActionFailureShowsAppMessageAndHidesSystemErrorText() {
		XCTAssertEqual(ScanUserError.actionFailed(ScanPageEditError.lastPage).message, ScanPageEditError.lastPage.errorDescription)
		XCTAssertEqual(ScanUserError.actionFailed(ScanAccessError.denied).message, ScanAccessError.denied.errorDescription)
		XCTAssertEqual(ScanUserError.actionFailed(NSError(domain: NSCocoaErrorDomain, code: NSManagedObjectValidationError)).message, ScanUserError.cameraFailed("").message)
	}
}
