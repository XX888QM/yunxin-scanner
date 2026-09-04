//
//  ScanKit.swift
//  云鑫全能扫描
//

import AVFoundation
import CoreData
import CoreImage
import Foundation
import LocalAuthentication
import PDFKit
import Photos
import SwiftUI
import UniformTypeIdentifiers
import Vision
import VisionKit

enum ScanCategory: String, CaseIterable, Identifiable {
	case office
	case receipt
	case note
	case textbook
	case identity
	
	var id: String { rawValue }
	
	var title: String {
		switch self {
		case .office: return L10n.t("办公", "Office")
		case .receipt: return L10n.t("收据", "Receipt")
		case .note: return L10n.t("笔记", "Notes")
		case .textbook: return L10n.t("教材", "Textbook")
		case .identity: return L10n.t("证件", "ID")
		}
	}
	
	var systemImage: String {
		switch self {
		case .office: return "doc.viewfinder"
		case .receipt: return "doc.text"
		case .note: return "note.text"
		case .textbook: return "book"
		case .identity: return "person.text.rectangle"
		}
	}
	
	var scanActionTitle: String {
		switch self {
		case .office: return L10n.t("扫描文档", "Scan document")
		case .receipt: return L10n.t("扫描收据", "Scan receipt")
		case .note: return L10n.t("扫描笔记", "Scan notes")
		case .textbook: return L10n.t("扫描教材", "Scan textbook")
		case .identity: return L10n.t("扫描证件", "Scan ID")
		}
	}
}

enum ScanExportQuality: String, CaseIterable, Identifiable {
	case compact
	case standard
	case sharp
	
	var id: String { rawValue }
	
	var title: String {
		switch self {
		case .compact: return L10n.t("更小", "Smaller")
		case .standard: return L10n.t("标准", "Standard")
		case .sharp: return L10n.t("更清晰", "Sharper")
		}
	}
	
	var maxWidth: CGFloat {
		switch self {
		case .compact: return 1600
		case .standard: return 2400
		case .sharp: return 3200
		}
	}
	
	var jpegQuality: CGFloat {
		switch self {
		case .compact: return 0.55
		case .standard: return 0.75
		case .sharp: return 0.9
		}
	}
}

enum ScanExportFilter: String, CaseIterable, Identifiable {
	case color
	case gray
	case mono
	
	var id: String { rawValue }
	
	var title: String {
		switch self {
		case .color: return L10n.t("彩色", "Color")
		case .gray: return L10n.t("灰度", "Grayscale")
		case .mono: return L10n.t("黑白", "Black & White")
		}
	}
}

enum ScanExportPaper: String, CaseIterable, Identifiable {
	case original
	case a4
	
	var id: String { rawValue }
	
	var title: String {
		switch self {
		case .original: return L10n.t("原图尺寸", "Original size")
		case .a4: return "A4"
		}
	}
}

struct ScanExportOptions {
	var quality: ScanExportQuality = .standard
	var filter: ScanExportFilter = .color
	var paper: ScanExportPaper = .original
	var searchable: Bool = true
	var watermark: String? = nil
	var redactDigits: Bool = false
}

enum ScanUserError: Identifiable {
	case cameraDenied
	case cameraFailed(String)
	case saveFailed
	case importFailed
	case emptyResult
	case unlockFailed
	case photosDenied
	case biometryUnavailable
	case partialImport(Int)
	
	var id: String { title }
	
	var title: String {
		switch self {
		case .cameraDenied: return L10n.t("需要相机权限", "Camera access needed")
		case .cameraFailed: return L10n.t("扫描失败", "Scan failed")
		case .saveFailed: return L10n.t("保存失败", "Couldn’t save")
		case .importFailed: return L10n.t("导入失败", "Import failed")
		case .emptyResult: return L10n.t("没有可用的页面", "No pages to save")
		case .unlockFailed: return L10n.t("未能解锁", "Couldn’t unlock")
		case .photosDenied: return L10n.t("需要相册权限", "Photos access needed")
		case .biometryUnavailable: return L10n.t("请先设置锁屏密码", "Set a passcode first")
		case .partialImport: return L10n.t("部分内容没能导入", "Some items didn’t import")
		}
	}
	
