//
//  DataExtensions.swift
//  云鑫全能扫描
//
//  Created by Slaven Radic on 2024-09-01.
//

import Foundation
import CoreData
import UIKit
import PDFKit

extension Scan {
	
	public func createDefaults() {
		id = UUID()
		timestamp = Date()
		title = L10n.t("扫描于 ", "Scanned ") + ScanDateFormat.label(timestamp ?? Date())
		categoryRaw = ScanCategory.office.rawValue
		locked = false
	}
	
	var scanCategory: ScanCategory {
		get { ScanCategory(rawValue: categoryRaw ?? "") ?? .office }
		set { categoryRaw = newValue.rawValue }
	}
	
	var isTrashed: Bool { deletedAt != nil }
	
	/// 证件类界面会预填水印，但用户没改过时 watermarkText 仍是空的；导出必须用同一句默认文案。
	var resolvedWatermark: String? {
		if scanCategory == .identity {
			let text = watermarkText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
			return text.isEmpty ? L10n.t("仅用于办理业务", "For official use only") : text
		}
		let text = watermarkText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
		return text.isEmpty ? nil : text
	}
	
	func moveToTrash() {
		deletedAt = Date()
		lastUpdate = Date()
	}
	
	func restoreFromTrash() {
		deletedAt = nil
		lastUpdate = Date()
	}
	
	func destroyPermanently() {
		managedObjectContext?.delete(self)
	}
	
	func searchHit(for query: String) -> String? {
		let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !needle.isEmpty else { return nil }
		if title?.localizedCaseInsensitiveContains(needle) == true {
			return L10n.t("标题匹配", "Title match")
		}
		// 加锁后不能把识别文字当搜索入口，否则等于没锁。
		guard !locked else { return nil }
		for (index, capture) in capturesArray.enumerated() {
			for item in capture.recognizedItemsArray {
				if let text = item.transcript, text.localizedCaseInsensitiveContains(needle) {
					let snippet = text.trimmingCharacters(in: .whitespacesAndNewlines)
					return L10n.t("第 \(index + 1) 页 · \(snippet)", "Page \(index + 1) · \(snippet)")
				}
			}
		}
		return nil
	}
	
	public var capturesArray: [ScanCapture] {
	  let set = captures as? Set<ScanCapture> ?? []
	  return set.sorted {
		$0.order < $1.order
	  }
	}
	
	public var reversedCaptures: [ScanCapture] {
		(captures?.allObjects as? [ScanCapture] ?? [])
			.sorted(by: { $0.order > $1.order })
	}
	
	public var totalRecognizedItems: Int {
		var result = 0
		for capture in capturesArray {
			result += capture.recognizedItems?.count ?? 0
		}
		return result
	}
	
	public var firstThumbnail: UIImage? {
		
		for capture in capturesArray {
			if let data = capture.thumbnailData {
				if let image = UIImage(data: data) {
					return image
				}
			}
		}
		return nil
	}
	
	public var lastThumbnail: UIImage? {
		
		for capture in capturesArray.reversed() {
			if let data = capture.thumbnailData {
				if let image = UIImage(data: data) {
					return image
				}
			}
		}
		return nil
	}
	
	public var textPreview: String {
		var result = ""
		for capture in capturesArray {
			result = result.trimmingCharacters(in: .whitespaces) + " " + capture.textPreview
			if result.count > 200 {
				return result
			}
		}
		return result
	}
	
	public func containsText(_ text: String, testTitleOnly: Bool = false) -> Bool {

		if text == "" {
			return true
		}
		
		if let title = title {
			if title.localizedCaseInsensitiveContains(text) {
				return true
			}
		}

		if locked {
			return false
		}

		if !testTitleOnly {
			for capture in capturesArray {
				if capture.containsText(text) {
					return true
				}
			}
		}
		return false
		
	}
	
	public func pdfDocument(addWatermark: Bool = false) -> PDFDocument {
		pdfDocument(options: ScanExportOptions(watermark: addWatermark ? watermarkText : nil))
	}
	
	func pdfDocument(options: ScanExportOptions) -> PDFDocument {
		guard let data = pdfData(options: options), let document = PDFDocument(data: data) else {
			return PDFDocument()
		}
		return document
	}
	
