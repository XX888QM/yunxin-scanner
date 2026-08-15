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
		case .office: return "briefcase"
		case .receipt: return "doc.text"
		case .note: return "note.text"
		case .textbook: return "book"
		case .identity: return "person.text.rectangle"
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
		}
	}
	
	var message: String {
		switch self {
		case .cameraDenied:
			return L10n.t("请在设置里打开相机权限，才能扫描。", "Turn on Camera access in Settings to scan.")
		case .cameraFailed(let detail):
			return detail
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
		}
	}
	
	var showsSettings: Bool {
		switch self {
		case .cameraDenied, .photosDenied: return true
		default: return false
		}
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

enum ScanAuth {
	static func unlock(reason: String, completion: @escaping (Bool) -> Void) {
		#if WIDGET
		completion(true)
		#else
		let context = LAContext()
		var error: NSError?
		guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
			completion(true)
			return
		}
		context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
			DispatchQueue.main.async { completion(success) }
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
					if capture.recognizedItemsArray.isEmpty {
						Self.recognize(capture: capture, setScanTitle: setTitleFromFirstPage && index == 0)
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
	
	private static func firstAmount(in text: String) -> String? {
		let pattern = #"(?:¥|￥|\$|€|£)?\s?\d{1,3}(?:,\d{3})*(?:\.\d{1,2})"#
		if let match = text.range(of: pattern, options: .regularExpression) {
			return String(text[match]).replacingOccurrences(of: " ", with: "")
		}
		return nil
	}
	
	private static func firstDate(in text: String) -> Date? {
		guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue) else { return nil }
		let range = NSRange(text.startIndex..<text.endIndex, in: text)
		return detector.firstMatch(in: text, options: [], range: range)?.date
	}
	
	private static func firstMerchant(in lines: [String]) -> String? {
		let ignored = ["total", "合计", "小计", "收据", "发票", "thank", "谢谢"]
		for line in lines {
			let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
			guard trimmed.count >= 2, trimmed.count <= 24 else { continue }
			if trimmed.rangeOfCharacter(from: .decimalDigits) != nil { continue }
			if ignored.contains(where: { trimmed.localizedCaseInsensitiveContains($0) }) { continue }
			return trimmed
		}
		return lines.first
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
		OcrQueue.shared.enqueue(capture: capture)
	}
	
	static func pdfImages(at url: URL) -> [UIImage] {
		guard let document = PDFDocument(url: url) else { return [] }
		var images: [UIImage] = []
		for index in 0..<document.pageCount {
			guard let page = document.page(at: index) else { continue }
			let bounds = page.bounds(for: .mediaBox)
			let renderer = UIGraphicsImageRenderer(size: bounds.size)
			let image = renderer.image { ctx in
				UIColor.white.set()
				ctx.fill(bounds)
				ctx.cgContext.translateBy(x: 0, y: bounds.size.height)
				ctx.cgContext.scaleBy(x: 1, y: -1)
				page.draw(with: .mediaBox, to: ctx.cgContext)
			}
			images.append(image)
		}
		return images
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
			if FileManager.default.fileExists(atPath: destination.path) {
				try FileManager.default.removeItem(at: destination)
			}
			try FileManager.default.copyItem(at: fileURL, to: destination)
			return true
		} catch {
			print("Folder save failed: \(error)")
			return false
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
				ScanSave.context(context)
			}
			opened = capture.parent
		}
		controller.dismiss(animated: true) {
			self.isPresenting = false
			if case .create = self.intent {
				AppState.shared.finishScanning(open: opened)
			} else if let opened {
				AppState.shared.openScan = opened
			}
			AppState.shared.requestReviewIfNecessary()
		}
	}
}

enum ScanImageFX {
	static func apply(_ image: UIImage, filter: ScanExportFilter, maxWidth: CGFloat, quality: CGFloat, watermark: String?, redactDigits: Bool, sourceText: String?) -> UIImage {
		var output = image.resizeToWidth(min(image.size.width, maxWidth))
		if redactDigits, let sourceText {
			output = redact(output, text: sourceText)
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
	
	private static func stamp(_ image: UIImage, text: String) -> UIImage {
		let renderer = UIGraphicsImageRenderer(size: image.size)
		return renderer.image { _ in
			image.draw(in: CGRect(origin: .zero, size: image.size))
			let font = UIFont.systemFont(ofSize: max(18, image.size.width / 28), weight: .semibold)
			let attributes: [NSAttributedString.Key: Any] = [
				.font: font,
				.foregroundColor: UIColor.red.withAlphaComponent(0.35)
			]
			let size = (text as NSString).size(withAttributes: attributes)
			let origin = CGPoint(x: (image.size.width - size.width) / 2, y: (image.size.height - size.height) / 2)
			(text as NSString).draw(at: origin, withAttributes: attributes)
		}
	}
	
	private static func redact(_ image: UIImage, text: String) -> UIImage {
		guard let detector = try? NSRegularExpression(pattern: #"\d{14,18}"#) else { return image }
		let range = NSRange(text.startIndex..<text.endIndex, in: text)
		let hits = detector.numberOfMatches(in: text, options: [], range: range)
		guard hits > 0 else { return image }
		let renderer = UIGraphicsImageRenderer(size: image.size)
		return renderer.image { ctx in
			image.draw(in: CGRect(origin: .zero, size: image.size))
			UIColor.black.setFill()
			let band = CGRect(x: image.size.width * 0.12, y: image.size.height * 0.62, width: image.size.width * 0.76, height: image.size.height * 0.08)
			ctx.fill(band)
		}
	}
	
	static func composeIdentity(front: UIImage, back: UIImage, watermark: String?) -> UIImage {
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
		return apply(composed, filter: .color, maxWidth: 2400, quality: 0.8, watermark: watermark, redactDigits: true, sourceText: nil)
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