	var message: String {
		switch self {
		case .cameraDenied:
			return L10n.t("请在设置里打开相机权限，才能扫描。", "Turn on Camera access in Settings to scan.")
		case .cameraFailed:
			return L10n.t(
				"这次扫描没能完成。退出相机重新进入再试一次；如果还是不行，请重启 App。",
				"This scan didn’t finish. Reopen the camera and try again, or restart the app if it keeps failing."
			)
		case .saveFailed:
			return L10n.t("文件没能写进资料库，请再试一次。", "The scan couldn’t be saved. Try again.")
		case .importFailed:
			return L10n.t("选中的照片或 PDF 无法打开。", "The selected photo or PDF couldn’t be opened.")
		case .emptyResult:
			return L10n.t("这次没有生成页面。", "Nothing was captured this time.")
		case .unlockFailed:
			return L10n.t("验证没有通过，这份扫描件保持锁定。", "Authentication failed, so this scan stays locked.")
		case .photosDenied:
			return L10n.t("请在设置里允许添加照片，才能保存到相册。", "Allow adding photos in Settings to save to your album.")
		case .biometryUnavailable:
			return L10n.t(
				"这台设备还没有设置锁屏密码或面容，无法为扫描件加锁。请先在系统「设置 — 面容与密码」里设置。",
				"This device has no passcode or biometrics set up, so scans can’t be locked. Set one up in Settings first."
			)
		case .partialImport(let count):
			return L10n.t(
				"有 \(count) 张没能导入，可能还没从 iCloud 下载完，或格式不支持。其余已经导入。",
				"\(count) item(s) couldn’t be imported — they may still be downloading from iCloud or use an unsupported format. The rest were imported."
			)
		}
	}
	
	var showsSettings: Bool {
		switch self {
		case .cameraDenied, .photosDenied, .biometryUnavailable: return true
		default: return false
		}
	}
}

/// 列表和详情页统一的时间写法：年月日 + 时分，不显示秒。
/// 之前用的是相对时间（「11分钟35秒」），秒数一直在跳，看着像在读秒。
enum ScanDateFormat {
	private static var cache: (chinese: Bool, formatter: DateFormatter)?
	
	static func label(_ date: Date) -> String {
		let chinese = SettingsStore.shared.usesChinese
		if let cache, cache.chinese == chinese {
			return cache.formatter.string(from: date)
		}
		let formatter = DateFormatter()
		formatter.locale = Locale(identifier: chinese ? "zh_Hans_CN" : "en_US")
		formatter.setLocalizedDateFormatFromTemplate("yMMMdjm")
		cache = (chinese, formatter)
		return formatter.string(from: date)
	}
}

enum ScanSave {
	@discardableResult
	static func context(_ context: NSManagedObjectContext) -> Bool {
		guard context.hasChanges else { return true }
		do {
			try context.save()
			return true
		} catch {
			print("ScanSave failed: \(error)")
			AppState.shared.presentError(.saveFailed)
			return false
		}
	}
}

/// 面容/密码验证期间的会话状态。系统验证框会把 App 打成 inactive，
/// 若把这次 inactive 当成「离开 App」再上锁，就会循环弹验证。
enum ScanLockGate {
	private static var authenticating = false
	private static var didAutoPromptThisLock = false
	private static var ignoreSceneLockUntil: Date?
	
	static var isAuthenticating: Bool { authenticating }
	
	static var shouldIgnoreSceneLock: Bool {
		if authenticating { return true }
		if let until = ignoreSceneLockUntil, Date() < until { return true }
		return false
	}
	
	/// 开始一次系统验证。自动弹出时，同一次上锁只允许一次，避免取消后立刻再弹。
	static func beginUnlock(automatic: Bool) -> Bool {
		if automatic, didAutoPromptThisLock { return false }
		guard !authenticating else { return false }
		if automatic { didAutoPromptThisLock = true }
		authenticating = true
		return true
	}
	
	static func finishUnlock(success: Bool) {
		authenticating = false
		if success {
			// 验证框收起时 App 仍会短暂 inactive，这段时间不能重新上锁。
			ignoreSceneLockUntil = Date().addingTimeInterval(1.2)
		}
	}
	
	/// 用户真正离开 App 后调用，下次回前台才能再自动弹一次。
	static func markLocked() {
		didAutoPromptThisLock = false
	}
	
	#if DEBUG
	static func resetForTests() {
		authenticating = false
		didAutoPromptThisLock = false
		ignoreSceneLockUntil = nil
	}
	#endif
}

enum ScanAuth {
	/// 设备没设锁屏密码时无法验证。此时必须拒绝，否则「锁定」形同虚设。
	static var isAvailable: Bool {
		#if WIDGET
		return false
		#else
		return LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
		#endif
	}
	
	static var shouldIgnoreSceneLock: Bool { ScanLockGate.shouldIgnoreSceneLock }
	
	static func markLocked() {
		ScanLockGate.markLocked()
	}
	
	static func unlock(reason: String, completion: @escaping (Bool) -> Void) {
		unlock(reason: reason, automatic: false, completion: completion)
	}
	