	/// 用 UIGraphicsPDFRenderer 逐页绘制：先画图，再在原位置叠一层不可见文字。
	/// 这样 PDF 内容流里有真正的文本，预览、文件、Mac 上都能搜到；
	/// 早先用透明 freeText 注解的写法既搜不到，写盘时透明色还会退化成黑色印在图上。
	func pdfData(options: ScanExportOptions) -> Data? {
		let pages: [(image: UIImage, lines: [ScanRecognizedItem], textBounds: CGRect)] = capturesArray.compactMap { capture in
			guard let source = capture.image else { return nil }
			let items = capture.recognizedItemsArray
			let prepared = ScanImageFX.apply(
				source,
				filter: options.filter,
				maxWidth: options.quality.maxWidth,
				quality: options.quality.jpegQuality,
				watermark: options.watermark ?? watermarkText,
				redactDigits: options.redactDigits || scanCategory == .identity,
				boxes: items
			)
			if options.paper == .a4 {
				return (prepared.fittedOnA4(), items, ScanA4.contentRect(for: prepared.size))
			}
			return (prepared, items, CGRect(origin: .zero, size: prepared.size))
		}
		guard !pages.isEmpty else { return nil }
		
		let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: pages[0].image.size))
		return renderer.pdfData { ctx in
			for page in pages {
				let size = page.image.size
				ctx.beginPage(withBounds: CGRect(origin: .zero, size: size), pageInfo: [:])
				page.image.draw(in: CGRect(origin: .zero, size: size))
				guard options.searchable else { continue }
				drawInvisibleText(page.lines, in: page.textBounds, context: ctx.cgContext, canvasHeight: size.height)
			}
		}
	}
	
	private func drawInvisibleText(_ items: [ScanRecognizedItem], in bounds: CGRect, context: CGContext, canvasHeight: CGFloat) {
		let usable = items.filter { $0.boxWidth > 0 && $0.boxHeight > 0 && !($0.transcript ?? "").isEmpty }
		guard !usable.isEmpty else { return }
		
		context.saveGState()
		// Vision 的 boundingBox 是左下原点，PDF 也是；UIKit 上下文是左上原点，先翻回去。
		context.translateBy(x: 0, y: canvasHeight)
		context.scaleBy(x: 1, y: -1)
		context.setTextDrawingMode(.invisible)
		
		for item in usable {
			guard let text = item.transcript else { continue }
			let rect = CGRect(
				x: bounds.minX + item.boxX * bounds.width,
				y: bounds.minY + item.boxY * bounds.height,
				width: item.boxWidth * bounds.width,
				height: item.boxHeight * bounds.height
			)
			let font = UIFont.systemFont(ofSize: max(rect.height * 0.8, 1))
			let line = CTLineCreateWithAttributedString(
				NSAttributedString(string: text, attributes: [.font: font])
			)
			// 横向压缩到与识别框同宽，PDF 阅读器高亮时框才对得上。
			let natural = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
			let scale = natural > 0 ? rect.width / natural : 1
			context.textMatrix = CGAffineTransform(scaleX: scale, y: 1)
			context.textPosition = CGPoint(x: rect.minX, y: rect.minY)
			CTLineDraw(line, context)
		}
		
		context.restoreGState()
	}
	
	private func prepareImageForExport(_ image: UIImage?, addWatermark: Bool = false) -> UIImage? {
		guard let image = image else { return nil }

		// Return the original image
		return image
	}
	
	private func renderWatermark(inImage image: UIImage, qrImage: UIImage? = nil) -> UIImage {

		guard let qrImage = qrImage else { return image }
		
		UIGraphicsBeginImageContextWithOptions(image.size, false, 1)

		image.draw(in: CGRect(origin: CGPoint.zero, size: image.size))
		
		let padding = image.size.width / 50
		let width = image.size.width / 8
		let height = width / (qrImage.size.width / qrImage.size.height)
		let rect = CGRect(x: image.size.width - width - padding, y: image.size.height - height - padding, width: width, height: height)
		
		qrImage.draw(in: rect)

		let newImage = UIGraphicsGetImageFromCurrentImageContext()
		UIGraphicsEndImageContext()

		return newImage!
	}
	
	public func pdfDocumentFile(addWatermark: Bool = false) -> URL? {
		pdfDocumentFile(options: ScanExportOptions(watermark: addWatermark ? watermarkText : nil))
	}
	
	func pdfDocumentFile(options: ScanExportOptions) -> URL? {
		guard let data = pdfData(options: options) else { return nil }
		let filename = ((title ?? L10n.t("文档", "Document")) + ".pdf").sanitized().whitespaceCondensed()
		let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
		do {
			try data.write(to: url, options: .atomic)
			return url
		} catch {
			return nil
		}
	}
	
	func jpegFiles(options: ScanExportOptions, write: (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }) throws -> [URL] {
		var urls: [URL] = []
		let folder = Self.jpegExportRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
		do {
			try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
			for (index, capture) in capturesArray.enumerated() {
				guard let source = capture.image else { throw CocoaError(.fileReadCorruptFile) }
				let prepared = ScanImageFX.apply(
					source,
					filter: options.filter,
					maxWidth: options.quality.maxWidth,
					quality: options.quality.jpegQuality,
					watermark: options.watermark ?? watermarkText,
					redactDigits: options.redactDigits || scanCategory == .identity,
					boxes: capture.recognizedItemsArray
				)
				let name = "\((title ?? "scan").sanitized().whitespaceCondensed())-\(index + 1).jpg"
				let url = folder.appendingPathComponent(name)
				guard let data = prepared.jpegData(compressionQuality: options.quality.jpegQuality) else {
					throw CocoaError(.fileWriteUnknown)
				}
				try write(data, url)
				urls.append(url)
			}
		} catch {
			try? FileManager.default.removeItem(at: folder)
			throw error
		}
		if urls.isEmpty { try? FileManager.default.removeItem(at: folder) }
		return urls
	}

	static func removeJPEGFiles(_ urls: [URL]) {
		guard let folder = urls.first?.deletingLastPathComponent(),
			  folder.deletingLastPathComponent().standardizedFileURL == jpegExportRoot.standardizedFileURL,
			  UUID(uuidString: folder.lastPathComponent) != nil else { return }
		try? FileManager.default.removeItem(at: folder)
	}

	private static var jpegExportRoot: URL {
		FileManager.default.temporaryDirectory.appendingPathComponent("YunxinScanner-JPEG-Exports", isDirectory: true)
	}
	
	func exportImages(options: ScanExportOptions) -> [UIImage] {
		capturesArray.compactMap { capture in
			guard let source = capture.image else { return nil }
			return ScanImageFX.apply(
				source,
				filter: options.filter,
				maxWidth: options.quality.maxWidth,
				quality: options.quality.jpegQuality,
				watermark: options.watermark ?? watermarkText,
				redactDigits: options.redactDigits || scanCategory == .identity,
				boxes: capture.recognizedItemsArray
			)
		}
	}
	
	/// 证件类导出时能不能真的遮住号码。识别没跑完或没识别到号码时，界面要如实告诉用户。
	var canRedactSensitiveNumbers: Bool {
		capturesArray.contains { capture in
			capture.recognizedItemsArray.contains {
				guard let text = $0.transcript else { return false }
				return ScanImageFX.looksLikeSensitiveNumber(text) && $0.boxWidth > 0
			}
		}
	}
	
	func firstPageImage() -> UIImage? {
		guard let fileURL = pdfDocumentFile(), let document = CGPDFDocument(fileURL as CFURL) else { return nil }
		guard let page = document.page(at: 1) else { return nil }

		let pageRect = page.getBoxRect(.mediaBox)
		let renderer = UIGraphicsImageRenderer(size: pageRect.size)
		let img = renderer.image { ctx in
			UIColor.white.set()
			ctx.fill(pageRect)

			ctx.cgContext.translateBy(x: 0.0, y: pageRect.size.height)
			ctx.cgContext.scaleBy(x: 1.0, y: -1.0)

			ctx.cgContext.drawPDFPage(page)
		}

		return img
	}
	
	public var textDocument: URL? {
		var str = ""
		
		// Add all pages to the document
		for capture in capturesArray {
			for item in capture.recognizedItemsArray {
				str += (item.transcript ?? "") + "\n"
			}
		}

		// Save file
		let filename = ((title ?? "文档") + ".txt").sanitized().whitespaceCondensed()
		let url = FileManager
			.default
			.temporaryDirectory
			.appendingPathComponent(filename)

		do {
			try str.write(to: url, atomically: true, encoding: String.Encoding.utf8)
			return url
		} catch {
			// Failed
		}
		
		return nil
	}
}

