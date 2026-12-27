import CoreData
import UIKit
import QuickLook
import PDFKit
import XCTest
@testable import scanner

final class ScanPageTests: XCTestCase {
	private struct OriginalOCRState {
		let imageData: Data
		let imageRevision: Int32
		let contentRevision: Int32
		let ocrRevision: Int32
		let timestamp: Date
		let lastUpdate: Date?
		let title: String?
		let amountText: String?
		let merchant: String?
		let receiptDate: Date?
		let itemID: NSManagedObjectID
		let transcript: String
		let correctedText: String?
		let isSuppressed: Bool
	}

	@MainActor
	private func makeConfirmedRerunFixture() async throws -> (PersistenceController, URL, Scan, ScanCapture, OcrQueue, ScanAccessSession, ScanAccessGrant, OriginalOCRState) {
		let (persistence, storeURL) = makeSQLiteController()
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = scan.capturesArray[0]
		try ScanTestFixture(context: context).setLines([("原文", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.2))], on: page)
		let item = try XCTUnwrap(page.recognizedItemsArray.first)
		let queue = OcrQueue(container: persistence.container)
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true }, ocrQueue: queue)
		let grant = try await session.authorize(scans: [scan], reason: "test")
		try ScanPageEdits(access: session).correct(item, text: "用户修订", suppressed: true, grant: grant)
		scan.title = "固定标题"
		scan.amountText = "旧金额"
		scan.merchant = "旧商家"
		scan.receiptDate = Date(timeIntervalSince1970: 1_800_000_000)
		try context.save()
		let original = OriginalOCRState(
			imageData: try XCTUnwrap(page.imageData), imageRevision: page.imageRevision,
			contentRevision: page.contentRevision, ocrRevision: page.ocrRevision,
			timestamp: try XCTUnwrap(page.timestamp), lastUpdate: scan.lastUpdate, title: scan.title,
			amountText: scan.amountText, merchant: scan.merchant, receiptDate: scan.receiptDate,
			itemID: item.objectID, transcript: try XCTUnwrap(item.transcript),
			correctedText: item.correctedText, isSuppressed: item.isSuppressed
		)
		return (persistence, storeURL, scan, page, queue, session, grant, original)
	}

	@MainActor
	private func enqueueConfirmedRerun(_ page: ScanCapture, confirmedContentRevision: Int32, queue: OcrQueue, session: ScanAccessSession, grant: ScanAccessGrant) -> Bool {
		queue.enqueueConfirmedReRecognition(capture: page, confirmedContentRevision: confirmedContentRevision, access: session, grant: grant)
	}

	private func assertUnchangedOCRState(_ expected: OriginalOCRState, scanID: NSManagedObjectID, pageID: NSManagedObjectID, in persistence: PersistenceController, file: StaticString = #filePath, line: UInt = #line) throws {
		let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		fresh.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		try fresh.performAndWait {
			let scan = try XCTUnwrap(try fresh.existingObject(with: scanID) as? Scan)
			let page = try XCTUnwrap(try fresh.existingObject(with: pageID) as? ScanCapture)
			let item = try XCTUnwrap(page.recognizedItemsArray.first)
			XCTAssertEqual(page.recognizedItemsArray.map(\.objectID), [expected.itemID], file: file, line: line)
			XCTAssertEqual(item.transcript, expected.transcript, file: file, line: line)
			XCTAssertEqual(item.correctedText, expected.correctedText, file: file, line: line)
			XCTAssertEqual(item.isSuppressed, expected.isSuppressed, file: file, line: line)
			XCTAssertEqual(page.imageData, expected.imageData, file: file, line: line)
			XCTAssertEqual(page.imageRevision, expected.imageRevision, file: file, line: line)
			XCTAssertEqual(page.contentRevision, expected.contentRevision, file: file, line: line)
			XCTAssertEqual(page.ocrRevision, expected.ocrRevision, file: file, line: line)
			XCTAssertEqual(page.timestamp, expected.timestamp, file: file, line: line)
			XCTAssertEqual(scan.lastUpdate, expected.lastUpdate, file: file, line: line)
			XCTAssertEqual(scan.title, expected.title, file: file, line: line)
			XCTAssertEqual(scan.amountText, expected.amountText, file: file, line: line)
			XCTAssertEqual(scan.merchant, expected.merchant, file: file, line: line)
			XCTAssertEqual(scan.receiptDate, expected.receiptDate, file: file, line: line)
		}
	}
	private func accessSnapshot(for scan: Scan) throws -> OCRAccessSnapshot {
		OCRAccessSnapshot(sessionID: UUID(), scanID: try XCTUnwrap(scan.id), scanObjectID: scan.objectID, locked: scan.locked)
	}

	@MainActor
	func testCancellationBeforeSavePreventsOCRCommit() async throws {
		for revokeSession in [false, true] {
			let database = try ScanTestDatabase.makeTemporarySQLite()
			defer { database.close() }
			let persistence = database.persistence
			let context = persistence.container.viewContext
			let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
			let page = scan.capturesArray[0]
			scan.locked = revokeSession
			try ScanTestFixture(context: context).setLines([("原文", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.2))], on: page)
			let old = try XCTUnwrap(page.recognizedItemsArray.first)
			old.correctedText = "手工修订"
			old.isSuppressed = true
			page.imageRevision = 1
			page.contentRevision = 1
			page.ocrRevision = 0
			scan.title = "原标题"
			scan.amountText = "原金额"
			try context.save()
			let taskRoot = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-ocr-task-\(UUID().uuidString)", isDirectory: true)
			defer { try? FileManager.default.removeItem(at: taskRoot) }
			let queue = OcrQueue(container: persistence.container, taskStore: ScanTaskStore(rootURL: taskRoot))
			let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true }, ocrQueue: queue)
			let initialGrant = scan.locked ? try await session.authorize(scans: [scan], reason: "test") : nil
			queue.recognizeForTesting = { _ in [ScanOCRValue(order: 0, text: "新OCR", box: CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.2))] }
			let reachedSave = expectation(description: "OCR事务到达保存前")
			let runFinished = expectation(description: "取消后的OCR后台运行退出")
			let releaseSave = DispatchSemaphore(value: 0)
			ScanPageTransaction.beforeSaveForTesting = {
				reachedSave.fulfill()
				if releaseSave.wait(timeout: .now() + 8) == .timedOut { XCTFail("测试未释放保存门") }
			}
			queue.runDidFinishForTesting = { runFinished.fulfill() }
			var successNotices = 0
			let observer = NotificationCenter.default.addObserver(forName: .scanOcrDidFinish, object: scan.objectID, queue: .main) { _ in successNotices += 1 }
			defer {
				NotificationCenter.default.removeObserver(observer)
				ScanPageTransaction.beforeSaveForTesting = nil
			}
			queue.enqueue(scan, access: session, grant: initialGrant)
			await fulfillment(of: [reachedSave], timeout: 8)
			if revokeSession { session.invalidate() } else { queue.cancel(scanID: scan.objectID) }
			releaseSave.signal()
			await fulfillment(of: [runFinished], timeout: 8)
			ScanPageTransaction.beforeSaveForTesting = nil
			XCTAssertEqual(successNotices, 0)
			let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
			fresh.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
			try fresh.performAndWait {
				let storedScan = try XCTUnwrap(try fresh.existingObject(with: scan.objectID) as? Scan)
				let storedPage = try XCTUnwrap(storedScan.capturesArray.first)
				XCTAssertEqual(storedScan.title, "原标题")
				XCTAssertEqual(storedScan.amountText, "原金额")
				XCTAssertEqual(storedPage.imageRevision, 1)
				XCTAssertEqual(storedPage.contentRevision, 1)
				XCTAssertEqual(storedPage.recognizedItemsArray.first?.correctedText, "手工修订")
				XCTAssertTrue(storedPage.recognizedItemsArray.first?.isSuppressed == true)
				XCTAssertEqual(storedPage.recognizedItemsArray.first?.transcript, "原文")
			}
			let renewedRunFinished = expectation(description: "撤销或取消后新 token 可以重新完成识别")
			queue.recognizeForTesting = { _ in [ScanOCRValue(order: 0, text: "重新授权OCR", box: CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.2))] }
			queue.runDidFinishForTesting = { renewedRunFinished.fulfill() }
			let renewedGrant = try await session.authorize(scans: [scan], reason: "test")
			queue.enqueue(scan, access: session, grant: renewedGrant)
			await fulfillment(of: [renewedRunFinished], timeout: 8)
			let renewed = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
			renewed.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
			try renewed.performAndWait {
				let storedScan = try XCTUnwrap(try renewed.existingObject(with: scan.objectID) as? Scan)
				XCTAssertEqual(storedScan.capturesArray.first?.currentOCRItems.first?.transcript, "重新授权OCR")
			}
			queue.recognizeForTesting = nil
			queue.runDidFinishForTesting = nil
		}
	}

	@MainActor
	func testSaveBeforeRevocationMergesWithoutDeadlock() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let persistence = database.persistence
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = scan.capturesArray[0]
		page.imageRevision = 1
		page.contentRevision = 1
		page.ocrRevision = 0
		try context.save()
		let taskRoot = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-ocr-task-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: taskRoot) }
		let queue = OcrQueue(container: persistence.container, taskStore: ScanTaskStore(rootURL: taskRoot))
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true }, ocrQueue: queue)
		queue.recognizeForTesting = { _ in [ScanOCRValue(order: 0, text: "已落盘OCR", box: CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.2))] }
		let reachedMerge = expectation(description: "OCR save 已结束，正等待 merge")
		let runFinished = expectation(description: "merge 后后台运行退出")
		let releaseMerge = DispatchSemaphore(value: 0)
		ScanPageTransaction.afterSaveBeforeMergeForTesting = {
			reachedMerge.fulfill()
			if releaseMerge.wait(timeout: .now() + 8) == .timedOut { XCTFail("测试未释放 merge 门") }
		}
		queue.runDidFinishForTesting = { runFinished.fulfill() }
		var successNotices = 0
		let observer = NotificationCenter.default.addObserver(forName: .scanOcrDidFinish, object: scan.objectID, queue: .main) { _ in successNotices += 1 }
		defer {
			NotificationCenter.default.removeObserver(observer)
			ScanPageTransaction.afterSaveBeforeMergeForTesting = nil
			queue.runDidFinishForTesting = nil
			queue.recognizeForTesting = nil
		}
		queue.enqueue(scan, access: session)
		await fulfillment(of: [reachedMerge], timeout: 8)
		session.invalidate()
		releaseMerge.signal()
		await fulfillment(of: [runFinished], timeout: 8)
		XCTAssertEqual(successNotices, 0)
		let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		fresh.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		try fresh.performAndWait {
			let stored = try XCTUnwrap(try fresh.existingObject(with: scan.objectID) as? Scan)
			let storedPage = try XCTUnwrap(stored.capturesArray.first)
			XCTAssertEqual(storedPage.currentOCRItems.first?.transcript, "已落盘OCR")
			XCTAssertEqual(storedPage.contentRevision, 2)
		}
	}

	@MainActor
	func testEnqueueDuringRunningOCRRetainsLatestReplacementRun() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let persistence = database.persistence
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = scan.capturesArray[0]
		page.imageRevision = 1
		page.contentRevision = 1
		page.ocrRevision = 0
		try context.save()
		let taskRoot = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-ocr-task-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: taskRoot) }
		let queue = OcrQueue(container: persistence.container, taskStore: ScanTaskStore(rootURL: taskRoot))
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true }, ocrQueue: queue)
		let grant = try await session.authorize(scans: [scan], reason: "test")
		let firstRecognition = expectation(description: "旧页 OCR 已开始")
		let completed = expectation(description: "替换后的 OCR 成功完成")
		let releaseRecognition = DispatchSemaphore(value: 0)
		let recognitionLock = NSLock()
		var recognitionCount = 0
		queue.recognizeForTesting = { _ in
			recognitionLock.lock(); recognitionCount += 1; let call = recognitionCount; recognitionLock.unlock()
			if call == 1 {
				firstRecognition.fulfill()
				if releaseRecognition.wait(timeout: .now() + 8) == .timedOut { XCTFail("测试未释放 OCR 门") }
			}
			return [ScanOCRValue(order: 0, text: call == 1 ? "旧图OCR" : "新图OCR", box: CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.2))]
		}
		let observer = NotificationCenter.default.addObserver(forName: .scanOcrDidFinish, object: scan.objectID, queue: .main) { _ in completed.fulfill() }
		defer { NotificationCenter.default.removeObserver(observer); queue.recognizeForTesting = nil }
		queue.enqueue(scan, access: session, grant: grant)
		await fulfillment(of: [firstRecognition], timeout: 8)
		let replacement = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 32)).image { renderer in
			UIColor.black.setFill()
			renderer.fill(CGRect(x: 0, y: 0, width: 48, height: 32))
		}
		try ScanImport.replace(page, with: replacement, grant: grant, access: session, expectedContentRevision: page.contentRevision)
		queue.enqueue(capture: page, access: session, grant: grant)
		releaseRecognition.signal()
		await fulfillment(of: [completed], timeout: 8)
		XCTAssertEqual(recognitionCount, 2, "运行中的队列必须保留替换后页面的新识别请求")
		let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		fresh.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		try fresh.performAndWait {
			let storedPage = try XCTUnwrap(try fresh.existingObject(with: page.objectID) as? ScanCapture)
			XCTAssertEqual(storedPage.currentOCRItems.first?.transcript, "新图OCR")
			XCTAssertEqual(storedPage.ocrRevision, storedPage.imageRevision)
		}
	}

	@MainActor
	func testPendingOrdinaryReplacementClearsConfirmedRevisionForThatPage() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 3)
		let activePage = scan.capturesArray[0]
		let replacedPage = scan.capturesArray[1]
		let untouchedConfirmedPage = scan.capturesArray[2]
		let fixture = ScanTestFixture(context: context)
		try fixture.setLines([("活动页旧行", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.2))], on: activePage)
		try fixture.setLines([("被确认旧行", CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.2))], on: replacedPage)
		try fixture.setLines([("未触及旧行", CGRect(x: 0.3, y: 0.2, width: 0.3, height: 0.2))], on: untouchedConfirmedPage)
		activePage.imageRevision = 1
		activePage.contentRevision = 1
		activePage.ocrRevision = 0
		activePage.imageData = Data([0x11])
		replacedPage.imageData = Data([0x22])
		untouchedConfirmedPage.imageData = Data([0x33])
		try context.save()
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "test")
		let edits = ScanPageEdits(access: session)
		try edits.correct(try XCTUnwrap(replacedPage.recognizedItemsArray.first), text: "P页用户修订", suppressed: true, grant: grant)
		try edits.correct(try XCTUnwrap(untouchedConfirmedPage.recognizedItemsArray.first), text: "Q页用户修订", suppressed: true, grant: grant)
		let confirmedRevision = replacedPage.contentRevision
		let untouchedConfirmedRevision = untouchedConfirmedPage.contentRevision
		let replacedPageID = replacedPage.objectID
		let untouchedConfirmedPageID = untouchedConfirmedPage.objectID
		let replacedPageImageRevision = replacedPage.imageRevision
		let untouchedConfirmedImageData = try XCTUnwrap(untouchedConfirmedPage.imageData)
		let queue = OcrQueue(container: persistence.container)
		let firstRecognition = expectation(description: "活动页 OCR 暂停")
		let completedRuns = expectation(description: "活动 run 与 pending run 均退出")
		let queueLock = NSLock()
		var recognitionCount = 0
		var finishedCount = 0
		var recognitionInputs: [Data] = []
		let releaseRecognition = DispatchSemaphore(value: 0)
		queue.recognizeForTesting = { data in
			queueLock.lock(); recognitionCount += 1; let call = recognitionCount; recognitionInputs.append(data); queueLock.unlock()
			if call == 1 {
				firstRecognition.fulfill()
				if releaseRecognition.wait(timeout: .now() + 8) == .timedOut { XCTFail("测试未释放活动页 OCR") }
			}
			let text: String
			switch call {
			case 1: text = "活动页新行"
			case 2: text = "换图新行"
			case 3: text = "Q页确认结果"
			default: text = "超出预期的识别 (call)"
			}
			return [ScanOCRValue(order: 0, text: text, box: CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.2))]
		}
		queue.runDidFinishForTesting = {
			queueLock.lock(); finishedCount += 1; let allFinished = finishedCount == 2; queueLock.unlock()
			if allFinished { completedRuns.fulfill() }
		}
		let success = expectation(description: "最后一次普通换图请求识别完成")
		let observer = NotificationCenter.default.addObserver(forName: .scanOcrDidFinish, object: scan.objectID, queue: .main) { _ in success.fulfill() }
		defer { NotificationCenter.default.removeObserver(observer); queue.recognizeForTesting = nil; queue.runDidFinishForTesting = nil }

		queue.enqueue(capture: activePage, access: session, grant: grant)
		await fulfillment(of: [firstRecognition], timeout: 8)
		XCTAssertTrue(queue.enqueueConfirmedReRecognition(capture: replacedPage, confirmedContentRevision: confirmedRevision, access: session, grant: grant))
		XCTAssertTrue(queue.enqueueConfirmedReRecognition(capture: untouchedConfirmedPage, confirmedContentRevision: untouchedConfirmedRevision, access: session, grant: grant))
		let replacement = UIGraphicsImageRenderer(size: CGSize(width: 52, height: 36)).image { renderer in
			UIColor.black.setFill()
			renderer.fill(CGRect(x: 0, y: 0, width: 52, height: 36))
		}
		try ScanImport.replace(replacedPage, with: replacement, grant: grant, access: session, expectedContentRevision: confirmedRevision)
		let replacementData = try XCTUnwrap(replacedPage.imageData)
		queue.enqueue(capture: replacedPage, access: session, grant: grant)
		releaseRecognition.signal()

		await fulfillment(of: [completedRuns, success], timeout: 8)
		queueLock.lock(); let actualRecognitionCount = recognitionCount; queueLock.unlock()
		XCTAssertEqual(actualRecognitionCount, 3, "后到普通请求应只清除P页旧确认；Q页确认仍按pending页顺序执行")
		queueLock.lock(); let actualInputs = recognitionInputs; queueLock.unlock()
		XCTAssertEqual(actualInputs.count, 3)
		XCTAssertEqual(actualInputs[0], Data([0x11]))
		XCTAssertEqual(actualInputs[1], replacementData)
		XCTAssertEqual(actualInputs[2], untouchedConfirmedImageData)
		let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		fresh.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		try fresh.performAndWait {
			let storedPage = try XCTUnwrap(try fresh.existingObject(with: replacedPageID) as? ScanCapture)
			XCTAssertEqual(storedPage.imageRevision, replacedPageImageRevision + 1)
			XCTAssertEqual(storedPage.imageData, replacementData)
			XCTAssertEqual(storedPage.ocrRevision, storedPage.imageRevision)
			XCTAssertEqual(storedPage.currentOCRItems.first?.transcript, "换图新行")
			let storedUntouched = try XCTUnwrap(try fresh.existingObject(with: untouchedConfirmedPageID) as? ScanCapture)
			XCTAssertEqual(storedUntouched.currentOCRItems.first?.transcript, "Q页确认结果")
			XCTAssertEqual(storedUntouched.recognizedItemsArray.count, 1)
			XCTAssertEqual(storedUntouched.contentRevision, untouchedConfirmedRevision + 1)
		}
	}
	private func makeSQLiteController() -> (PersistenceController, URL) {
		let url = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-page-test-\(UUID().uuidString).sqlite")
		return (PersistenceController(inMemory: false, storeURL: url, cloudKitEnabled: false), url)
	}

	private func removeSQLiteController(_ persistence: PersistenceController, at url: URL) {
		if let store = persistence.container.persistentStoreCoordinator.persistentStores.first {
			try? persistence.container.persistentStoreCoordinator.remove(store)
		}
		for suffix in ["", "-shm", "-wal", ".normalized-v3"] {
			try? FileManager.default.removeItem(atPath: url.path + suffix)
		}
	}
	func testQuarterTurnUsesVisionNormalizedCoordinates() {
		let source = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)
		let once = ScanPageGeometry.rotated(source, clockwiseQuarterTurns: 1)
		XCTAssertEqual(once.minX, 0.2, accuracy: 0.000001)
		XCTAssertEqual(once.minY, 0.6, accuracy: 0.000001)
		XCTAssertEqual(once.width, 0.4, accuracy: 0.000001)
		XCTAssertEqual(once.height, 0.3, accuracy: 0.000001)
		let four = ScanPageGeometry.rotated(source, clockwiseQuarterTurns: 4)
		XCTAssertEqual(four, source)
	}

	func testSuppressedCorrectionStillProtectsOriginalSensitiveNumber() throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = scan.capturesArray[0]
		try ScanTestFixture(context: context).setLines([("6222 0202 0000 1234", CGRect(x: 0.1, y: 0.2, width: 0.4, height: 0.1))], on: page)
		let item = try XCTUnwrap(page.currentOCRItems.first)
		item.correctedText = "账号已确认"
		item.isSuppressed = true

		XCTAssertEqual(try XCTUnwrap(ScanImageFX.redactionRects(for: page.currentOCRItems)).count, 1)
		XCTAssertTrue(scan.canRedactSensitiveNumbers)
	}

	@MainActor
	func testDetailWarnsWhenSuppressedCorrectedNumberCannotBeLocated() throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let fixture = ScanTestFixture(context: persistence.container.viewContext)
		let scan = try fixture.makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		try fixture.setLines([("原文", .zero)], on: page)
		let item = try XCTUnwrap(page.currentOCRItems.first)
		item.correctedText = String(repeating: "1", count: 16)
		item.isSuppressed = true
		XCTAssertTrue(item.requiresNumberMask)
		XCTAssertFalse(scan.canRedactSensitiveNumbers)
		XCTAssertTrue(ScanDetailView(scan: scan).redactionNotice.contains(L10n.t("无法准确定位", "location is unclear")))
	}

	@MainActor
	func testRotatePreservesSourceImageAndOriginalOCRBoxes() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = scan.capturesArray[0]
		try ScanTestFixture(context: context).setLines([("原文", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))], on: page)
		let sourceImage = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 20)).image { renderer in UIColor.white.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 32, height: 20)) }
		page.imageData = try XCTUnwrap(sourceImage.pngData())
		try context.save()
		let originalImage = page.imageData
		let originalBox = CGRect(x: page.recognizedItemsArray[0].boxX, y: page.recognizedItemsArray[0].boxY, width: page.recognizedItemsArray[0].boxWidth, height: page.recognizedItemsArray[0].boxHeight)
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "test")

		try ScanPageEdits(access: session).rotate([page], by: 1, grant: grant)

		XCTAssertEqual(page.rotationQuarterTurns, 1)
		XCTAssertEqual(page.contentRevision, 1)
		XCTAssertEqual(page.imageData, originalImage)
		let unrotated = try XCTUnwrap(UIImage(data: XCTUnwrap(originalImage)))
		XCTAssertEqual(page.image?.size, CGSize(width: unrotated.size.height, height: unrotated.size.width))
		let storedItem = try XCTUnwrap(page.recognizedItemsArray.first)
		XCTAssertEqual(CGRect(x: storedItem.boxX, y: storedItem.boxY, width: storedItem.boxWidth, height: storedItem.boxHeight), originalBox)
	}

	@MainActor
	func testTrashAndRestorePreserveImageOCRAndPageOrder() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(pageCount: 2)
		let first = scan.capturesArray[0], second = scan.capturesArray[1]
		try fixture.setLines([("保留原文", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))], on: first)
		let image = try XCTUnwrap(first.imageData)
		let itemID = try XCTUnwrap(first.recognizedItemsArray.first?.id)
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "test")
		let edits = ScanPageEdits(access: session)

		try edits.trash(first, grant: grant)
		XCTAssertEqual(scan.capturesArray.map(\.objectID), [second.objectID])
		try edits.restore(first, grant: grant)

		XCTAssertNil(first.deletedAt)
		XCTAssertEqual(first.imageData, image)
		XCTAssertEqual(first.recognizedItemsArray.first?.id, itemID)
		XCTAssertEqual(scan.capturesArray.map(\.objectID), [first.objectID, second.objectID])
	}

	@MainActor
	func testPagesDeletedOneAfterAnotherRestoreNewestFirstIntoOriginalOrder() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let scan = try ScanTestFixture(context: persistence.container.viewContext).makeScan(pageCount: 5)
		let pages = scan.capturesArray
		let original = pages.map(\.objectID)
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "test")
		let edits = ScanPageEdits(access: session)

		try edits.trash(pages[1], grant: grant)
		try edits.trash(pages[2], grant: grant)
		XCTAssertEqual(scan.capturesArray.map(\.objectID), [original[0], original[3], original[4]])
		try edits.restore(pages[2], grant: grant)
		XCTAssertEqual(scan.capturesArray.map(\.objectID), [original[0], original[2], original[3], original[4]])
		try edits.restore(pages[1], grant: grant)
		XCTAssertEqual(scan.capturesArray.map(\.objectID), original)
	}

	@MainActor
	func testPageUndoSurvivesContextResetAndFailedRestoreWithoutLosingSlots() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 5)
		let pages = scan.capturesArray
		let scanID = scan.objectID
		let original = pages.map(\.objectID)
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "undo")
		let edits = ScanPageEdits(access: session)
		for index in [0, 2, 3] { try edits.trash(pages[index], grant: grant) }
		context.reset()
		let reopened = try XCTUnwrap(try context.existingObject(with: scanID) as? Scan)
		let renewed = try await session.authorize(scans: [reopened], reason: "undo")
		let pending = reopened.restorablePages
		XCTAssertEqual(pending.map(\.objectID), [original[3], original[2], original[0]])
		let latest = try XCTUnwrap(pending.first)
		ScanPageTransaction.beforeSaveForTesting = { throw CocoaError(.fileWriteOutOfSpace) }
		defer { ScanPageTransaction.beforeSaveForTesting = nil }
		XCTAssertThrowsError(try edits.restore(latest, grant: renewed))
		ScanPageTransaction.beforeSaveForTesting = nil
		XCTAssertEqual(reopened.restorablePages.map(\.objectID), pending.map(\.objectID))
		XCTAssertEqual(reopened.capturesArray.map(\.objectID), [original[1], original[4]])
		for page in pending {
			XCTAssertEqual(reopened.restorablePages.first, page)
			try edits.restore(page, grant: renewed)
		}
		XCTAssertTrue(reopened.restorablePages.isEmpty)
		XCTAssertEqual(reopened.capturesArray.map(\.objectID), original)
		XCTAssertEqual(reopened.capturesArray.map(\.order), [0, 1, 2, 3, 4])
	}

	@MainActor
	func testUndoKeepsReorderedSurvivorsAndExcludesExpiredOrMissingImages() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 8)
		let pages = scan.capturesArray
		pages[0].deletedAt = PersistenceController.trashExpirationCutoff().addingTimeInterval(-1)
		pages[7].deletedAt = Date()
		pages[7].imageData = nil
		try context.save()
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "undo")
		let edits = ScanPageEdits(access: session)
		for index in [4, 2, 5] { try edits.trash(pages[index], grant: grant) }
		try edits.reorder([pages[6], pages[3], pages[1]], in: scan, grant: grant)
		XCTAssertEqual(scan.restorablePages, [pages[5], pages[2], pages[4]])
		for page in scan.restorablePages { try edits.restore(page, grant: grant) }
		XCTAssertEqual(scan.capturesArray, [pages[6], pages[2], pages[3], pages[4], pages[5], pages[1]])
		XCTAssertTrue(scan.restorablePages.isEmpty)
	}

	@MainActor
	func testPageMoveRejectsStaleOffsetsAndAllowsMovingToTheEnd() throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let pages = try ScanTestFixture(context: persistence.container.viewContext).makeScan(pageCount: 3).capturesArray
		XCTAssertNil(ScanDetailPageOrdering.moved(pages, from: IndexSet(integer: 3), to: 0))
		XCTAssertNil(ScanDetailPageOrdering.moved(pages, from: IndexSet(integer: 0), to: 4))
		XCTAssertNil(ScanDetailPageOrdering.moved(pages, from: IndexSet(integer: 1), to: -1))
		XCTAssertEqual(ScanDetailPageOrdering.moved(pages, from: IndexSet(integer: 0), to: 3), [pages[1], pages[2], pages[0]])
	}

	@MainActor
	func testRescanNeedsConfirmationForCorrectedAndHiddenRowsEvenOnAnOlderImage() throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let fixture = ScanTestFixture(context: persistence.container.viewContext)
		let page = try XCTUnwrap(fixture.makeScan(pageCount: 1).capturesArray.first)
		try fixture.setLines([("原文", .zero)], on: page)
		let row = try XCTUnwrap(page.currentOCRItems.first)
		XCTAssertFalse(page.hasManualOCR)
		row.correctedText = "修订"
		XCTAssertTrue(page.hasManualOCR)
		row.correctedText = nil
		row.isSuppressed = true
		page.imageRevision += 1
		XCTAssertTrue(page.currentOCRItems.isEmpty)
		XCTAssertTrue(page.hasManualOCR)
	}

	@MainActor
	func testExportEntryRejectsPartialOrAmbiguousPagesAndPreservesResumeOrder() throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 3)
		let pages = scan.capturesArray
		let references = try ScanPageIdentityValidation.activeReferences(for: scan)
		let selected = try ScanPageExport(source: scan, selectedIDs: [pages[2].objectID, pages[0].objectID])
		XCTAssertEqual(selected.request.pages, [references[0], references[2]])
		XCTAssertThrowsError(try ScanPageExport(source: scan, selectedIDs: [scan.objectID, pages[0].objectID]))
		var task = ScanTaskCheckpoint(kind: .export, destinationScanID: scan.id)
		task.orderedPageReferences = [references[2], references[0]]
		XCTAssertEqual(try ScanPageExport(source: scan, resumed: task).request.pages, task.orderedPageReferences)
		task.orderedPageReferences.append(references[0])
		XCTAssertThrowsError(try ScanPageExport(source: scan, resumed: task))
		pages[1].id = nil
		XCTAssertThrowsError(try ScanPageExport(source: scan))
		XCTAssertThrowsError(try ScanPageExport(source: scan, quickShare: true))
		pages[1].id = pages[0].id
		XCTAssertThrowsError(try ScanPageExport(source: scan, selectedIDs: [pages[2].objectID]))
		XCTAssertThrowsError(try ScanPageExport(source: scan, layout: .frontBack))
	}

	@MainActor
	func testExpiredPagePayloadPurgeKeepsUndoAndImportReconciliationSafe() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let persistence = database.persistence
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(pageCount: 4)
		let pages = scan.capturesArray
		let now = Date()
		let expiredAt = now.addingTimeInterval(-31 * 24 * 60 * 60)
		let scanObjectID = scan.objectID
		let pageObjectIDs = pages.map(\.objectID)
		let image = try XCTUnwrap(pages[0].imageData)
		for page in pages {
			page.thumbnailData = image
			try fixture.setLines([("识别正文", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))], on: page)
		}
		let taskStore = ScanTaskStore(rootURL: database.directoryURL.appendingPathComponent("tasks", isDirectory: true))
		let task = try taskStore.createImport(existingDestinationID: XCTUnwrap(scan.id), requestedSourceCount: 1)
		let source = try taskStore.stageData(image, for: task.id, selectionIndex: 0, fileExtension: "png")
		pages[0].deletedAt = expiredAt
		pages[0].contentRevision = 3
		pages[0].setValue(task.id, forKey: "importTaskID")
		pages[0].setValue(source.id, forKey: "importSourceID")
		pages[0].setValue(Int32(0), forKey: "importPageIndex")
		let originalPageID = pages[0].id
		pages[1].deletedAt = PersistenceController.trashExpirationCutoff(asOf: now)
		pages[2].deletedAt = expiredAt
		pages[2].imageData = nil
		pages[2].thumbnailData = nil
		try context.save()

		try await persistence.purgeExpiredTrash(asOf: now)
		try await persistence.purgeExpiredTrash(asOf: now)
		context.reset()
		let storedScan = try XCTUnwrap(try context.existingObject(with: scanObjectID) as? Scan)
		let storedPages = try pageObjectIDs.map { try XCTUnwrap(try context.existingObject(with: $0) as? ScanCapture) }
		XCTAssertEqual(storedScan.capturesArray.map(\.objectID), [pageObjectIDs[3]])
		XCTAssertEqual(storedPages[0].id, originalPageID)
		XCTAssertEqual(storedPages[0].parent?.objectID, scanObjectID)
		XCTAssertEqual(storedPages[0].deletedAt, expiredAt)
		XCTAssertEqual(storedPages[0].contentRevision, 3)
		XCTAssertEqual(storedPages[0].value(forKey: "importTaskID") as? UUID, task.id)
		XCTAssertEqual(storedPages[0].value(forKey: "importSourceID") as? UUID, source.id)
		XCTAssertEqual(storedPages[0].value(forKey: "importPageIndex") as? Int32, 0)
		for page in [storedPages[0], storedPages[2]] {
			XCTAssertNil(page.imageData)
			XCTAssertNil(page.thumbnailData)
			XCTAssertTrue(page.recognizedItemsArray.isEmpty)
		}
		XCTAssertEqual(try context.count(for: ScanRecognizedItem.fetchRequest()), 2)
		for page in [storedPages[1], storedPages[3]] {
			XCTAssertEqual(page.imageData, image)
			XCTAssertEqual(page.thumbnailData, image)
			XCTAssertEqual(page.recognizedItemsArray.first?.transcript, "识别正文")
		}

		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [storedScan], reason: "test")
		XCTAssertThrowsError(try ScanPageEdits(access: access).restore(storedPages[0], grant: grant)) { error in
			guard case ScanPageEditError.undoExpired = error else { return XCTFail("Unexpected error: \(error)") }
		}
		do {
			_ = try await ScanImport.runTask(id: task.id, store: taskStore, context: context, access: access) { _, _, _ in }
			XCTFail("An older import checkpoint must not recreate the deleted page.")
		} catch ScanTaskError.editedPage {}
		XCTAssertEqual(storedScan.capturesArray.map(\.objectID), [pageObjectIDs[3]])
	}

	@MainActor
	func testTrashRechecksLastActivePageInsideTransaction() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 2)
		let target = scan.capturesArray[0]
		let other = scan.capturesArray[1]
		let targetID = target.objectID
		let otherID = other.objectID
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "test")
		let sibling = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		sibling.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		try sibling.performAndWait {
			let storedOther = try XCTUnwrap(try sibling.existingObject(with: otherID) as? ScanCapture)
			storedOther.deletedAt = Date()
			try sibling.save()
		}

		XCTAssertEqual(scan.activeCaptures.count, 2, "UI context 仍持有旧关系快照")
		XCTAssertThrowsError(try ScanPageEdits(access: session).trash(target, grant: grant))
		let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		fresh.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		try fresh.performAndWait {
			let storedTarget = try XCTUnwrap(try fresh.existingObject(with: targetID) as? ScanCapture)
			XCTAssertNil(storedTarget.deletedAt)
		}
	}

	@MainActor
	func testReorderRejectsIncompletePageList() async throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 2)
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "test")

		XCTAssertThrowsError(try ScanPageEdits(access: session).reorder([scan.capturesArray[0]], in: scan, grant: grant))
	}

	@MainActor
	func testPageEditRejectsPendingPageChangesAndPreservesOtherUnsavedEdits() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(pageCount: 1)
		let page = scan.capturesArray[0]
		let persistedImage = try XCTUnwrap(page.imageData)
		let other = try fixture.makeScan(pageCount: 1)
		let persistedTitle = try XCTUnwrap(other.title)
		page.imageData = Data([0x77])
		scan.title = "未提交的页面所属扫描件标题"
		other.title = "未提交的其他扫描件标题"
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "test")
		let pageID = page.objectID, otherID = other.objectID

		XCTAssertThrowsError(try ScanPageEdits(access: session).rotate([page], by: 1, grant: grant))

		XCTAssertTrue(context.hasChanges)
		XCTAssertEqual(page.imageData, Data([0x77]))
		XCTAssertEqual(page.rotationQuarterTurns, 0)
		XCTAssertEqual(scan.title, "未提交的页面所属扫描件标题")
		XCTAssertEqual(other.title, "未提交的其他扫描件标题")
		let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		fresh.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		try fresh.performAndWait {
			let storedPage = try XCTUnwrap(try fresh.existingObject(with: pageID) as? ScanCapture)
			let storedOther = try XCTUnwrap(try fresh.existingObject(with: otherID) as? Scan)
			XCTAssertEqual(storedPage.imageData, persistedImage)
			XCTAssertEqual(storedPage.rotationQuarterTurns, 0)
			XCTAssertEqual(storedOther.title, persistedTitle)
		}
	}

	@MainActor
	func testPageEditsRejectUnsavedReparentWithoutChangingPersistedSource() async throws {
		for copying in [false, true] {
			let database = try ScanTestDatabase.makeTemporarySQLite()
			defer { database.close() }
			let context = database.persistence.container.viewContext
			let fixture = ScanTestFixture(context: context)
			let source = try fixture.makeScan(pageCount: 1, locked: true)
			let destination = try fixture.makeScan(pageCount: 1)
			let page = try XCTUnwrap(source.capturesArray.first)
			let sourceID = source.objectID
			page.parent = destination
			let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
			let grant = try await access.authorize(scans: [destination], reason: "test")
			let edits = ScanPageEdits(access: access)
			if copying {
				XCTAssertThrowsError(try edits.copy(pages: [page], title: "rejected", in: context, grant: grant))
			} else {
				XCTAssertThrowsError(try edits.rotate([page], by: 1, grant: grant))
			}
			let fresh = database.persistence.container.newBackgroundContext()
			try fresh.performAndWait {
				let stored = try XCTUnwrap(try fresh.existingObject(with: page.objectID) as? ScanCapture)
				XCTAssertEqual(stored.parent?.objectID, sourceID)
				XCTAssertEqual(stored.rotationQuarterTurns, 0)
				XCTAssertEqual(try fresh.count(for: Scan.fetchRequest()), 2)
			}
			XCTAssertEqual(page.parent, destination, "Do not discard the user's unrelated pending state.")
		}
	}

	@MainActor
	func testPageEditsRejectPersistedSourceChangesBeforeTransactionFetch() async throws {
		for copying in [false, true] {
			for change in ["revision", "parent", "lock", "scanID", "pageID", "category", "deleted"] {
				let database = try ScanTestDatabase.makeTemporarySQLite()
				defer { database.close() }
				let context = database.persistence.container.viewContext
				context.automaticallyMergesChangesFromParent = false
				let fixture = ScanTestFixture(context: context)
				let source = try fixture.makeScan(pageCount: 1)
				let destination = try fixture.makeScan(pageCount: 1, locked: true)
				let page = try XCTUnwrap(source.capturesArray.first)
				let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
				let grant = try await access.authorize(scans: [source], reason: "test")
				let background = database.persistence.container.newBackgroundContext()
				try background.performAndWait {
					let local = try XCTUnwrap(try background.existingObject(with: page.objectID) as? ScanCapture)
					let parent = try XCTUnwrap(local.parent)
					switch change {
					case "revision": local.contentRevision += 1
					case "parent": local.parent = try XCTUnwrap(try background.existingObject(with: destination.objectID) as? Scan)
					case "lock": parent.locked = true
					case "scanID": parent.id = UUID()
					case "pageID": local.id = UUID()
					case "category": parent.categoryRaw = ScanCategory.identity.rawValue
					default: parent.deletedAt = Date()
					}
					try background.save()
				}
				XCTAssertEqual(page.contentRevision, 0, "The editor still holds its original page snapshot.")
				let edits = ScanPageEdits(access: access)
				if copying {
					XCTAssertThrowsError(try edits.copy(pages: [page], title: "rejected", in: context, grant: grant), change)
				} else {
					XCTAssertThrowsError(try edits.rotate([page], by: 1, grant: grant), change)
				}
				let fresh = database.persistence.container.newBackgroundContext()
				try fresh.performAndWait {
					let stored = try XCTUnwrap(try fresh.existingObject(with: page.objectID) as? ScanCapture)
					XCTAssertEqual(stored.rotationQuarterTurns, 0, change)
					XCTAssertEqual(try fresh.count(for: Scan.fetchRequest()), 2, change)
				}
			}
		}
	}

	@MainActor
	func testCopyRejectsConcurrentSourceWritesAtCommitWithoutChangingSourceMetadata() async throws {
		for change in ["lock", "page", "ocr"] {
			let database = try ScanTestDatabase.makeTemporarySQLite()
			defer { ScanPageTransaction.beforeSaveForTesting = nil; database.close() }
			let context = database.persistence.container.viewContext
			context.automaticallyMergesChangesFromParent = false
			let fixture = ScanTestFixture(context: context)
			let scan = try fixture.makeScan(pageCount: 1)
			let page = try XCTUnwrap(scan.capturesArray.first)
			try fixture.setLines([("SOURCE", CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.1))], on: page)
			let scanID = scan.objectID, pageID = page.objectID
			let itemID = try XCTUnwrap(page.currentOCRItems.first).objectID
			let originalUpdate = scan.lastUpdate
			let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
			let grant = try await access.authorize(scans: [scan], reason: "test")
			let writer = database.persistence.container.newBackgroundContext()
			ScanPageTransaction.beforeSaveForTesting = {
				try writer.performAndWait {
					switch change {
					case "lock": (try XCTUnwrap(try writer.existingObject(with: scanID) as? Scan)).locked = true
					case "page": (try XCTUnwrap(try writer.existingObject(with: pageID) as? ScanCapture)).contentRevision += 1
					default: (try XCTUnwrap(try writer.existingObject(with: itemID) as? ScanRecognizedItem)).correctedText = "NEW SOURCE"
					}
					try writer.save()
				}
			}
			XCTAssertThrowsError(try ScanPageEdits(access: access).copy(pages: [page], title: "must not publish", in: context, grant: grant), change)
			ScanPageTransaction.beforeSaveForTesting = nil
			let fresh = database.persistence.container.newBackgroundContext()
			try fresh.performAndWait {
				XCTAssertEqual(try fresh.count(for: Scan.fetchRequest()), 1, change)
				let stored = try XCTUnwrap(try fresh.existingObject(with: scanID) as? Scan)
				XCTAssertEqual(stored.lastUpdate, originalUpdate, "Conflict detection must not mutate source sort metadata.")
			}
		}
	}

	@MainActor
	func testRestoreRejectsSiblingPendingReparentAndPreservesItsDraft() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(pageCount: 3)
		let destination = try fixture.makeScan(pageCount: 1)
		let pages = scan.capturesArray
		pages[0].deletedAt = Date()
		try context.save()
		pages[2].parent = destination
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "test")
		XCTAssertThrowsError(try ScanPageEdits(access: access).restore(pages[0], grant: grant))
		XCTAssertEqual(pages[2].parent, destination)
		XCTAssertTrue(context.hasChanges)
		let fresh = database.persistence.container.newBackgroundContext()
		try fresh.performAndWait {
			let restored = try XCTUnwrap(try fresh.existingObject(with: pages[0].objectID) as? ScanCapture)
			let sibling = try XCTUnwrap(try fresh.existingObject(with: pages[2].objectID) as? ScanCapture)
			XCTAssertNotNil(restored.deletedAt)
			XCTAssertEqual(sibling.parent?.objectID, scan.objectID)
		}
	}

	@MainActor
	func testRestoreAdvancesEveryReorderedSiblingRevision() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 3)
		let pages = scan.capturesArray
		pages[0].deletedAt = Date()
		pages[1].order = 5; pages[2].order = 6
		try context.save()
		let revisions = pages.map(\.contentRevision)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "test")
		try ScanPageEdits(access: access).restore(pages[0], grant: grant)
		XCTAssertEqual(pages.map(\.order), [0, 1, 2])
		XCTAssertEqual(pages.map(\.contentRevision), revisions.map { $0 + 1 })
	}

	@MainActor
	func testMixedPageCopyClassifiesIdentityRegardlessOfSelectionOrder() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		var sourcePairs: [(office: Scan, officePage: ScanCapture, identity: Scan, identityPage: ScanCapture)] = []
		for seed in 0..<24 {
			let office = try fixture.makeScan(pageCount: 1)
			office.categoryRaw = ScanCategory.office.rawValue
			let officePage = try XCTUnwrap(office.capturesArray.first)
			let officeBytes = Data([0x11, UInt8(seed), 0x33])
			officePage.imageData = officeBytes
			let identity = try fixture.makeScan(pageCount: 1, locked: true)
			identity.categoryRaw = ScanCategory.identity.rawValue
			let identityPage = try XCTUnwrap(identity.capturesArray.first)
			let identityBytes = Data([0xA1, UInt8(seed), 0xC3])
			identityPage.imageData = identityBytes
			sourcePairs.append((office, officePage, identity, identityPage))
		}
		try context.save()
		let sourceScans = sourcePairs.flatMap { [$0.office, $0.identity] }
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: sourceScans, reason: "mixed-category page copy")
		let edits = ScanPageEdits(access: access)

		for (seed, pair) in sourcePairs.enumerated() {
			let officeBytes = try XCTUnwrap(pair.officePage.imageData)
			let identityBytes = try XCTUnwrap(pair.identityPage.imageData)
			let officeFirst = try edits.copy(pages: [pair.officePage, pair.identityPage], title: "办公室与证件副本A-\(seed)", in: context, grant: grant)
			let identityFirst = try edits.copy(pages: [pair.identityPage, pair.officePage], title: "证件与办公室副本B-\(seed)", in: context, grant: grant)

			XCTAssertEqual(officeFirst.categoryRaw, ScanCategory.identity.rawValue, "seed \(seed), office selected first")
			XCTAssertEqual(identityFirst.categoryRaw, ScanCategory.identity.rawValue, "seed \(seed), identity selected first")
			XCTAssertTrue(officeFirst.locked)
			XCTAssertTrue(identityFirst.locked)
			XCTAssertEqual(officeFirst.capturesArray.compactMap(\.imageData), [officeBytes, identityBytes])
			XCTAssertEqual(identityFirst.capturesArray.compactMap(\.imageData), [identityBytes, officeBytes])
			XCTAssertEqual(pair.officePage.imageData, officeBytes)
			XCTAssertEqual(pair.identityPage.imageData, identityBytes)
			XCTAssertEqual(pair.office.categoryRaw, ScanCategory.office.rawValue)
			XCTAssertEqual(pair.identity.categoryRaw, ScanCategory.identity.rawValue)
		}
	}

	@MainActor
	func testCopyPersistsCompletePagesAndInheritsLock() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer {
			removeSQLiteController(persistence, at: storeURL)
			ScanPageTransaction.beforeSaveForTesting = nil
		}
		let context = persistence.container.viewContext
		let source = try ScanTestFixture(context: context).makeScan(pageCount: 1, locked: true)
		let page = source.capturesArray[0]
		try ScanTestFixture(context: context).setLines([("复制原文", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))], on: page)
		page.rotationQuarterTurns = 1
		try context.save()
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [source], reason: "test")
		let edits = ScanPageEdits(access: session)

		let copied = try edits.copy(pages: [page], title: "已持久副本", in: context, grant: grant)

		XCTAssertFalse(copied.objectID.isTemporaryID)
		XCTAssertTrue(copied.locked)
		let copiedPage = try XCTUnwrap(copied.capturesArray.first)
		XCTAssertEqual(copiedPage.imageData, page.imageData)
		XCTAssertEqual(copiedPage.thumbnailData, page.thumbnailData)
		XCTAssertEqual(copiedPage.rotationQuarterTurns, 1)
		XCTAssertEqual(copiedPage.currentOCRItems.first?.transcript, "复制原文")
		let copiedID = try XCTUnwrap(copied.id)
		let sourceID = try XCTUnwrap(source.id)
		let sourcePageImage = page.imageData

		ScanPageTransaction.beforeSaveForTesting = { throw CocoaError(.fileWriteUnknown) }
		XCTAssertThrowsError(try edits.copy(pages: [page], title: "失败副本", in: context, grant: grant))
		let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		fresh.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		try fresh.performAndWait {
			let request = Scan.fetchRequest()
			let copies = try fresh.fetch(request).filter { $0.id != sourceID }
			XCTAssertEqual(copies.map(\.id), [copiedID])
			let stored = try XCTUnwrap(copies.first)
			XCTAssertTrue(stored.locked)
			XCTAssertEqual(stored.capturesArray.first?.imageData, sourcePageImage)
		}
	}

	@MainActor
	func testEditorOperationsReorderAndMultiRotateSelectedPagesAcrossScansWithoutReencoding() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let firstScan = try fixture.makeScan(pageCount: 2)
		let lockedScan = try fixture.makeScan(pageCount: 1, locked: true)
		let first = firstScan.capturesArray[0], second = firstScan.capturesArray[1]
		let lockedPage = lockedScan.capturesArray[0]
		let firstBytes = Data([0x10, 0x20, 0x30]), lockedBytes = Data([0xA0, 0xB0, 0xC0])
		first.imageData = firstBytes; second.imageData = Data([0x40]); lockedPage.imageData = lockedBytes
		try context.save()
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [firstScan, lockedScan], reason: "page editor test")
		let edits = ScanPageEdits(access: access)

		try edits.reorder([second, first], in: firstScan, grant: grant)
		XCTAssertEqual(firstScan.capturesArray.map(\.objectID), [second.objectID, first.objectID])
		try edits.rotate([first, lockedPage], by: 1, grant: grant)
		XCTAssertEqual(first.rotationQuarterTurns, 1)
		XCTAssertEqual(lockedPage.rotationQuarterTurns, 1)
		XCTAssertEqual(first.imageData, firstBytes)
		XCTAssertEqual(lockedPage.imageData, lockedBytes)

		let merged = try edits.copy(pages: [first, lockedPage], title: "合并原图", in: context, grant: grant)
		XCTAssertTrue(merged.locked, "a copy containing a locked source must itself stay locked")
		XCTAssertEqual(merged.capturesArray.compactMap(\.imageData), [firstBytes, lockedBytes], "cross-scan merge preserves each full source byte sequence")
		XCTAssertEqual(merged.capturesArray.map(\.rotationQuarterTurns), [1, 1])
	}

	@MainActor
	func testLegacyDetailMoveUsesVersionedPageEditTransaction() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let scan = try ScanTestFixture(context: persistence.container.viewContext).makeScan(pageCount: 2)
		let pages = scan.capturesArray
		let originalBytes = pages.map(\.imageData)
		let revisions = pages.map(\.contentRevision)
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "legacy detail move test")
		let reordered = try XCTUnwrap(ScanDetailPageOrdering.moved(pages, page: pages[0], by: 1))
		try ScanPageEdits(access: session).reorder(reordered, in: scan, grant: grant)
		XCTAssertEqual(scan.capturesArray.map(\.objectID), [pages[1].objectID, pages[0].objectID])
		XCTAssertEqual(pages.map(\.contentRevision), revisions.map { $0 + 1 })
		XCTAssertEqual(pages.map(\.imageData), originalBytes)
		XCTAssertNil(ScanDetailPageOrdering.moved(pages, page: pages[0], by: -1), "A boundary move does not alter current ordering.")
	}

	@MainActor
	func testEditableQuickLookRejectsEditBasedOnMaterializedPageVersion() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		let originalBytes = try XCTUnwrap(page.imageData)
		let originalRevision = page.contentRevision
		let originalOCRRevision = page.ocrRevision
		let taskRoot = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-quicklook-stale-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: taskRoot) }
		let taskStore = ScanTaskStore(rootURL: taskRoot)
		let queue = OcrQueue(container: persistence.container, taskStore: taskStore)
		queue.recognizeForTesting = { _ in XCTFail("a stale Quick Look edit must not enqueue OCR"); return [] }
		defer { queue.recognizeForTesting = nil; queue.runDidFinishForTesting = nil }
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true }, ocrQueue: queue)
		let grant = try await access.authorize(scans: [scan], reason: "stale Quick Look edit")
		let preview = QuickLookController(scanCapture: page, grant: grant, accessSession: access, ocrQueue: queue)
		let coordinator = preview.makeCoordinator()
		defer { try? FileManager.default.removeItem(at: coordinator.imageUrl) }
		let qlController = QLPreviewController()
		let previewItem = coordinator.previewController(qlController, previewItemAt: 0)
		let previewURL = try XCTUnwrap(previewItem.previewItemURL)
		let materializedPreviewBytes = try Data(contentsOf: previewURL)

		let replacement = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 40)).image { renderer in
			UIColor.blue.setFill()
			renderer.fill(CGRect(x: 0, y: 0, width: 64, height: 40))
		}
		let sibling = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		sibling.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		var siblingPage: ScanCapture!
		try sibling.performAndWait { siblingPage = try XCTUnwrap(try sibling.existingObject(with: page.objectID) as? ScanCapture) }
		try ScanImport.replace(siblingPage, with: replacement, grant: grant, access: access, expectedContentRevision: originalRevision)
		context.refresh(page, mergeChanges: true)
		let replacementBytes = try XCTUnwrap(page.imageData)
		XCTAssertEqual(page.contentRevision, originalRevision + 1)
		XCTAssertNotEqual(replacementBytes, originalBytes)
		let cachedItem = coordinator.previewController(qlController, previewItemAt: 0)
		XCTAssertEqual(cachedItem.previewItemURL, previewURL, "one controller session keeps its original materialized file")
		XCTAssertEqual(try Data(contentsOf: previewURL), materializedPreviewBytes, "a later page version must not regenerate or overwrite an open Quick Look preview")

		let staleEditedImage = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 32)).image { renderer in
			UIColor.red.setFill()
			renderer.fill(CGRect(x: 0, y: 0, width: 48, height: 32))
		}
		try XCTUnwrap(staleEditedImage.jpegData(compressionQuality: 0.9)).write(to: previewURL, options: .atomic)
		coordinator.previewController(qlController, didUpdateContentsOf: previewItem)

		let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		fresh.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		try fresh.performAndWait {
			let stored = try XCTUnwrap(try fresh.existingObject(with: page.objectID) as? ScanCapture)
			XCTAssertEqual(stored.imageData, replacementBytes, "an edit based on the R0 preview cannot replace persisted R1")
			XCTAssertEqual(stored.imageRevision, 1)
			XCTAssertEqual(stored.contentRevision, originalRevision + 1)
		}
		XCTAssertEqual(page.ocrRevision, originalOCRRevision)
		XCTAssertTrue(try taskStore.loadPending().isEmpty, "a rejected stale edit must not create an OCR checkpoint")
	}

	@MainActor
	func testQuickLookPreviewFailureDoesNotReturnPreexistingBytes() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		let access = ScanAccessSession.shared
		access.sceneDidChange(.active)
		let grant = try await access.authorize(scans: [scan], reason: "invalid Quick Look source")
		let coordinator = QuickLookController(scanCapture: page, grant: grant).makeCoordinator()
		defer { try? FileManager.default.removeItem(at: coordinator.imageUrl) }
		try Data([0xCA, 0xFE, 0xBA, 0xBE]).write(to: coordinator.imageUrl, options: .atomic)
		page.imageData = Data([0x00, 0x01, 0x02])
		try context.save()

		let item = coordinator.previewController(QLPreviewController(), previewItemAt: 0)

		XCTAssertNil(item.previewItemURL, "failed encoding must not expose an existing preview file")
		XCTAssertFalse(FileManager.default.fileExists(atPath: coordinator.imageUrl.path), "only this coordinator's stale file is removed")
	}

	@MainActor
	func testConcurrentQuickLookCoordinatorsDoNotSharePreviewFiles() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		let access = ScanAccessSession.shared
		access.sceneDidChange(.active)
		let grant = try await access.authorize(scans: [scan], reason: "concurrent Quick Look previews")
		let first = QuickLookController(scanCapture: page, grant: grant).makeCoordinator()
		let second = QuickLookController(scanCapture: page, grant: grant).makeCoordinator()
		defer { try? FileManager.default.removeItem(at: first.imageUrl); try? FileManager.default.removeItem(at: second.imageUrl) }

		let firstItem = first.previewController(QLPreviewController(), previewItemAt: 0)
		let secondItem = second.previewController(QLPreviewController(), previewItemAt: 0)

		let firstURL = try XCTUnwrap(firstItem.previewItemURL)
		let secondURL = try XCTUnwrap(secondItem.previewItemURL)
		XCTAssertNotEqual(firstURL, secondURL)
		XCTAssertTrue(FileManager.default.fileExists(atPath: firstURL.path))
		XCTAssertTrue(FileManager.default.fileExists(atPath: secondURL.path))
		let firstNavigation = UINavigationController(rootViewController: QLPreviewController())
		QuickLookController.dismantleUIViewController(firstNavigation, coordinator: first)
		XCTAssertFalse(FileManager.default.fileExists(atPath: firstURL.path))
		XCTAssertTrue(FileManager.default.fileExists(atPath: secondURL.path), "tearing down one session must not remove another's preview")
		let secondNavigation = UINavigationController(rootViewController: QLPreviewController())
		QuickLookController.dismantleUIViewController(secondNavigation, coordinator: second)
	}

	@MainActor
	func testQuickLookPendingConfirmationKeepsMaterializedRevision() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		try ScanTestFixture(context: context).setLines([("原识别", CGRect(x: 0.1, y: 0.2, width: 0.4, height: 0.1))], on: page)
		let item = try XCTUnwrap(page.currentOCRItems.first)
		let taskRoot = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-quicklook-confirm-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: taskRoot) }
		let taskStore = ScanTaskStore(rootURL: taskRoot)
		let queue = OcrQueue(container: persistence.container, taskStore: taskStore)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true }, ocrQueue: queue)
		let grant = try await access.authorize(scans: [scan], reason: "stale Quick Look confirmation")
		try ScanPageEdits(access: access).correct(item, text: "手工修订", suppressed: false, grant: grant)
		let openedRevision = page.contentRevision
		let coordinator = QuickLookController(scanCapture: page, grant: grant, accessSession: access, ocrQueue: queue).makeCoordinator()
		defer { coordinator.cleanup() }
		let qlController = QLPreviewController()
		let previewItem = coordinator.previewController(qlController, previewItemAt: 0)
		let previewURL = try XCTUnwrap(previewItem.previewItemURL)
		let staleEdit = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 32)).image { renderer in
			UIColor.orange.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 48, height: 32))
		}
		try XCTUnwrap(staleEdit.jpegData(compressionQuality: 0.9)).write(to: previewURL, options: .atomic)
		coordinator.previewController(qlController, didUpdateContentsOf: previewItem)

		let replacement = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 40)).image { renderer in
			UIColor.cyan.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 64, height: 40))
		}
		let sibling = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		sibling.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		var siblingPage: ScanCapture!
		try sibling.performAndWait { siblingPage = try XCTUnwrap(try sibling.existingObject(with: page.objectID) as? ScanCapture) }
		try ScanImport.replace(siblingPage, with: replacement, grant: grant, access: access, expectedContentRevision: openedRevision)
		context.refresh(page, mergeChanges: true)
		let replacementBytes = try XCTUnwrap(page.imageData)
		coordinator.confirmPendingEdit()

		let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		fresh.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		try fresh.performAndWait {
			let stored = try XCTUnwrap(try fresh.existingObject(with: page.objectID) as? ScanCapture)
			XCTAssertEqual(stored.imageData, replacementBytes)
			XCTAssertEqual(stored.imageRevision, 1)
			XCTAssertEqual(stored.contentRevision, openedRevision + 1)
			XCTAssertEqual(stored.recognizedItemsArray.first?.correctedText, "手工修订", "replacement keeps the user's OCR correction as stale history")
			XCTAssertTrue(stored.currentOCRItems.isEmpty, "the replacement image must not treat old OCR as current")
		}
		XCTAssertTrue(try taskStore.loadPending().isEmpty, "a stale confirmation must not queue OCR")
	}

	@MainActor
	func testQuickLookAcceptsSecondEditAfterOwnOCRAndIgnoresDuplicateCallback() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		let taskRoot = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-quicklook-repeat-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: taskRoot) }
		let taskStore = ScanTaskStore(rootURL: taskRoot)
		let queue = OcrQueue(container: persistence.container, taskStore: taskStore)
		var recognizerCalls = 0
		queue.recognizeForTesting = { _ in
			recognizerCalls += 1
			return [ScanOCRValue(order: 0, text: "Quick Look OCR \(recognizerCalls)", box: CGRect(x: 0.1, y: 0.2, width: 0.4, height: 0.1))]
		}
		defer { queue.recognizeForTesting = nil; queue.runDidFinishForTesting = nil }
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true }, ocrQueue: queue)
		let grant = try await access.authorize(scans: [scan], reason: "repeat Quick Look edit")
		let coordinator = QuickLookController(scanCapture: page, grant: grant, accessSession: access, ocrQueue: queue).makeCoordinator()
		defer { coordinator.cleanup() }
		let qlController = QLPreviewController()
		let previewItem = coordinator.previewController(qlController, previewItemAt: 0)
		let previewURL = try XCTUnwrap(previewItem.previewItemURL)
		let firstEdit = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 32)).image { renderer in
			UIColor.red.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 48, height: 32))
		}
		let firstEditData = try XCTUnwrap(firstEdit.jpegData(compressionQuality: 0.9))
		try firstEditData.write(to: previewURL, options: .atomic)
		let firstOCRFinished = expectation(description: "first edited image OCR succeeds")
		let firstObserver = NotificationCenter.default.addObserver(forName: .scanOcrDidFinish, object: scan.objectID, queue: .main) { _ in firstOCRFinished.fulfill() }
		coordinator.previewController(qlController, didUpdateContentsOf: previewItem)
		XCTAssertEqual(page.imageRevision, 1)
		coordinator.previewController(qlController, didUpdateContentsOf: previewItem)
		XCTAssertEqual(page.imageRevision, 1, "a duplicate callback for the accepted image must not re-import or enqueue a second OCR")
		await fulfillment(of: [firstOCRFinished], timeout: 8)
		NotificationCenter.default.removeObserver(firstObserver)
		XCTAssertEqual(page.contentRevision, 2, "the first successful OCR advances content revision after the image save")
		XCTAssertEqual(page.ocrRevision, page.imageRevision)
		XCTAssertEqual(recognizerCalls, 1)

		let secondEdit = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 32)).image { renderer in
			UIColor.green.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 48, height: 32))
		}
		try XCTUnwrap(secondEdit.jpegData(compressionQuality: 0.9)).write(to: previewURL, options: .atomic)
		let secondOCRFinished = expectation(description: "second edited image OCR succeeds")
		let secondObserver = NotificationCenter.default.addObserver(forName: .scanOcrDidFinish, object: scan.objectID, queue: .main) { _ in secondOCRFinished.fulfill() }
		defer { NotificationCenter.default.removeObserver(secondObserver) }
		coordinator.previewController(qlController, didUpdateContentsOf: previewItem)
		XCTAssertEqual(page.imageRevision, 2, "the completed owned OCR revision must become the next edit baseline")
		await fulfillment(of: [secondOCRFinished], timeout: 8)
		XCTAssertEqual(page.contentRevision, 4)
		XCTAssertEqual(page.imageRevision, 2)
		XCTAssertEqual(page.ocrRevision, 2)
		XCTAssertEqual(page.currentOCRItems.first?.transcript, "Quick Look OCR 2")
		XCTAssertEqual(recognizerCalls, 2)
		XCTAssertTrue(try taskStore.loadPending().isEmpty)
	}

	@MainActor
	func testReadOnlyQuickLookRejectsLateEditDelegateWithoutChangingImageOrOCR() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let scan = try ScanTestFixture(context: persistence.container.viewContext).makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		try ScanTestFixture(context: persistence.container.viewContext).setLines([("original receipt OCR", CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.1))], on: page)
		let originalBytes = try XCTUnwrap(page.imageData)
		let originalText = try XCTUnwrap(page.currentOCRItems.first?.transcript)
		let originalImageRevision = page.imageRevision
		let originalContentRevision = page.contentRevision
		let access = ScanAccessSession.shared
		access.sceneDidChange(.active)
		let grant = try await access.authorize(scans: [scan], reason: "read-only receipt preview")
		let preview = QuickLookController(scanCapture: page, grant: grant, isReadOnly: true)
		let coordinator = preview.makeCoordinator()
		let editedImage = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 48)).image { renderer in
			UIColor.black.setFill()
			renderer.fill(CGRect(x: 0, y: 0, width: 48, height: 48))
		}
		let editURL = coordinator.imageUrl
		defer { try? FileManager.default.removeItem(at: editURL) }
		try XCTUnwrap(editedImage.jpegData(compressionQuality: 0.9)).write(to: editURL)
		let controller = QLPreviewController()

		XCTAssertEqual(coordinator.previewController(controller, editingModeFor: ScanPreview(url: editURL, title: "test")), .disabled)
		coordinator.previewController(controller, didUpdateContentsOf: ScanPreview(url: editURL, title: "test"))

		XCTAssertEqual(page.imageData, originalBytes)
		XCTAssertEqual(page.imageRevision, originalImageRevision)
		XCTAssertEqual(page.contentRevision, originalContentRevision)
		XCTAssertEqual(page.currentOCRItems.first?.transcript, originalText)
	}

	@MainActor
	func testCorrectionChangesEffectiveTextWithoutChangingTranscript() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		try fixture.setLines([("原文", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))], on: page)
		let item = try XCTUnwrap(page.currentOCRItems.first)
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "test")

		try ScanPageEdits(access: session).correct(item, text: "修订", suppressed: false, grant: grant)

		XCTAssertEqual(item.transcript, "原文")
		XCTAssertEqual(item.effectiveText, "修订")
	}

	@MainActor
	func testOCRDraftKeepsDuplicateAndMissingRowUUIDsSeparateWhenCopyingAndSaving() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		try fixture.setLines([("一", .zero), ("二", .zero), ("三", .zero)], on: page)
		let items = page.currentOCRItems
		items[1].id = items[0].id
		items[2].id = nil
		try context.save()
		let draft = try XCTUnwrap(ScanOCRPageDraft(page: page, scan: scan))
		XCTAssertTrue(draft.matches(page, of: scan))
		XCTAssertEqual(draft.texts.count, 3)
		draft.texts[items[0].objectID] = "甲"
		draft.suppressed.insert(items[1].objectID)
		draft.texts[items[2].objectID] = nil
		XCTAssertThrowsError(try draft.corrections(for: page, of: scan))
		draft.texts[items[2].objectID] = "丙"
		XCTAssertEqual(try draft.copyText(for: page, of: scan, preserveLineBreaks: true), "甲\n丙")
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "edit OCR")
		let changes = try draft.corrections(for: page, of: scan)
		try ScanPageEdits(access: session).correct(changes, on: page, expectedContentRevision: draft.contentRevision, grant: grant)
		XCTAssertFalse(draft.matches(page, of: scan))
		XCTAssertThrowsError(try draft.corrections(for: page, of: scan))
		context.refresh(page, mergeChanges: false)
		XCTAssertEqual(page.currentOCRItems.map(\.correctedText), ["甲", nil, "丙"])
		XCTAssertEqual(page.currentOCRItems.map(\.isSuppressed), [false, true, false])
	}

	@MainActor
	func testBatchOCRCorrectionCommitsRowsTogetherAndKeepsOriginalImageAndTranscripts() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		try ScanTestFixture(context: context).setLines([
			("机器原文一", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.08)),
			("机器原文二", CGRect(x: 0.1, y: 0.35, width: 0.3, height: 0.08))
		], on: page)
		let items = page.currentOCRItems
		let originalImage = try XCTUnwrap(page.imageData)
		let openedRevision = page.contentRevision
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "batch OCR test")

		try ScanPageEdits(access: access).correct([
			(item: items[0], text: "人工修订一", suppressed: false),
			(item: items[1], text: "", suppressed: true)
		], on: page, expectedContentRevision: openedRevision, grant: grant)

		XCTAssertEqual(items[0].transcript, "机器原文一")
		XCTAssertEqual(items[0].effectiveText, "人工修订一")
		XCTAssertEqual(items[1].transcript, "机器原文二")
		XCTAssertEqual(items[1].correctedText, "")
		XCTAssertNil(items[1].effectiveText)
		XCTAssertTrue(items[1].isSuppressed)
		XCTAssertEqual(page.imageData, originalImage)
		XCTAssertEqual(page.contentRevision, openedRevision + 1)
	}

	@MainActor
	func testBatchOCRCorrectionSaveFailureRollsBackAllRowsAndKeepsUnrelatedPendingEdits() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		defer { ScanPageTransaction.beforeSaveForTesting = nil }
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		try ScanTestFixture(context: context).setLines([
			("原文一", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.08)),
			("原文二", CGRect(x: 0.1, y: 0.35, width: 0.3, height: 0.08))
		], on: page)
		let items = page.currentOCRItems
		let ids = items.map(\.objectID)
		let pageID = page.objectID
		let revision = page.contentRevision
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "batch rollback test")
		scan.title = "本地未提交标题"
		ScanPageTransaction.beforeSaveForTesting = { throw CocoaError(.fileWriteUnknown) }

		XCTAssertThrowsError(try ScanPageEdits(access: access).correct([
			(item: items[0], text: "部分修订", suppressed: false),
			(item: items[1], text: "整批应回滚", suppressed: true)
		], on: page, expectedContentRevision: revision, grant: grant))
		XCTAssertEqual(scan.title, "本地未提交标题", "the operation must not save unrelated view-context edits")
		XCTAssertTrue(context.hasChanges)
		ScanPageTransaction.beforeSaveForTesting = nil
		let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		fresh.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		try fresh.performAndWait {
			let storedPage = try XCTUnwrap(try fresh.existingObject(with: pageID) as? ScanCapture)
			XCTAssertEqual(storedPage.contentRevision, revision)
			XCTAssertEqual(storedPage.currentOCRItems.map(\.objectID), ids)
			XCTAssertEqual(storedPage.currentOCRItems.map(\.transcript), ["原文一", "原文二"])
			XCTAssertTrue(storedPage.currentOCRItems.allSatisfy { $0.correctedText == nil && !$0.isSuppressed })
		}
	}

	@MainActor
	func testBatchOCRCorrectionRejectsStaleRevisionDuplicateRowsAndCrossPageItems() async throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 2)
		let first = scan.capturesArray[0], second = scan.capturesArray[1]
		try ScanTestFixture(context: context).setLines([("第一行", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.08))], on: first)
		try ScanTestFixture(context: context).setLines([("另一页", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.08))], on: second)
		let firstItem = try XCTUnwrap(first.currentOCRItems.first)
		let secondItem = try XCTUnwrap(second.currentOCRItems.first)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "batch validation test")
		let edits = ScanPageEdits(access: access)

		XCTAssertThrowsError(try edits.correct([(item: firstItem, text: "修订", suppressed: false)], on: first, expectedContentRevision: first.contentRevision + 1, grant: grant))
		XCTAssertThrowsError(try edits.correct([(item: firstItem, text: "一", suppressed: false), (item: firstItem, text: "二", suppressed: true)], on: first, expectedContentRevision: first.contentRevision, grant: grant))
		XCTAssertThrowsError(try edits.correct([(item: secondItem, text: "跨页修订", suppressed: false)], on: first, expectedContentRevision: first.contentRevision, grant: grant))
		XCTAssertEqual(firstItem.transcript, "第一行")
		XCTAssertNil(firstItem.correctedText)
		XCTAssertFalse(firstItem.isSuppressed)
	}

	@MainActor
	func testBatchOCRCorrectionRejectsRowsThatAreNoLongerCurrentOCR() async throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		try ScanTestFixture(context: context).setLines([("旧图识别", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.08))], on: page)
		let oldItem = try XCTUnwrap(page.recognizedItemsArray.first)
		page.ocrRevision = page.imageRevision + 1
		try context.save()
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "stale OCR test")

		XCTAssertThrowsError(try ScanPageEdits(access: access).correct([
			(item: oldItem, text: "不能套用到当前图片", suppressed: false)
		], on: page, expectedContentRevision: page.contentRevision, grant: grant))
		XCTAssertEqual(oldItem.transcript, "旧图识别")
		XCTAssertNil(oldItem.correctedText)
		XCTAssertFalse(oldItem.isSuppressed)
		XCTAssertTrue(page.currentOCRItems.isEmpty)
	}

	@MainActor
	func testReplacingPageKeepsOCRRowsButMakesThemStale() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		try fixture.setLines([("原文", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))], on: page)
		let oldItems = page.recognizedItemsArray
		let replacement = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 32)).image { renderer in
			UIColor.black.setFill()
			renderer.fill(CGRect(x: 0, y: 0, width: 48, height: 32))
		}
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "test")

		try ScanImport.replace(page, with: replacement, grant: grant, access: session)

		XCTAssertEqual(page.imageRevision, 1, "替换页图必须递增 imageRevision")
		XCTAssertEqual(page.contentRevision, 1, "替换页图必须递增 contentRevision")
		XCTAssertEqual(page.recognizedItemsArray.map(\.objectID), oldItems.map(\.objectID), "旧 OCR 应保留用于恢复，但换图后失效")
		XCTAssertTrue(page.currentOCRItems.isEmpty, "换图后旧 OCR 不能作为当前结果")
		XCTAssertEqual(page.ocrRevision, 0)
	}

	@MainActor
	func testQuickLookReplacementRejectsStaleConfirmedRevision() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = scan.capturesArray[0]
		let pageID = page.objectID
		let confirmedRevision = page.contentRevision
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "test")
		let coordinator = persistence.container.persistentStoreCoordinator
		let sibling = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		sibling.persistentStoreCoordinator = coordinator
		try sibling.performAndWait {
			let changed = try XCTUnwrap(try sibling.existingObject(with: pageID) as? ScanCapture)
			changed.contentRevision += 1
			changed.imageData = Data([0x55])
			try sibling.save()
		}
		let replacement = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 32)).image { renderer in
			UIColor.black.setFill()
			renderer.fill(CGRect(x: 0, y: 0, width: 48, height: 32))
		}

		XCTAssertThrowsError(try ScanImport.replace(page, with: replacement, grant: grant, access: session, expectedContentRevision: confirmedRevision))
		let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		fresh.persistentStoreCoordinator = coordinator
		try fresh.performAndWait {
			let stored = try XCTUnwrap(try fresh.existingObject(with: pageID) as? ScanCapture)
			XCTAssertEqual(stored.contentRevision, confirmedRevision + 1)
			XCTAssertEqual(stored.imageData, Data([0x55]), "旧确认不能覆盖确认后出现的新页面版本")
		}
	}

	func testSQLiteRejectsPageWriteAfterSiblingContextChangesRow() throws {
		let storeURL = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-page-race-\(UUID().uuidString).sqlite")
		let persistence = PersistenceController(inMemory: false, storeURL: storeURL, cloudKitEnabled: false)
		defer {
			removeSQLiteController(persistence, at: storeURL)
			ScanPageTransaction.beforeSaveForTesting = nil
		}
		let coordinator = persistence.container.persistentStoreCoordinator
		let source = try ScanTestFixture(context: persistence.container.viewContext).makeScan(pageCount: 1)
		let pageID = source.capturesArray[0].objectID
		let sibling = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		sibling.persistentStoreCoordinator = coordinator
		ScanPageTransaction.beforeSaveForTesting = {
			try sibling.performAndWait {
				let changed = try XCTUnwrap(try sibling.existingObject(with: pageID) as? ScanCapture)
				changed.imageRevision = 1
				changed.contentRevision = 1
				try sibling.save()
			}
		}

		XCTAssertThrowsError(try ScanPageTransaction.perform(coordinator: coordinator, mergingInto: []) { context in
			let page = try XCTUnwrap(try context.existingObject(with: pageID) as? ScanCapture)
			page.imageData = Data([0x42])
			page.contentRevision = 1
		})

		let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		fresh.persistentStoreCoordinator = coordinator
		try fresh.performAndWait {
			let page = try XCTUnwrap(try fresh.existingObject(with: pageID) as? ScanCapture)
			XCTAssertEqual(page.imageRevision, 1)
			XCTAssertNotEqual(page.imageData, Data([0x42]), "失败的事务不能部分写入替换图")
		}
	}

	func testOCRSaveRejectsReplacementAfterRevisionCheck() throws {
		let storeURL = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-ocr-race-\(UUID().uuidString).sqlite")
		let persistence = PersistenceController(inMemory: false, storeURL: storeURL, cloudKitEnabled: false)
		defer {
			removeSQLiteController(persistence, at: storeURL)
			ScanPageTransaction.beforeSaveForTesting = nil
		}
		let coordinator = persistence.container.persistentStoreCoordinator
		let scan = try ScanTestFixture(context: persistence.container.viewContext).makeScan(pageCount: 1)
		let page = scan.capturesArray[0]
		try OcrQueue.commit([ScanOCRValue(order: 0, text: "已有识别", box: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))], to: page.objectID, expectedImageRevision: 0, expectedContentRevision: 0, coordinator: coordinator, mergingInto: [persistence.container.viewContext], access: try accessSnapshot(for: scan), save: { try $0.save() })
		let expectedContentRevision = page.contentRevision
		let existingItemID = try XCTUnwrap(page.recognizedItemsArray.first?.objectID)
		let pageID = page.objectID
		let sibling = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		sibling.persistentStoreCoordinator = coordinator
		ScanPageTransaction.beforeSaveForTesting = {
			try sibling.performAndWait {
				let changed = try XCTUnwrap(try sibling.existingObject(with: pageID) as? ScanCapture)
				changed.imageData = Data([0x99])
				changed.imageRevision = 1
				changed.contentRevision = expectedContentRevision + 1
				try sibling.save()
			}
		}

		XCTAssertThrowsError(try OcrQueue.commit(
			[ScanOCRValue(order: 0, text: "过期OCR", box: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))],
			to: pageID,
			expectedImageRevision: 0,
			expectedContentRevision: expectedContentRevision,
			coordinator: coordinator,
			mergingInto: [], access: try accessSnapshot(for: scan), save: { try $0.save() }
		))
		let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		fresh.persistentStoreCoordinator = coordinator
		try fresh.performAndWait {
			let stored = try XCTUnwrap(try fresh.existingObject(with: pageID) as? ScanCapture)
			XCTAssertEqual(stored.imageRevision, 1)
			XCTAssertEqual(stored.imageData, Data([0x99]))
			XCTAssertEqual(stored.recognizedItemsArray.map(\.objectID), [existingItemID], "冲突时删除旧 OCR 的操作也必须回滚")
			XCTAssertEqual(stored.recognizedItemsArray.first?.transcript, "已有识别")
		}
	}

	@MainActor
	func testConfirmedSameImageRerunInvokesInjectedRecognizer() async throws {
		let (persistence, storeURL, scan, page, queue, session, grant, original) = try await makeConfirmedRerunFixture()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let runFinished = expectation(description: "实际队列运行退出")
		let successNotification = expectation(description: "显式重识别完成")
		let countLock = NSLock()
		var recognitionCount = 0
		queue.recognizeForTesting = { _ in
			countLock.lock(); recognitionCount += 1; countLock.unlock()
			return []
		}
		queue.runDidFinishForTesting = { runFinished.fulfill() }
		let observer = NotificationCenter.default.addObserver(forName: .scanOcrDidFinish, object: scan.objectID, queue: .main) { _ in successNotification.fulfill() }
		defer {
			NotificationCenter.default.removeObserver(observer)
			queue.recognizeForTesting = nil
			queue.runDidFinishForTesting = nil
		}

		XCTAssertTrue(enqueueConfirmedRerun(page, confirmedContentRevision: original.contentRevision, queue: queue, session: session, grant: grant))
		await fulfillment(of: [runFinished], timeout: 8)
		await fulfillment(of: [successNotification], timeout: 8)
		countLock.lock(); let actualCount = recognitionCount; countLock.unlock()
		XCTAssertEqual(actualCount, 1, "current OCR is skipped by ordinary enqueue; explicit confirmed rerun must recognize it")
		let pageID = page.objectID
		let scanID = scan.objectID
		let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		fresh.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		try fresh.performAndWait {
			let storedScan = try XCTUnwrap(try fresh.existingObject(with: scanID) as? Scan)
			let storedPage = try XCTUnwrap(try fresh.existingObject(with: pageID) as? ScanCapture)
			XCTAssertTrue(storedPage.recognizedItemsArray.isEmpty, "confirmed successful empty result removes old corrected OCR")
			XCTAssertEqual(storedPage.ocrRevision, original.imageRevision)
			XCTAssertEqual(storedPage.imageRevision, original.imageRevision)
			XCTAssertEqual(storedPage.contentRevision, original.contentRevision + 1)
			XCTAssertEqual(storedPage.imageData, original.imageData)
			XCTAssertEqual(storedScan.title, original.title)
			XCTAssertEqual(storedScan.amountText, original.amountText)
			XCTAssertEqual(storedScan.merchant, original.merchant)
			XCTAssertEqual(storedScan.receiptDate, original.receiptDate)
		}
	}

	@MainActor
	func testSameImageRecognitionErrorKeepsPersistedOCRCorrections() async throws {
		let (persistence, storeURL, scan, page, queue, session, grant, original) = try await makeConfirmedRerunFixture()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let runFinished = expectation(description: "识别错误的实际队列运行退出")
		let noSuccess = expectation(description: "识别抛错不发布 OCR 完成")
		noSuccess.isInverted = true
		let scanID = scan.objectID, pageID = page.objectID
		let observer = NotificationCenter.default.addObserver(forName: .scanOcrDidFinish, object: scanID, queue: .main) { _ in noSuccess.fulfill() }
		let countLock = NSLock()
		var recognitionCount = 0
		queue.recognizeForTesting = { _ in
			countLock.lock(); recognitionCount += 1; countLock.unlock()
			throw NSError(domain: "ScanPageTests.Recognition", code: 1)
		}
		queue.runDidFinishForTesting = { runFinished.fulfill() }
		defer { NotificationCenter.default.removeObserver(observer); queue.recognizeForTesting = nil; queue.runDidFinishForTesting = nil }

		XCTAssertTrue(enqueueConfirmedRerun(page, confirmedContentRevision: original.contentRevision, queue: queue, session: session, grant: grant))
		await fulfillment(of: [runFinished], timeout: 8)
		await fulfillment(of: [noSuccess], timeout: 0.1)
		countLock.lock(); let actualCount = recognitionCount; countLock.unlock()
		XCTAssertEqual(actualCount, 1, "测试必须经过实际 OCR 队列并注入一次识别错误")
		XCTAssertFalse(queue.isRunning(scan))
		try assertUnchangedOCRState(original, scanID: scanID, pageID: pageID, in: persistence)
	}

	@MainActor
	func testSameImageSaveErrorKeepsPersistedOCRCorrections() async throws {
		let (persistence, storeURL, scan, page, queue, session, grant, original) = try await makeConfirmedRerunFixture()
		defer {
			removeSQLiteController(persistence, at: storeURL)
			ScanPageTransaction.beforeSaveForTesting = nil
		}
		let runFinished = expectation(description: "事务保存错误的实际队列运行退出")
		let saveReached = expectation(description: "同图 OCR 到达真实事务保存前 hook")
		let noSuccess = expectation(description: "保存抛错不发布 OCR 完成")
		noSuccess.isInverted = true
		let scanID = scan.objectID, pageID = page.objectID
		let observer = NotificationCenter.default.addObserver(forName: .scanOcrDidFinish, object: scanID, queue: .main) { _ in noSuccess.fulfill() }
		let countLock = NSLock()
		var recognitionCount = 0
		queue.recognizeForTesting = { _ in
			countLock.lock(); recognitionCount += 1; countLock.unlock()
			return [ScanOCRValue(order: 0, text: "不得写入", box: CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.2))]
		}
		queue.runDidFinishForTesting = { runFinished.fulfill() }
		ScanPageTransaction.beforeSaveForTesting = {
			saveReached.fulfill()
			throw CocoaError(.fileWriteUnknown)
		}
		defer { NotificationCenter.default.removeObserver(observer); queue.recognizeForTesting = nil; queue.runDidFinishForTesting = nil }

		XCTAssertTrue(enqueueConfirmedRerun(page, confirmedContentRevision: original.contentRevision, queue: queue, session: session, grant: grant))
		await fulfillment(of: [runFinished], timeout: 8)
		countLock.lock(); let actualCount = recognitionCount; countLock.unlock()
		if actualCount > 0 {
			await fulfillment(of: [saveReached], timeout: 8)
		} else {
			XCTFail("ordinary enqueue skipped same-image OCR before the save-failure injection point")
		}
		await fulfillment(of: [noSuccess], timeout: 0.1)
		XCTAssertEqual(actualCount, 1, "事务保存失败用例须先实际识别")
		XCTAssertFalse(queue.isRunning(scan))
		try assertUnchangedOCRState(original, scanID: scanID, pageID: pageID, in: persistence)
	}

	@MainActor
	func testConfirmedRerunRejectsStaleRevisionAfterNewCorrection() async throws {
		let (persistence, storeURL, scan, page, queue, session, grant, original) = try await makeConfirmedRerunFixture()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let item = try XCTUnwrap(page.recognizedItemsArray.first)
		try ScanPageEdits(access: session).correct(item, text: "较新的用户修订", suppressed: false, grant: grant)
		let noSuccess = expectation(description: "旧版确认不产生 OCR 完成")
		noSuccess.isInverted = true
		let scanID = scan.objectID
		let observer = NotificationCenter.default.addObserver(forName: .scanOcrDidFinish, object: scanID, queue: .main) { _ in noSuccess.fulfill() }
		var recognitionCount = 0
		queue.recognizeForTesting = { _ in
			recognitionCount += 1
			return [ScanOCRValue(order: 0, text: "过期确认结果", box: CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.2))]
		}
		defer { NotificationCenter.default.removeObserver(observer); queue.recognizeForTesting = nil }

		XCTAssertFalse(enqueueConfirmedRerun(page, confirmedContentRevision: original.contentRevision, queue: queue, session: session, grant: grant))
		XCTAssertFalse(queue.isRunning(scan))
		await fulfillment(of: [noSuccess], timeout: 0.1)
		XCTAssertEqual(recognitionCount, 0)
		let pageID = page.objectID
		let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		fresh.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		try fresh.performAndWait {
			let storedPage = try XCTUnwrap(try fresh.existingObject(with: pageID) as? ScanCapture)
			XCTAssertEqual(storedPage.contentRevision, original.contentRevision + 1)
			XCTAssertEqual(storedPage.recognizedItemsArray.map(\.objectID), [original.itemID])
			XCTAssertEqual(storedPage.recognizedItemsArray.first?.transcript, original.transcript)
			XCTAssertEqual(storedPage.recognizedItemsArray.first?.correctedText, "较新的用户修订")
			XCTAssertFalse(storedPage.recognizedItemsArray.first?.isSuppressed ?? true)
			XCTAssertEqual(storedPage.imageData, original.imageData)
		}
	}

	@MainActor
	func testConfirmedRerunRejectsCorrectionMadeDuringRecognition() async throws {
		let (persistence, storeURL, scan, page, queue, session, grant, original) = try await makeConfirmedRerunFixture()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let item = try XCTUnwrap(page.recognizedItemsArray.first)
		let recognitionStarted = expectation(description: "已使用确认版本开始识别")
		let runFinished = expectation(description: "旧确认队列结束")
		let releaseRecognition = DispatchSemaphore(value: 0)
		let noSuccess = expectation(description: "确认后产生新修订时不报告 OCR 完成")
		noSuccess.isInverted = true
		let scanID = scan.objectID, pageID = page.objectID
		let observer = NotificationCenter.default.addObserver(forName: .scanOcrDidFinish, object: scanID, queue: .main) { _ in noSuccess.fulfill() }
		queue.recognizeForTesting = { _ in
			recognitionStarted.fulfill()
			if releaseRecognition.wait(timeout: .now() + 8) == .timedOut { XCTFail("测试未释放识别门") }
			return [ScanOCRValue(order: 0, text: "过期确认 OCR", box: CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.2))]
		}
		queue.runDidFinishForTesting = { runFinished.fulfill() }
		defer { NotificationCenter.default.removeObserver(observer); queue.recognizeForTesting = nil; queue.runDidFinishForTesting = nil }

		XCTAssertTrue(enqueueConfirmedRerun(page, confirmedContentRevision: original.contentRevision, queue: queue, session: session, grant: grant))
		await fulfillment(of: [recognitionStarted], timeout: 8)
		try ScanPageEdits(access: session).correct(item, text: "确认后新修订", suppressed: false, grant: grant)
		releaseRecognition.signal()
		await fulfillment(of: [runFinished], timeout: 8)
		await fulfillment(of: [noSuccess], timeout: 0.1)
		XCTAssertFalse(queue.isRunning(scan))
		let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		fresh.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		try fresh.performAndWait {
			let storedPage = try XCTUnwrap(try fresh.existingObject(with: pageID) as? ScanCapture)
			XCTAssertEqual(storedPage.contentRevision, original.contentRevision + 1)
			XCTAssertEqual(storedPage.recognizedItemsArray.map(\.objectID), [original.itemID])
			XCTAssertEqual(storedPage.recognizedItemsArray.first?.transcript, original.transcript)
			XCTAssertEqual(storedPage.recognizedItemsArray.first?.correctedText, "确认后新修订")
			XCTAssertFalse(storedPage.recognizedItemsArray.first?.isSuppressed ?? true)
			XCTAssertEqual(storedPage.imageData, original.imageData)
		}
	}

	@MainActor
	func testDirectOCRCommitRejectsSameImageCorrectionWithoutConfirmation() async throws {
		let (persistence, storeURL, scan, page, _, session, grant, original) = try await makeConfirmedRerunFixture()
		defer { removeSQLiteController(persistence, at: storeURL) }
		XCTAssertThrowsError(try OcrQueue.commit(
			[ScanOCRValue(order: 0, text: "未经确认的OCR", box: CGRect(x: 0, y: 0, width: 1, height: 1))],
			to: page.objectID,
			expectedImageRevision: page.imageRevision,
			expectedContentRevision: page.contentRevision,
			coordinator: persistence.container.persistentStoreCoordinator,
			mergingInto: [persistence.container.viewContext],
			access: try session.ocrAccess(for: scan, grant: grant),
			save: { try $0.save() }
		))
		try assertUnchangedOCRState(original, scanID: scan.objectID, pageID: page.objectID, in: persistence)
	}

	@MainActor
	func testReplacementAfterOCRSaveInvalidatesResult() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = scan.capturesArray[0]
		try OcrQueue.commit(
			[ScanOCRValue(order: 0, text: "本次OCR", box: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))],
			to: page.objectID,
			expectedImageRevision: page.imageRevision,
			expectedContentRevision: page.contentRevision,
			coordinator: persistence.container.persistentStoreCoordinator,
			mergingInto: [context], access: try accessSnapshot(for: scan), save: { try $0.save() }
		)
		XCTAssertEqual(page.currentOCRItems.first?.transcript, "本次OCR")
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "test")
		let replacement = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 32)).image { renderer in UIColor.black.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 48, height: 32)) }

		try ScanImport.replace(page, with: replacement, grant: grant, access: session)

		let pageID = page.objectID
		let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		fresh.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		try fresh.performAndWait {
			let stored = try XCTUnwrap(try fresh.existingObject(with: pageID) as? ScanCapture)
			XCTAssertEqual(stored.imageRevision, 1)
			XCTAssertEqual(stored.ocrRevision, 0)
			XCTAssertTrue(stored.currentOCRItems.isEmpty)
			XCTAssertEqual(stored.recognizedItemsArray.first?.transcript, "本次OCR", "换图成功时保留旧OCR记录，但立即失效")
		}
	}

	func testConcurrentCorrectionRejectsOCRCommit() throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer {
			removeSQLiteController(persistence, at: storeURL)
			ScanPageTransaction.beforeSaveForTesting = nil
		}
		let coordinator = persistence.container.persistentStoreCoordinator
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = scan.capturesArray[0]
		try ScanTestFixture(context: context).setLines([("原识别", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))], on: page)
		let pageID = page.objectID
		let itemID = page.recognizedItemsArray[0].objectID
		let sibling = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		sibling.persistentStoreCoordinator = coordinator
		ScanPageTransaction.beforeSaveForTesting = {
			try sibling.performAndWait {
				let changed = try XCTUnwrap(try sibling.existingObject(with: itemID) as? ScanRecognizedItem)
				let parent = try XCTUnwrap(try sibling.existingObject(with: pageID) as? ScanCapture)
				changed.correctedText = "并发手工修订"
				parent.contentRevision = 1
				try sibling.save()
			}
		}

		XCTAssertThrowsError(try OcrQueue.commit(
			[ScanOCRValue(order: 0, text: "迟到识别", box: CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.3))],
			to: pageID,
			expectedImageRevision: 0,
			expectedContentRevision: 0,
			coordinator: coordinator,
			mergingInto: [context], access: try accessSnapshot(for: scan), save: { try $0.save() }
		))
		let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		fresh.persistentStoreCoordinator = coordinator
		try fresh.performAndWait {
			let stored = try XCTUnwrap(try fresh.existingObject(with: itemID) as? ScanRecognizedItem)
			XCTAssertEqual(stored.transcript, "原识别")
			XCTAssertEqual(stored.correctedText, "并发手工修订")
		}
	}

	func testOCRSaveConflictPreservesConcurrentCorrection() throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer {
			removeSQLiteController(persistence, at: storeURL)
			ScanPageTransaction.beforeSaveForTesting = nil
		}
		let coordinator = persistence.container.persistentStoreCoordinator
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = scan.capturesArray[0]
		try ScanTestFixture(context: context).setLines([("初始OCR", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.2))], on: page)
		try context.save()
		let pageID = page.objectID
		let itemID = try XCTUnwrap(page.recognizedItemsArray.first?.objectID)
		let sibling = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		sibling.persistentStoreCoordinator = coordinator
		ScanPageTransaction.beforeSaveForTesting = {
			try sibling.performAndWait {
				let storedItem = try XCTUnwrap(try sibling.existingObject(with: itemID) as? ScanRecognizedItem)
				let storedPage = try XCTUnwrap(try sibling.existingObject(with: pageID) as? ScanCapture)
				storedItem.correctedText = "并发修订"
				storedPage.contentRevision += 1
				try sibling.save()
			}
		}

		XCTAssertThrowsError(try OcrQueue.commit(
			[ScanOCRValue(order: 0, text: "替换OCR", box: CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.2))],
			to: pageID,
			expectedImageRevision: page.imageRevision,
			expectedContentRevision: page.contentRevision,
			coordinator: coordinator,
			mergingInto: [context], access: try accessSnapshot(for: scan), save: { try $0.save() }
		))
		let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		fresh.persistentStoreCoordinator = coordinator
		try fresh.performAndWait {
			let storedPage = try XCTUnwrap(try fresh.existingObject(with: pageID) as? ScanCapture)
			XCTAssertEqual(storedPage.recognizedItemsArray.map(\.objectID), [itemID])
			XCTAssertEqual(storedPage.recognizedItemsArray.first?.transcript, "初始OCR")
			XCTAssertEqual(storedPage.recognizedItemsArray.first?.correctedText, "并发修订")
			XCTAssertEqual(storedPage.contentRevision, 1)
		}
	}

	@MainActor
	func testPageSaveFailureDoesNotRollbackUnrelatedEdits() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let coordinator = persistence.container.persistentStoreCoordinator
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(pageCount: 1)
		let page = scan.capturesArray[0]
		try fixture.setLines([("持久原文", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))], on: page)
		let oldID = try XCTUnwrap(page.recognizedItemsArray.first?.id)
		let unrelated = try fixture.makeScan(pageCount: 1)
		let persistedTitle = try XCTUnwrap(unrelated.title)
		unrelated.title = "仍未提交的标题"
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "test")
		let pageID = page.objectID
		let sibling = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		sibling.persistentStoreCoordinator = coordinator
		ScanPageTransaction.beforeSaveForTesting = {
			try sibling.performAndWait {
				let stored = try XCTUnwrap(try sibling.existingObject(with: pageID) as? ScanCapture)
				stored.imageData = Data([0x72])
				stored.imageRevision += 1
				stored.contentRevision += 1
				try sibling.save()
			}
		}
		defer { ScanPageTransaction.beforeSaveForTesting = nil }
		let replacement = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 32)).image { renderer in UIColor.black.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 48, height: 32)) }
		let queue = OcrQueue(container: persistence.container)
		let noSuccessNotification = expectation(description: "替换保存失败不发 OCR 完成通知")
		noSuccessNotification.isInverted = true
		let scanID = scan.objectID
		let observer = NotificationCenter.default.addObserver(forName: .scanOcrDidFinish, object: scanID, queue: .main) { _ in noSuccessNotification.fulfill() }
		defer { NotificationCenter.default.removeObserver(observer) }
		do {
			try ScanImport.replace(page, with: replacement, grant: grant, access: session)
			queue.enqueue(capture: page, access: session, grant: grant)
			XCTFail("并发真实保存冲突必须拒绝替换")
		} catch { }
		XCTAssertFalse(queue.isRunning(scan), "替换失败后调用方不得排队 OCR")
		await fulfillment(of: [noSuccessNotification], timeout: 0.1)
		XCTAssertTrue(context.hasChanges)
		XCTAssertEqual(unrelated.title, "仍未提交的标题")
		XCTAssertEqual(page.imageData, Data([0x72]), "UI context 合并了获胜的外部版本，失败事务不得覆盖它")
		XCTAssertEqual(page.recognizedItemsArray.first?.id, oldID)
		XCTAssertTrue(page.currentOCRItems.isEmpty, "外部版本已递增 imageRevision，旧 OCR 应标为过期")
		let unrelatedID = unrelated.objectID
		let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		fresh.persistentStoreCoordinator = coordinator
		try fresh.performAndWait {
			let storedPage = try XCTUnwrap(try fresh.existingObject(with: pageID) as? ScanCapture)
			let storedScan = try XCTUnwrap(try fresh.existingObject(with: unrelatedID) as? Scan)
			XCTAssertEqual(storedPage.imageData, Data([0x72]), "真实并发写入保留；失败替换不能覆盖它")
			XCTAssertEqual(storedPage.imageRevision, 1)
			XCTAssertEqual(storedPage.recognizedItemsArray.first?.id, oldID)
			XCTAssertEqual(storedPage.recognizedItemsArray.first?.transcript, "持久原文")
			XCTAssertEqual(storedScan.title, persistedTitle)
		}
	}

	@MainActor
	func testSuccessfulPageReplaceDoesNotSaveUnrelatedTitle() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(pageCount: 1)
		let page = scan.capturesArray[0]
		let unrelated = try fixture.makeScan(pageCount: 1)
		let persistedTitle = try XCTUnwrap(unrelated.title)
		try context.save()
		unrelated.title = "仅在界面未保存的标题"
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "test")
		let replacement = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 32)).image { renderer in
			UIColor.black.setFill()
			renderer.fill(CGRect(x: 0, y: 0, width: 48, height: 32))
		}

		try ScanImport.replace(page, with: replacement, grant: grant, access: session, expectedContentRevision: page.contentRevision)

		XCTAssertEqual(unrelated.title, "仅在界面未保存的标题")
		let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		fresh.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		let unrelatedID = unrelated.objectID
		let pageID = page.objectID
		try fresh.performAndWait {
			let storedUnrelated = try XCTUnwrap(try fresh.existingObject(with: unrelatedID) as? Scan)
			let storedPage = try XCTUnwrap(try fresh.existingObject(with: pageID) as? ScanCapture)
			XCTAssertEqual(storedUnrelated.title, persistedTitle, "页面事务不得顺带保存其他扫描件的未提交标题")
			XCTAssertEqual(storedPage.imageRevision, 1)
			XCTAssertEqual(storedPage.contentRevision, 1)
		}
	}

	@MainActor
	func testLateOCRCannotOverwriteReplacedPage() async throws {
		let storeURL = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-late-ocr-\(UUID().uuidString).sqlite")
		let persistence = PersistenceController(inMemory: false, storeURL: storeURL, cloudKitEnabled: false)
		defer { removeSQLiteController(persistence, at: storeURL) }
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = scan.capturesArray[0]
		try ScanTestFixture(context: context).setLines([("旧修订", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))], on: page)
		page.recognizedItemsArray[0].correctedText = "用户修订"
		try context.save()
		let pageID = page.objectID
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "test")
		let replacement = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 32)).image { renderer in UIColor.black.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 48, height: 32)) }
		try ScanImport.replace(page, with: replacement, grant: grant, access: session)

		XCTAssertThrowsError(try OcrQueue.commit(
			[ScanOCRValue(order: 0, text: "晚到结果", box: CGRect(x: 0, y: 0, width: 1, height: 1))],
			to: pageID,
			expectedImageRevision: 0,
			expectedContentRevision: 0,
			coordinator: persistence.container.persistentStoreCoordinator,
			mergingInto: [context], access: try accessSnapshot(for: scan), save: { try $0.save() }
		))
		let fresh = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		fresh.persistentStoreCoordinator = persistence.container.persistentStoreCoordinator
		try fresh.performAndWait {
			let stored = try XCTUnwrap(try fresh.existingObject(with: pageID) as? ScanCapture)
			XCTAssertEqual(stored.imageRevision, 1)
			XCTAssertEqual(stored.ocrRevision, 0)
			XCTAssertTrue(stored.currentOCRItems.isEmpty)
			XCTAssertEqual(stored.recognizedItemsArray.first?.correctedText, "用户修订")
			XCTAssertEqual(stored.recognizedItemsArray.first?.transcript, "旧修订")
		}
	}

	@MainActor
	func testPageNumbersFollowLivePositionAfterDeletingMiddlePage() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let scan = try ScanTestFixture(context: persistence.container.viewContext).makeScan(pageCount: 3)
		let pages = scan.capturesArray
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "test")

		try ScanPageEdits(access: session).trash(pages[1], grant: grant)

		XCTAssertEqual(scan.capturesArray.map(\.objectID), [pages[0].objectID, pages[2].objectID])
		XCTAssertEqual(scan.capturesArray.map(\.pageNumber), [1, 2])
		XCTAssertEqual(pages.map(\.order), [0, 1, 2])
	}

	@MainActor
	func testSequentialPageDeletesKeepLatestDeleteUndoable() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let scan = try ScanTestFixture(context: persistence.container.viewContext).makeScan(pageCount: 4)
		let pages = scan.capturesArray
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "test")
		let edits = ScanPageEdits(access: session)

		try edits.trash(pages[1], grant: grant)
		try edits.trash(pages[2], grant: grant)
		XCTAssertEqual(scan.capturesArray.map(\.objectID), [pages[0].objectID, pages[3].objectID])
		try edits.restore(pages[2], grant: grant)

		XCTAssertEqual(scan.capturesArray.map(\.objectID), [pages[0].objectID, pages[2].objectID, pages[3].objectID])
		XCTAssertEqual(scan.capturesArray.map(\.pageNumber), [1, 2, 3])
		XCTAssertNotNil(pages[1].deletedAt)
	}

	@MainActor
	func testRestoredPageReturnsToItsOldSlotAfterReorder() async throws {
		let (persistence, storeURL) = makeSQLiteController()
		defer { removeSQLiteController(persistence, at: storeURL) }
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 3)
		let pages = scan.capturesArray
		pages[0].id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")
		pages[1].id = UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")
		try context.save()
		let session = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await session.authorize(scans: [scan], reason: "test")
		let edits = ScanPageEdits(access: session)

		try edits.trash(pages[1], grant: grant)
		try edits.reorder([pages[2], pages[0]], in: scan, grant: grant)
		try edits.restore(pages[1], grant: grant)

		XCTAssertEqual(scan.capturesArray.map(\.objectID), [pages[2].objectID, pages[1].objectID, pages[0].objectID])
		XCTAssertEqual(scan.capturesArray.map(\.order), [0, 1, 2])
	}

	func testRotatedPDFPageImportsOnCanvasMatchingItsDisplayedShape() throws {
		let data = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 300, height: 400)).pdfData { renderer in
			renderer.beginPage()
			UIColor.white.setFill()
			renderer.fill(CGRect(x: 0, y: 0, width: 300, height: 400))
		}
		let source = try XCTUnwrap(PDFDocument(data: data))
		let sourcePage = try XCTUnwrap(source.page(at: 0))
		let upright = try XCTUnwrap(ScanImport.image(from: sourcePage))
		XCTAssertEqual(upright.size.width, 900, accuracy: 1)
		XCTAssertEqual(upright.size.height, 1200, accuracy: 1)
		sourcePage.rotation = 90
		let document = try XCTUnwrap(PDFDocument(data: try XCTUnwrap(source.dataRepresentation())))
		let page = try XCTUnwrap(document.page(at: 0))
		XCTAssertEqual(page.rotation, 90)

		let image = try XCTUnwrap(ScanImport.image(from: page))

		XCTAssertEqual(image.size.width, 1200, accuracy: 1)
		XCTAssertEqual(image.size.height, 900, accuracy: 1)
	}

	@MainActor
	func testPasswordProtectedPDFImportIsRejectedInsteadOfSavedAsBlankPages() async throws {
		let plain = try XCTUnwrap(PDFDocument(data: UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 300, height: 400)).pdfData { $0.beginPage() }))
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-locked-pdf-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let lockedURL = root.appendingPathComponent("locked.pdf")
		XCTAssertTrue(plain.write(to: lockedURL, withOptions: [.userPasswordOption: "user", .ownerPasswordOption: "owner"]))
		XCTAssertEqual(PDFDocument(url: lockedURL)?.isLocked, true)
		XCTAssertTrue(ScanImport.pdfImport(at: lockedURL).images.isEmpty)
		let store = ScanTaskStore(rootURL: root.appendingPathComponent("tasks", isDirectory: true))
		let task = try store.createImport(requestedSourceCount: 1)
		try store.stageData(try Data(contentsOf: lockedURL), for: task.id, selectionIndex: 0, fileExtension: "pdf", pageCount: nil)
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })

		do {
			_ = try await ScanImport.runTask(id: task.id, store: store, context: context, access: access) { _, _, _ in }
			XCTFail("A password-protected PDF must not be imported.")
		} catch ScanTaskError.lockedPDF {}

		XCTAssertEqual(try context.count(for: Scan.fetchRequest()), 0)
		XCTAssertTrue(try store.loadPending().isEmpty, "An import that only held password-protected PDFs must not stay behind as a task that can never continue.")
		XCTAssertNotNil(ScanTaskError.lockedPDF.errorDescription)
	}
}