	static func unlock(reason: String, automatic: Bool, completion: @escaping (Bool) -> Void) {
		#if WIDGET
		completion(false)
		#else
		guard ScanLockGate.beginUnlock(automatic: automatic) else { return }
		let context = LAContext()
		guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
			ScanLockGate.finishUnlock(success: false)
			DispatchQueue.main.async { completion(false) }
			return
		}
		context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
			DispatchQueue.main.async {
				ScanLockGate.finishUnlock(success: success)
				completion(success)
			}
		}
		#endif
	}
	
	static var unlockButtonTitle: String {
		#if WIDGET
		return L10n.t("解锁", "Unlock")
		#else
		let context = LAContext()
		_ = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
		switch context.biometryType {
		case .faceID:
			return L10n.t("使用面容解锁", "Unlock with Face ID")
		case .touchID:
			return L10n.t("使用指纹解锁", "Unlock with Touch ID")
		default:
			return L10n.t("使用密码解锁", "Unlock with Passcode")
		}
		#endif
	}
	
	static var unlockSystemImage: String {
		#if WIDGET
		return "lock.fill"
		#else
		let context = LAContext()
		_ = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
		switch context.biometryType {
		case .faceID: return "faceid"
		case .touchID: return "touchid"
		default: return "lock.fill"
		}
		#endif
	}
	
	static func openSettings() {
		#if !WIDGET
		if let url = URL(string: UIApplication.openSettingsURLString) {
			UIApplication.shared.open(url)
		}
		#endif
	}
}

final class OcrQueue: ObservableObject {
	static let shared = OcrQueue()
	
	@Published var progress: [NSManagedObjectID: Double] = [:]
	
	func isRunning(_ scan: Scan) -> Bool {
		progress[scan.objectID] != nil
	}
	
	func fraction(for scan: Scan) -> Double {
		progress[scan.objectID] ?? 0
	}
	
	func enqueue(_ scan: Scan, setTitleFromFirstPage: Bool = false) {
		let objectID = scan.objectID
		let run: () -> Void = {
			guard self.progress[objectID] == nil else { return }
			self.progress[objectID] = 0.02
			let background = PersistenceController.shared.container.newBackgroundContext()
			background.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
			background.perform {
				guard let local = try? background.existingObject(with: objectID) as? Scan else {
					DispatchQueue.main.async { self.progress[objectID] = nil }
					return
				}
				let pages = local.capturesArray
				let total = max(pages.count, 1)
				for (index, capture) in pages.enumerated() {
					autoreleasepool {
						if capture.recognizedItemsArray.isEmpty {
							Self.recognize(capture: capture, setScanTitle: setTitleFromFirstPage && index == 0)
						}
						// 每页存一次，中途被系统回收也不会把已识别的几十页全丢掉。
						ScanSave.context(background)
						// 放掉这一页的大图，几十页时否则会把 imageData 全堆在内存里。
						background.refresh(capture, mergeChanges: false)
					}
					DispatchQueue.main.async {
						self.progress[objectID] = Double(index + 1) / Double(total)
					}
				}
				if local.scanCategory == .receipt {
					ReceiptParser.apply(to: local)
				}
				ScanSave.context(background)
				DispatchQueue.main.async {
					self.progress[objectID] = nil
					NotificationCenter.default.post(name: .scanOcrDidFinish, object: objectID)
				}
			}
		}
		if Thread.isMainThread {
			run()
		} else {
			DispatchQueue.main.async(execute: run)
		}
	}
	
	func enqueue(capture: ScanCapture) {
		guard let scan = capture.parent else { return }
		let captureID = capture.objectID
		let scanID = scan.objectID
		DispatchQueue.main.async { self.progress[scanID] = 0.15 }
		let background = PersistenceController.shared.container.newBackgroundContext()
		background.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
		background.perform {
			if let local = try? background.existingObject(with: captureID) as? ScanCapture {
				Self.clearItems(on: local)
				Self.recognize(capture: local, setScanTitle: false)
				if let parent = local.parent, parent.scanCategory == .receipt {
					ReceiptParser.apply(to: parent)
				}
				ScanSave.context(background)
			}
			DispatchQueue.main.async {
				self.progress[scanID] = nil
				NotificationCenter.default.post(name: .scanOcrDidFinish, object: scanID)
			}
		}
	}
	
	private static func clearItems(on capture: ScanCapture) {
		guard let context = capture.managedObjectContext else { return }
		for item in capture.recognizedItemsArray {
			context.delete(item)
		}
	}
	
