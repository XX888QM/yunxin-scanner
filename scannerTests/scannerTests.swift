//
//  scannerTests.swift
//  scannerTests
//

import CoreData
import PDFKit
import SwiftUI
import XCTest
@testable import scanner

final class scannerTests: XCTestCase {
	
	var persistence: PersistenceController!
	var context: NSManagedObjectContext!
	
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
		let scan = Scan(context: context)
		scan.createDefaults()
		scan.scanCategory = category
		scan.title = "测试扫描件"
		
		let capture = ScanCapture(context: context)
		capture.id = UUID()
		capture.timestamp = Date()
		capture.order = 0
		let image = pageImage()
		capture.createImage(fullSizedImage: image)
		capture.createThumbnail(fullSizedImage: image)
		
		for (index, line) in lines.enumerated() {
			let item = ScanRecognizedItem(context: context)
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
		XCTAssertTrue(scan.containsText("测试扫描件"), "标题仍应能搜到")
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
		XCTAssertEqual(scan.resolvedWatermark, L10n.t("仅用于办理业务", "For official use only"))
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
	}

	func testFileImportStreamsPdfPagesIntoCoreData() throws {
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
		let importContext = persistence.container.newBackgroundContext()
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
		let extra = ScanCapture(context: context)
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
		let extra = ScanCapture(context: context)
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
		let page = ScanCapture(context: context)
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
		let stamped = ScanImageFX.apply(
			blank, filter: .color, maxWidth: 900, quality: 0.9,
			watermark: "仅用于办理业务", redactDigits: false, boxes: []
		)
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