extension ScanCapture {
	
	public var recognizedItemsArray: [ScanRecognizedItem] {
	  let set = recognizedItems as? Set<ScanRecognizedItem> ?? []
	  return set.sorted {
		if $0.order != $1.order { return $0.order < $1.order }
		return ($0.timestamp ?? .distantPast) < ($1.timestamp ?? .distantPast)
	  }
	}
	
	public var image: UIImage? {
		if let data = imageData {
			if let image = UIImage(data: data) {
				return image
			}
		}
		return nil
	}
	
	public var thumbnail: UIImage? {
		if let data = thumbnailData {
			if let image = UIImage(data: data) {
				return image
			}
		}
		return nil
	}
	
	public func createImage(fullSizedImage: UIImage) {
		let newWidth = 2400.0
		imageData = fullSizedImage.resizeToWidth(min(newWidth, fullSizedImage.size.width)).jpegData(compressionQuality: 0.75)
	}
	
	public func createThumbnail(fullSizedImage: UIImage? = nil) {
		let newWidth = 360.0
		if let fullSizedImage = fullSizedImage {
			thumbnailData = fullSizedImage.resizeToWidth(min(newWidth, fullSizedImage.size.width)).jpegData(compressionQuality: 0.75)
		} else if let image = image {
			thumbnailData = image.resizeToWidth(newWidth).jpegData(compressionQuality: 0.75)
		}
	}
	