	static func recognize(capture: ScanCapture, setScanTitle: Bool) {
		guard let image = capture.image, let cgImage = image.cgImage else { return }
		let request = VNRecognizeTextRequest()
		request.recognitionLevel = .accurate
		request.usesLanguageCorrection = true
		request.automaticallyDetectsLanguage = true
		if #available(iOS 16.0, *) {
			request.revision = VNRecognizeTextRequestRevision3
		}
		let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
		try? handler.perform([request])
		let observations = request.results ?? []
		guard let context = capture.managedObjectContext else { return }
		for (index, observation) in observations.enumerated() {
			guard let text = observation.topCandidates(1).first?.string, !text.isEmpty else { continue }
			let item = ScanRecognizedItem(context: context)
			item.id = UUID()
			item.timestamp = Date()
			item.order = Int32(index)
			item.transcript = text
			// 记下这行字在页面上的位置（左下原点、0~1 归一化），
			// 导出可搜索 PDF 和证件涂黑都要靠它。
			let box = observation.boundingBox
			item.boxX = box.origin.x
			item.boxY = box.origin.y
			item.boxWidth = box.width
			item.boxHeight = box.height
			capture.addToRecognizedItems(item)
		}
		if setScanTitle, let scan = capture.parent {
			if let title = capture.recognizedItemsArray.first?.transcript?.whitespaceCondensed().truncate(to: 50), !title.isEmpty {
				scan.title = title
			}
		}
	}
}

extension Notification.Name {
	static let scanOcrDidFinish = Notification.Name("scanOcrDidFinish")
}

enum ReceiptParser {
	static func apply(to scan: Scan) {
		let lines = scan.capturesArray.flatMap { $0.recognizedItemsArray.compactMap(\.transcript) }
		let joined = lines.joined(separator: "\n")
		if let amount = firstAmount(in: joined) {
			scan.amountText = amount
		}
		if let date = firstDate(in: joined) {
			scan.receiptDate = date
		}
		if scan.merchant == nil || scan.merchant?.isEmpty == true {
			scan.merchant = firstMerchant(in: lines)
		}
	}
	
	static func suggestedTitle(for scan: Scan) -> String {
		let merchant = scan.merchant?.trimmingCharacters(in: .whitespacesAndNewlines)
		let amount = scan.amountText
		let date = (scan.receiptDate ?? scan.timestamp ?? Date()).formatted(date: .abbreviated, time: .omitted)
		if let merchant, !merchant.isEmpty, let amount {
			return "\(merchant) \(amount) \(date)"
		}
		if let merchant, !merchant.isEmpty {
			return "\(merchant) \(date)"
		}
		return L10n.t("收据 \(date)", "Receipt \(date)")
	}
	
	/// 取金额时优先找「合计 / 应付 / Total」这类关键行；
	/// 之前的写法会把「合计 1234.56」里的 1234 截断成 234.56。
	private static func firstAmount(in text: String) -> String? {
		let pattern = #"(?:¥|￥|\$|€|£)?\s?\d{1,3}(?:,\d{3})+(?:\.\d{1,2})?|(?:¥|￥|\$|€|£)?\s?\d+(?:\.\d{1,2})"#
		let keywords = ["合计", "总计", "应付", "实付", "金额", "total", "amount", "due"]
		let lines = text.components(separatedBy: .newlines)
		let preferred = lines.filter { line in
			keywords.contains { line.localizedCaseInsensitiveContains($0) }
		}
		for line in preferred + lines {
			guard let match = line.range(of: pattern, options: .regularExpression) else { continue }
			return String(line[match]).replacingOccurrences(of: " ", with: "")
		}
		return nil
	}
	
	private static func firstDate(in text: String) -> Date? {
		// 先认「2026年8月15日」「2026-08-15」这类中文/数字写法，NSDataDetector 对中文年月日不稳。
		let pattern = #"(\d{4})\s*[年\-/\.]\s*(\d{1,2})\s*[月\-/\.]\s*(\d{1,2})"#
		if let match = text.range(of: pattern, options: .regularExpression) {
			let numbers = String(text[match])
				.components(separatedBy: CharacterSet.decimalDigits.inverted)
				.compactMap(Int.init)
			if numbers.count >= 3 {
				var components = DateComponents()
				components.year = numbers[0]
				components.month = numbers[1]
				components.day = numbers[2]
				if let date = Calendar.current.date(from: components) { return date }
			}
		}
		guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue) else { return nil }
		let range = NSRange(text.startIndex..<text.endIndex, in: text)
		return detector.firstMatch(in: text, options: [], range: range)?.date
	}
	
	private static func firstMerchant(in lines: [String]) -> String? {
		let ignored = [
			"total", "合计", "总计", "小计", "应付", "实付", "金额",
			"收据", "发票", "订单", "单号", "日期", "时间",
			"thank", "谢谢", "欢迎光临", "欢迎", "welcome", "receipt", "invoice"
		]
		for line in lines {
			let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
			guard trimmed.count >= 2, trimmed.count <= 24 else { continue }
			if trimmed.rangeOfCharacter(from: .decimalDigits) != nil { continue }
			if ignored.contains(where: { trimmed.localizedCaseInsensitiveContains($0) }) { continue }
			return trimmed
		}
		// 宁可留空让用户自己填，也不要把「欢迎光临」当成商家名写进文件名。
		return nil
	}
}

