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
	
	public func createDefaults(isLive: Bool = false) {
		id = UUID()
		timestamp = Date()
		title = L10n.t("扫描于 ", "Scanned ") + (timestamp?.formatted(date: .abbreviated, time: .shortened) ?? "")
		order = Int32(AppState.shared.lastScanIndex)
		self.isLive = isLive
		categoryRaw = ScanCategory.office.rawValue
		locked = false
		if let location = AppState.shared.locationManager.myLocation {
			latitude = location.coordinate.latitude
			longitude = location.coordinate.longitude
		}
	}
	
	var scanCategory: ScanCategory {
		get { ScanCategory(rawValue: categoryRaw ?? "") ?? .office }
		set { categoryRaw = newValue.rawValue }
	}
	
	var isTrashed: Bool { deletedAt != nil }
	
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
		let document = PDFDocument()
		for capture in reversedCaptures {
			guard let source = capture.image else { continue }
			let text = capture.recognizedItemsArray.compactMap(\.transcript).joined(separator: "\n")
			let prepared = ScanImageFX.apply(
				source,
				filter: options.filter,
				maxWidth: options.quality.maxWidth,
				quality: options.quality.jpegQuality,
				watermark: options.watermark ?? watermarkText,
				redactDigits: options.redactDigits || scanCategory == .identity,
				sourceText: text
			)
			let pageImage = options.paper == .a4 ? prepared.fittedOnA4() : prepared
			guard let page = PDFPage(image: pageImage) else { continue }
			if options.searchable {
				embedSearchableText(on: page, texts: capture.recognizedItemsArray.compactMap(\.transcript))
			}
			document.insert(page, at: 0)
		}
		return document
	}
	
	private func embedSearchableText(on page: PDFPage, texts: [String]) {
		let joined = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
		guard !joined.isEmpty else { return }
		let bounds = page.bounds(for: .mediaBox)
		let annotation = PDFAnnotation(bounds: bounds, forType: .freeText, withProperties: nil)
		annotation.contents = joined
		annotation.fontColor = .clear
		annotation.color = .clear
		annotation.font = UIFont.systemFont(ofSize: 8)
		page.addAnnotation(annotation)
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
		let filename = ((title ?? L10n.t("文档", "Document")) + ".pdf").sanitized().whitespaceCondensed()
		let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
		return pdfDocument(options: options).write(to: url) ? url : nil
	}
	
	func jpegFiles(options: ScanExportOptions) -> [URL] {
		var urls: [URL] = []
		for (index, capture) in capturesArray.enumerated() {
			guard let source = capture.image else { continue }
			let text = capture.recognizedItemsArray.compactMap(\.transcript).joined(separator: "\n")
			let prepared = ScanImageFX.apply(
				source,
				filter: options.filter,
				maxWidth: options.quality.maxWidth,
				quality: options.quality.jpegQuality,
				watermark: options.watermark ?? watermarkText,
				redactDigits: options.redactDigits || scanCategory == .identity,
				sourceText: text
			)
			let name = "\((title ?? "scan").sanitized().whitespaceCondensed())-\(index + 1).jpg"
			let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
			if let data = prepared.jpegData(compressionQuality: options.quality.jpegQuality) {
				try? data.write(to: url)
				urls.append(url)
			}
		}
		return urls
	}
	
	func exportImages(options: ScanExportOptions) -> [UIImage] {
		capturesArray.compactMap { capture in
			guard let source = capture.image else { return nil }
			let text = capture.recognizedItemsArray.compactMap(\.transcript).joined(separator: "\n")
			return ScanImageFX.apply(
				source,
				filter: options.filter,
				maxWidth: options.quality.maxWidth,
				quality: options.quality.jpegQuality,
				watermark: options.watermark ?? watermarkText,
				redactDigits: options.redactDigits || scanCategory == .identity,
				sourceText: text
			)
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
		imageData = fullSizedImage.resizeToWidth(newWidth).jpegData(compressionQuality: 0.75)
	}
	
	public func createThumbnail(fullSizedImage: UIImage? = nil) {
		let newWidth = 360.0
		if let fullSizedImage = fullSizedImage {
			thumbnailData = fullSizedImage.resizeToWidth(newWidth).jpegData(compressionQuality: 0.75)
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