	public var textPreview: String {
		var result = ""
		for item in recognizedItemsArray {
			if let text = item.transcript {
				result = result.trimmingCharacters(in: .whitespaces) + " " + text.replacingOccurrences(of: "\n", with: " ")
				if result.count > 200 {
					return result
				}
			}
		}
		return result
	}
	
	public func containsText(_ text: String) -> Bool {

		if text == "" {
			return true
		}
		for item in recognizedItemsArray {
			if let transcript = item.transcript {
				if transcript.localizedCaseInsensitiveContains(text) {
					return true
				}
			}
		}
		return false
	}
	
	public var titleSuggestion: String {
		var title = parent?.title ?? "扫描文本"
		if let firstItem = recognizedItemsArray.first {
			title = firstItem.transcript?.sanitized().whitespaceCondensed() ?? title
		}
		return title
	}
	
	public var textDocument: URL? {
		var str = ""
		
		// Add all page text
		for item in recognizedItemsArray {
			if let text = item.transcript {
				str = str + text + "\n"
			}
		}

		// Save file
		let filename = (titleSuggestion + ".txt").sanitized().whitespaceCondensed()
		let url = FileManager
			.default
			.temporaryDirectory
			.appendingPathComponent(filename)

		do {
			try str.write(to: url, atomically: true, encoding: String.Encoding.utf8)
			return url
		} catch {
			// Failed
		}
		
		return nil
	}

}

extension ScanRecognizedItem {
	
	public var titleSuggestion: String {
		var title = parent?.titleSuggestion ?? "扫描文本"
		title = transcript?.sanitized().whitespaceCondensed() ?? title
		return title
	}
	
	public var textUrl: URL? {

		guard let str = transcript else { return nil }

		// Save file
		let filename = titleSuggestion + ".txt"
		let url = FileManager
			.default
			.temporaryDirectory
			.appendingPathComponent(filename)

		do {
			try str.write(to: url, atomically: true, encoding: String.Encoding.utf8)
			return url
		} catch {
			// Failed
		}
		
		return nil
	}
	
	var mailingAddress: String? {
		
		if let result = dataDetector(transcript, checkingType: .address) {
			return result
		}
		return nil
	}
	
	var phoneNumber: String? {
		
		if let result = dataDetector(transcript, checkingType: .phoneNumber) {
			return result
		}
		return nil
	}
	
	var urlAddress: String? {
		
		if let result = dataDetector(transcript, checkingType: .link) {
			return result
		}
		return nil
	}
	
	var emailAddress: String? {
		
		if let result = dataDetector(transcript, checkingType: .link, isEmail: true) {
			return result
		}
		return nil
	}
	

	func dataDetector(_ text: String?, checkingType: NSTextCheckingResult.CheckingType, isEmail: Bool = false) -> String? {

		guard let text = text else { return nil }
		
		do {
			// Create an NSDataDetector to parse the text, searching for various fields of interest.
			let detector = try NSDataDetector(types: NSTextCheckingAllTypes)
			let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
			let matches = detector.matches(in: text, options: .init(), range: fullRange)
			for match in matches {
				guard let range = Range(match.range, in: text) else { continue }
				let matchedString = String(text[range])
				
				if match.resultType == checkingType {
					
					if isEmail && checkingType == .link {
						if matchedString.contains("@") {
							return matchedString
						}
					}
					else if !isEmail && checkingType == .link {
						if !matchedString.contains("@") {
							return matchedString
						}
					}
					else {
						return matchedString
					}
				}
				
			}
		} catch {
			print(error)
		}
		return nil
	}
	
	
}

struct CreateOperation<Object: NSManagedObject>: Identifiable {
	let id = UUID()
	let childContext: NSManagedObjectContext
	let childObject: Object
	
	init(with parentContext: NSManagedObjectContext) {
		let childContext = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
		childContext.parent = parentContext
		let childObject = Object(context: childContext)
		
		self.childContext = childContext
		self.childObject = childObject
	}
}

struct UpdateOperation<Object: NSManagedObject>: Identifiable {
	let id = UUID()
	let childContext: NSManagedObjectContext
	let childObject: Object
	
	init?(
		withExistingObject object: Object,
		in parentContext: NSManagedObjectContext
	) {
		let childContext = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
		childContext.parent = parentContext
		guard let childObject = try? childContext.existingObject(with: object.objectID) as? Object else { return nil }
		
		self.childContext = childContext
		self.childObject = childObject
	}
}