enum ScanImport {
	static func images(_ images: [UIImage], category: ScanCategory = .office) -> Scan? {
		guard !images.isEmpty else {
			AppState.shared.presentError(.emptyResult)
			return nil
		}
		let context = PersistenceController.shared.container.viewContext
		let scan = Scan(context: context)
		scan.createDefaults()
		scan.scanCategory = category
		for (index, image) in images.enumerated() {
			append(image, to: scan, order: Int32(index))
		}
		guard ScanSave.context(context) else { return nil }
		OcrQueue.shared.enqueue(scan, setTitleFromFirstPage: true)
		return scan
	}
	
	static func pdf(at url: URL) -> Scan? {
		guard url.startAccessingSecurityScopedResource() else {
			return images(pdfImages(at: url))
		}
		defer { url.stopAccessingSecurityScopedResource() }
		return images(pdfImages(at: url))
	}
	
	static func append(_ image: UIImage, to scan: Scan, order: Int32? = nil) {
		guard let context = scan.managedObjectContext else { return }
		let capture = ScanCapture(context: context)
		capture.id = UUID()
		capture.timestamp = Date()
		capture.order = order ?? Int32(scan.capturesArray.count)
		capture.createImage(fullSizedImage: image)
		capture.createThumbnail(fullSizedImage: image)
		scan.addToCaptures(capture)
		scan.lastUpdate = Date()
	}
	
	static func replace(_ capture: ScanCapture, with image: UIImage) {
		capture.createImage(fullSizedImage: image)
		capture.createThumbnail(fullSizedImage: image)
		capture.timestamp = Date()
		if let context = capture.managedObjectContext {
			for item in capture.recognizedItemsArray {
				context.delete(item)
			}
		}
		capture.parent?.lastUpdate = Date()
	}
	
	static let pdfPageLimit = 40
	
	static func pdfImages(at url: URL) -> [UIImage] {
		pdfImport(at: url).images
	}
	
	static func pdfImport(at url: URL, maxPages: Int = pdfPageLimit) -> (images: [UIImage], droppedPages: Int) {
		guard let document = PDFDocument(url: url) else { return ([], 0) }
		let limit = min(document.pageCount, maxPages)
		var images: [UIImage] = []
		for index in 0..<limit {
			if let page = document.page(at: index), let image = image(from: page) {
				images.append(image)
			}
		}
		return (images, max(0, document.pageCount - limit))
	}

	static func files(
		_ urls: [URL],
		in context: NSManagedObjectContext,
		maxPDFPages: Int = pdfPageLimit
	) -> (scanID: NSManagedObjectID?, importedPages: Int, droppedItems: Int) {
		var scanID: NSManagedObjectID?
		var importedPages = 0
		var droppedItems = 0
		context.performAndWait {
			let scan = Scan(context: context)
			scan.createDefaults()
			scan.scanCategory = .office
			for url in urls {
				if url.pathExtension.lowercased() == "pdf" {
					guard let document = PDFDocument(url: url) else {
						droppedItems += 1
						continue
					}
					let limit = min(document.pageCount, maxPDFPages)
					for index in 0..<limit {
						let imported = autoreleasepool { () -> Bool in
							guard let page = document.page(at: index), let pageImage = image(from: page) else { return false }
							append(pageImage, to: scan, order: Int32(importedPages))
							return true
						}
						if imported { importedPages += 1 } else { droppedItems += 1 }
					}
					droppedItems += max(0, document.pageCount - limit)
					if document.pageCount == 0 { droppedItems += 1 }
				} else {
					let imported = autoreleasepool { () -> Bool in
						guard let data = try? Data(contentsOf: url), let fileImage = UIImage(data: data) else { return false }
						append(fileImage, to: scan, order: Int32(importedPages))
						return true
					}
					if imported { importedPages += 1 } else { droppedItems += 1 }
				}
			}
			guard importedPages > 0, ScanSave.context(context) else {
				context.rollback()
				return
			}
			scanID = scan.objectID
		}
		return (scanID, importedPages, droppedItems)
	}

	private static func image(from page: PDFPage) -> UIImage? {
		let bounds = page.bounds(for: .mediaBox)
		guard bounds.width > 1, bounds.height > 1 else { return nil }
		let maxSide: CGFloat = 2400
		let scale = min(maxSide / max(bounds.width, bounds.height), 3)
		let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
		let renderer = UIGraphicsImageRenderer(size: size)
		return renderer.image { ctx in
			UIColor.white.set()
			ctx.fill(CGRect(origin: .zero, size: size))
			ctx.cgContext.translateBy(x: 0, y: size.height)
			ctx.cgContext.scaleBy(x: scale, y: -scale)
			page.draw(with: .mediaBox, to: ctx.cgContext)
		}
	}
}

enum ScanFolderStore {
	static func bookmarkData() -> Data? {
		UserDefaults.standard.data(forKey: "exportFolderBookmark")
	}
	
	static func saveBookmark(from url: URL) {
		let accessed = url.startAccessingSecurityScopedResource()
		defer { if accessed { url.stopAccessingSecurityScopedResource() } }
		if let data = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
			UserDefaults.standard.set(data, forKey: "exportFolderBookmark")
		}
	}
	
	static func resolvedURL() -> URL? {
		guard let data = bookmarkData() else { return nil }
		var stale = false
		guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
			return nil
		}
		if stale {
			let accessed = url.startAccessingSecurityScopedResource()
			defer { if accessed { url.stopAccessingSecurityScopedResource() } }
			if let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
				UserDefaults.standard.set(fresh, forKey: "exportFolderBookmark")
			}
		}
		return url
	}
	
	static func save(_ fileURL: URL) -> Bool {
		guard let folder = resolvedURL() else { return false }
		guard folder.startAccessingSecurityScopedResource() else { return false }
		defer { folder.stopAccessingSecurityScopedResource() }
		let destination = folder.appendingPathComponent(fileURL.lastPathComponent)
		do {
			try replaceCopy(fileURL, at: destination)
			return true
		} catch {
			print("Folder save failed: \(error)")
			return false
		}
	}

	static func replaceCopy(_ source: URL, at destination: URL, fileManager: FileManager = .default) throws {
		let staging = destination.deletingLastPathComponent()
			.appendingPathComponent(".\(UUID().uuidString)-\(destination.lastPathComponent).tmp")
		do {
			try fileManager.copyItem(at: source, to: staging)
			if fileManager.fileExists(atPath: destination.path) {
				_ = try fileManager.replaceItemAt(destination, withItemAt: staging)
			} else {
				try fileManager.moveItem(at: staging, to: destination)
			}
		} catch {
			try? fileManager.removeItem(at: staging)
			throw error
		}
	}
}

enum ScanPhotoLibrary {
	static func save(_ images: [UIImage], completion: @escaping (Bool) -> Void) {
		#if WIDGET
		completion(false)
		#else
		guard !images.isEmpty else {
			completion(false)
			return
		}
		let write = {
			PHPhotoLibrary.shared().performChanges({
				for image in images {
					PHAssetChangeRequest.creationRequestForAsset(from: image)
				}
			}) { ok, _ in
				DispatchQueue.main.async { completion(ok) }
			}
		}
		switch PHPhotoLibrary.authorizationStatus(for: .addOnly) {
		case .authorized, .limited:
			write()
		case .notDetermined:
			PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
				DispatchQueue.main.async {
					if status == .authorized || status == .limited {
						write()
					} else {
						AppState.shared.presentError(.photosDenied)
						completion(false)
					}
				}
			}
		default:
			AppState.shared.presentError(.photosDenied)
			completion(false)
		}
		#endif
	}
}

enum ScanCameraIntent {
	case create(ScanCategory)
	case append(Scan)
	case replace(ScanCapture)
}

final class CameraScanViewModel: NSObject, ObservableObject, VNDocumentCameraViewControllerDelegate {
	static let shared = CameraScanViewModel()
	
	private var intent: ScanCameraIntent = .create(.office)
	private var isPresenting = false
	
	func present(_ intent: ScanCameraIntent) {
		guard !isPresenting else { return }
		isPresenting = true
		self.intent = intent
		#if !WIDGET
		switch AVCaptureDevice.authorizationStatus(for: .video) {
		case .denied, .restricted:
			isPresenting = false
			AppState.shared.presentError(.cameraDenied)
			AppState.shared.finishScanning(open: nil)
		case .notDetermined:
			AVCaptureDevice.requestAccess(for: .video) { granted in
				DispatchQueue.main.async {
					if granted {
						self.showCamera()
					} else {
						self.isPresenting = false
						AppState.shared.presentError(.cameraDenied)
						AppState.shared.finishScanning(open: nil)
					}
				}
			}
		default:
			showCamera()
		}
		#endif
	}
	
	func cancelPresentation() {
		isPresenting = false
		AppState.shared.finishScanning(open: nil)
	}
	
	private func showCamera() {
		#if !WIDGET
		let controller = VNDocumentCameraViewController()
		controller.delegate = self
		if SharePresenter.present(controller) { return }
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
			if SharePresenter.present(controller) { return }
			self.isPresenting = false
			AppState.shared.presentError(.cameraFailed(L10n.t("没能打开相机，请再试一次。", "The camera couldn’t open. Try again.")))
			AppState.shared.finishScanning(open: nil)
		}
		#endif
	}
	
	func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
		controller.dismiss(animated: true) {
			self.isPresenting = false
			if case .create = self.intent {
				AppState.shared.finishScanning(open: nil)
			}
		}
	}
	
	func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) {
		controller.dismiss(animated: true) {
			self.isPresenting = false
			AppState.shared.presentError(.cameraFailed(error.localizedDescription))
			if case .create = self.intent {
				AppState.shared.finishScanning(open: nil)
			}
		}
	}
	
	func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
		let context = PersistenceController.shared.container.viewContext
		var opened: Scan?
		switch intent {
		case .create(let category):
			let object = Scan(context: context)
			object.createDefaults()
			object.scanCategory = category
			for index in 0..<scan.pageCount {
				ScanImport.append(scan.imageOfPage(at: index), to: object, order: Int32(index))
			}
			opened = object
			if ScanSave.context(context) {
				OcrQueue.shared.enqueue(object, setTitleFromFirstPage: true)
			} else {
				opened = nil
			}
		case .append(let existing):
			let start = Int32(existing.capturesArray.count)
			for index in 0..<scan.pageCount {
				ScanImport.append(scan.imageOfPage(at: index), to: existing, order: start + Int32(index))
			}
			opened = existing
			if ScanSave.context(context) {
				OcrQueue.shared.enqueue(existing)
			}
		case .replace(let capture):
			if scan.pageCount > 0 {
				ScanImport.replace(capture, with: scan.imageOfPage(at: 0))
				if ScanSave.context(context) {
					OcrQueue.shared.enqueue(capture: capture)
				}
			}
			opened = capture.parent
		}
		controller.dismiss(animated: true) {
			self.isPresenting = false
			if case .create = self.intent {
				AppState.shared.finishScanning(open: opened)
			} else if AppState.shared.openScan != nil, let opened {
				// 详情页是 push 出来的时候不要动 openScan，
				// 否则根视图会再叠一层同一份文档，用户得按两次返回。
				AppState.shared.openScan = opened
			}
			AppState.shared.requestReviewIfNecessary()
		}
	}
}

enum ScanImageFX {
	static func apply(_ image: UIImage, filter: ScanExportFilter, maxWidth: CGFloat, quality: CGFloat, watermark: String?, redactDigits: Bool, boxes: [ScanRecognizedItem]) -> UIImage {
		var output = image.resizeToWidth(min(image.size.width, maxWidth))
		if redactDigits {
			output = redact(output, items: boxes)
		}
		output = colorize(output, filter: filter)
		if let watermark, !watermark.isEmpty {
			output = stamp(output, text: watermark)
		}
		if let data = output.jpegData(compressionQuality: quality), let compressed = UIImage(data: data) {
			return compressed
		}
		return output
	}
	
	private static func colorize(_ image: UIImage, filter: ScanExportFilter) -> UIImage {
		guard filter != .color, let ciImage = CIImage(image: image) else { return image }
		let context = CIContext(options: nil)
		var current = ciImage
		if let gray = CIFilter(name: "CIPhotoEffectMono") {
			gray.setValue(current, forKey: kCIInputImageKey)
			current = gray.outputImage ?? current
		}
		if filter == .mono, let mono = CIFilter(name: "CIColorControls") {
			mono.setValue(current, forKey: kCIInputImageKey)
			mono.setValue(0.0, forKey: kCIInputSaturationKey)
			mono.setValue(1.15, forKey: kCIInputContrastKey)
			current = mono.outputImage ?? current
		}
		guard let cgImage = context.createCGImage(current, from: current.extent) else { return image }
		return UIImage(cgImage: cgImage, scale: image.scale, orientation: image.imageOrientation)
	}
	
	/// 整版斜向平铺水印。
	/// 之前是在正中画一行，正好压在证件信息上，既挡内容又像是显示出错；
	/// 平铺也更接近证件复印件的通行做法，别人不容易裁掉。
	private static func stamp(_ image: UIImage, text: String) -> UIImage {
		let content = text.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !content.isEmpty else { return image }
		
		let size = image.size
		let renderer = UIGraphicsImageRenderer(size: size)
		return renderer.image { ctx in
			image.draw(in: CGRect(origin: .zero, size: size))
			
			let fontSize = max(12, min(size.width, size.height) / 18)
			let attributes: [NSAttributedString.Key: Any] = [
				.font: UIFont.systemFont(ofSize: fontSize, weight: .semibold),
				.foregroundColor: UIColor(red: 0.16, green: 0.34, blue: 0.52, alpha: 0.20)
			]
			let textSize = (content as NSString).size(withAttributes: attributes)
			
			let cg = ctx.cgContext
			cg.saveGState()
			cg.translateBy(x: size.width / 2, y: size.height / 2)
			cg.rotate(by: -.pi / 6)
			cg.translateBy(x: -size.width / 2, y: -size.height / 2)
			
			let stepX = textSize.width + fontSize * 2.0
			let stepY = textSize.height + fontSize * 2.4
			// 旋转后四角会露白，绘制范围要比画布大一圈。
			let overscan = max(size.width, size.height) * 0.7
			var y = -overscan
			while y < size.height + overscan {
				var x = -overscan
				while x < size.width + overscan {
					(content as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: attributes)
					x += stepX
				}
				y += stepY
			}
			cg.restoreGState()
		}
	}
	
	/// 判断一行文字是否像证件号 / 银行卡号：去掉空格和连字符后是不是一长串数字。
	static func looksLikeSensitiveNumber(_ text: String) -> Bool {
		let compact = text.filter { !$0.isWhitespace && $0 != "-" }
		guard compact.count >= 12 else { return false }
		let digits = compact.filter(\.isNumber).count
		// 身份证末位可能是 X，允许极少量非数字字符。
		return digits >= 12 && Double(digits) / Double(compact.count) >= 0.9
	}
	
	/// 按识别到的真实位置涂黑，而不是在固定高度画一条黑条。
	/// 没有位置信息时宁可不画，也不能让用户以为已经遮住了。
	private static func redact(_ image: UIImage, items: [ScanRecognizedItem]) -> UIImage {
		let targets = items.filter { item in
			guard let text = item.transcript, looksLikeSensitiveNumber(text) else { return false }
			return item.boxWidth > 0 && item.boxHeight > 0
		}
		guard !targets.isEmpty else { return image }
		let size = image.size
		let renderer = UIGraphicsImageRenderer(size: size)
		return renderer.image { ctx in
			image.draw(in: CGRect(origin: .zero, size: size))
			UIColor.black.setFill()
			for item in targets {
				// Vision 是左下原点，绘制上下文是左上原点，翻一下；四周留一点余量。
				let padX = item.boxWidth * size.width * 0.04
				let padY = item.boxHeight * size.height * 0.18
				let rect = CGRect(
					x: item.boxX * size.width - padX,
					y: (1 - item.boxY - item.boxHeight) * size.height - padY,
					width: item.boxWidth * size.width + padX * 2,
					height: item.boxHeight * size.height + padY * 2
				)
				ctx.fill(rect.intersection(CGRect(origin: .zero, size: size)))
			}
		}
	}
	
	static func composeIdentity(front: UIImage, back: UIImage) -> UIImage {
		let width = max(front.size.width, back.size.width)
		let gap: CGFloat = 24
		let height = front.size.height + back.size.height + gap
		let size = CGSize(width: width, height: height)
		let renderer = UIGraphicsImageRenderer(size: size)
		let composed = renderer.image { _ in
			UIColor.white.setFill()
			UIRectFill(CGRect(origin: .zero, size: size))
			front.draw(in: CGRect(x: (width - front.size.width) / 2, y: 0, width: front.size.width, height: front.size.height))
			back.draw(in: CGRect(x: (width - back.size.width) / 2, y: front.size.height + gap, width: back.size.width, height: back.size.height))
		}
		// 只拼接正反面。水印和涂黑都留到导出，避免合成后再导出叠两层水印。
		return apply(composed, filter: .color, maxWidth: 2400, quality: 0.8, watermark: nil, redactDigits: false, boxes: [])
	}
}

enum ScanPrinter {
	static func print(images: [UIImage]) {
		#if !WIDGET
		let controller = UIPrintInteractionController.shared
		let info = UIPrintInfo.printInfo()
		info.outputType = .general
		info.jobName = AppBrand.displayName
		controller.printInfo = info
		controller.printingItems = images
		controller.present(animated: true)
		#endif
	}
}
