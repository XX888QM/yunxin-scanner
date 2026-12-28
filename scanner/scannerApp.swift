//
//  scannerApp.swift
//  云鑫全能扫描
//
//  Created by Slaven Radic on 2024-09-01.
//

import SwiftUI
import CoreSpotlight
#if DEBUG && targetEnvironment(simulator) && !WIDGET
import CoreData
import CoreImage
import UIKit
#endif

@main
struct scannerApp: App {
	@AppStorage("privacyAccepted", store: ScannerSettingsDefaults.store) private var privacyAccepted = false
	
	init() {
		#if DEBUG && targetEnvironment(simulator) && !WIDGET
		if case .test(let run) = ScannerUITestLaunch.configuration {
			let defaults = ScannerSettingsDefaults.store
			let seedKey = "scanner.uiTest.seededFixture"
			if let seededFixture = defaults.string(forKey: seedKey) {
				if seededFixture != run.fixture.rawValue {
					defaults.set("Test run fixture changed during restart", forKey: "scanner.uiTestSetupError")
				}
			} else {
				defaults.set(false, forKey: "privacyAccepted")
				if defaults.object(forKey: "appLanguage") == nil { defaults.set(AppLanguage.zhHans.rawValue, forKey: "appLanguage") }
				do {
					try ScannerUITestFixtures.seed(run, controller: .shared)
					defaults.set(run.fixture.rawValue, forKey: seedKey)
					defaults.removeObject(forKey: "scanner.uiTestSetupError")
				} catch {
					defaults.set(error.localizedDescription, forKey: "scanner.uiTestSetupError")
				}
			}
		}
		#endif
		AppState.shared.viewState = .Home
	}
	
	var body: some Scene {
		WindowGroup {
			if let controller = Self.libraryController(privacyAccepted: privacyAccepted, load: .shared) {
				ContentView(storeFailed: controller.loadError != nil)
					.environment(\.managedObjectContext, controller.container.viewContext)
					.onAppear {
						do { try ScanExportTemporaryStorage.prepare() }
						catch { NSLog("Scanner export temp cleanup failed: %@", String(describing: error)) }
						guard controller.loadError == nil else { return }
						DispatchQueue.main.async { ScanSyncStatus.shared.start(container: controller.container) }
					}
					.onContinueUserActivity(CSSearchableItemActionType) { activity in
						guard privacyAccepted, controller.loadError == nil,
							  let scan = Self.spotlightScan(for: activity, in: controller) else { return }
						AppState.shared.viewState = .Home
						AppState.shared.openScan = scan
					}
					.onOpenURL { url in
						guard controller.loadError == nil, url.scheme == AppBrand.urlScheme, url.host == "scan" else { return }
						NavigationManager.shared.openClassic()
					}
			} else {
				PrivacyConsentView()
					.environment(\.locale, SettingsStore.shared.locale)
			}
		}
	}
	
	static func libraryController(privacyAccepted: Bool, load: @autoclosure () -> PersistenceController) -> PersistenceController? {
		privacyAccepted ? load() : nil
	}

	static func spotlightScan(for userActivity: NSUserActivity, in controller: PersistenceController) -> Scan? {
		guard let id = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
			  let uri = URL(string: id), uri.scheme == "x-coredata" else { return nil }
		return controller.scanFromUri(uri) ?? controller.recognizedItemFromUri(uri)?.parent?.parent
	}
	
	func saveAppState() {
	}
}

#if DEBUG && targetEnvironment(simulator) && !WIDGET
private enum ScannerUITestFixtures {
	static func seed(_ run: ScannerUITestRun, controller: PersistenceController) throws {
		let context = controller.container.viewContext
		guard let store = context.persistentStoreCoordinator?.persistentStores.first,
			store.url?.standardizedFileURL == run.storeURL.standardizedFileURL,
			controller.container.persistentStoreDescriptions.allSatisfy({ $0.cloudKitContainerOptions == nil }),
			PersistenceController.canDurablySave(context) else {
			throw NSError(domain: "com.yunxin.scanner.ui-test-fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "Synthetic fixtures require this run's writable SQLite store with CloudKit disabled"])
		}

		switch run.fixture {
		case .empty:
			break
		case .export:
			_ = try makeScan(context: context, id: run.id, title: "fixture-export-scan", category: .office, pages: [("EXPORT FIXTURE", "Searchable test document")])
		case .exportVariants:
			_ = try makeScan(context: context, id: run.id, title: "fixture-export-variants", category: .office, pages: [("EXPORT VARIANTS", "Fictional PDF, JPEG, and text export fixture")])
		case .exportCancellation:
			let pages = (0..<400).map { ("EXPORT PAGE \($0 + 1)", "Synthetic multi-page export cancellation fixture \($0 + 1)") }
			_ = try makeScan(context: context, id: run.id, title: "fixture-export-cancellation", category: .office, pages: pages, imageScale: 1)
		case .pages:
			_ = try makeScan(context: context, id: run.id, title: "fixture-pages-scan", category: .office, pages: [("PAGE A", "First synthetic page"), ("PAGE B", "Second synthetic page")])
		case .identity:
			_ = try makeScan(context: context, id: run.id, title: "fixture-identity-scan", category: .identity, pages: [("TEST ONLY FRONT", "TEST CARD · 1234 5678 9012 3456"), ("TEST ONLY BACK", "TEST CARD BACK · 0987 6543 2109 8765")])
		case .search:
			_ = try makeScan(context: context, id: run.id, title: "fixture-search-scan", category: .office, pages: [("PAGE ONE", "First page only"), ("PAGE TWO", "QUIRKYTESTMATCHZX91")])
		case .packages, .packagePhotos:
			let source = try makeScan(context: context, id: run.id, title: "fixture-package-source", category: .office, pages: [("PACKAGE SOURCE", "Fictional package document")])
			let package = try ScanPackages.create(name: "fixture-package", template: nil, in: context)
			package.id = run.id
			try context.save()
			_ = try ScanPackages.addItem(title: "Required missing proof", required: true, to: package, in: context)
			let available = try ScanPackages.addItem(title: "Available source", required: false, to: package, in: context)
			_ = try ScanPackages.addSource(source, to: available, in: context)
			if run.fixture == .packagePhotos {
				let photoURL = run.rootURL.appendingPathComponent("synthetic-package-proof.png")
				try pageImage(title: "SYNTHETIC PACKAGE PROOF", detail: "Fictional photo for the package import fixture").write(to: photoURL)
				DispatchQueue.main.async { ScanPhotoLibrary.save([photoURL], canCommit: { true }) { _ in } }
			}
		case .appLock:
			_ = try makeScan(context: context, id: run.id, title: "fixture-app-lock-scan", category: .office, pages: [("LOCKED LIBRARY", "Fictional document behind the app lock")])
			ScannerSettingsDefaults.store.set(true, forKey: "faceIDLockApp")
			AppState.shared.libraryUnlocked = false
		case .receipts:
			let calendar = Calendar.current
			let month = calendar.dateInterval(of: .month, for: Date())?.start ?? Date()
			let previousMonth = calendar.date(byAdding: .month, value: -1, to: month) ?? month
			let receiptDate = calendar.date(byAdding: .day, value: 1, to: month) ?? month
			let dateParts = calendar.dateComponents([.year, .month, .day], from: receiptDate)
			let printedDate = String(format: "%04d-%02d-%02d", dateParts.year ?? 2026, dateParts.month ?? 10, dateParts.day ?? 2)
			let pending = try makeScan(context: context, id: run.id, title: "fixture-receipt-pending", category: .receipt, pages: [("FICTIONAL CAFE", "Amount USD 12.30 · Date \(printedDate)")])
			if let capture = pending.capturesArray.first {
				let renderer = UIGraphicsImageRenderer(size: CGSize(width: 320, height: 1800))
				let longReceipt = renderer.image { drawing in
					UIColor.white.setFill()
					drawing.fill(CGRect(origin: .zero, size: CGSize(width: 320, height: 1800)))
					("FICTIONAL CAFE" as NSString).draw(at: CGPoint(x: 20, y: 36), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 22), .foregroundColor: UIColor.black])
					("Amount USD 12.30 · Date \(printedDate)" as NSString).draw(at: CGPoint(x: 20, y: 86), withAttributes: [.font: UIFont.systemFont(ofSize: 15), .foregroundColor: UIColor.darkGray])
					for row in 0..<26 {
						UIColor.lightGray.setFill()
						drawing.fill(CGRect(x: 20, y: CGFloat(180 + row * 54), width: row.isMultiple(of: 3) ? 275 : 230, height: 2))
					}
					("END OF RECEIPT" as NSString).draw(at: CGPoint(x: 20, y: 1660), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 17), .foregroundColor: UIColor.black])
				}
				if let data = longReceipt.pngData() {
					capture.imageData = data
					capture.thumbnailData = data
					capture.imageRevision += 1
					capture.contentRevision += 1
					capture.ocrRevision = -1
					for item in capture.recognizedItemsArray { context.delete(item) }
				}
			}
			pending.merchant = "Fictional Cafe"
			pending.amountText = "12.30"
			pending.receiptCurrency = "USD"
			pending.receiptDate = receiptDate
			pending.reimbursementRaw = "pending"
			let confirmedDate = calendar.date(byAdding: .day, value: 1, to: previousMonth) ?? previousMonth
			let confirmedDateParts = calendar.dateComponents([.year, .month, .day], from: confirmedDate)
			let confirmedPrintedDate = String(format: "%04d-%02d-%02d", confirmedDateParts.year ?? 2026, confirmedDateParts.month ?? 9, confirmedDateParts.day ?? 2)
			let confirmed = try makeScan(context: context, id: UUID(uuidString: "00000000-0000-0000-0000-000000000005")!, title: "fixture-receipt-previous-month", category: .receipt, pages: [("SAMPLE MARKET", "Amount USD 7.25 · Date \(confirmedPrintedDate)")])
			confirmed.merchant = "Sample Market"
			confirmed.amountText = "7.25"
			confirmed.receiptCurrency = "USD"
			confirmed.receiptDate = confirmedDate
			confirmed.receiptConfirmedAt = confirmedDate.addingTimeInterval(86_400)
			confirmed.reimbursementRaw = "pending"
			try context.save()
		case .taskRecovery, .corruptTaskRecovery:
			let destination = try makeScan(context: context, id: run.id, title: "fixture-task-destination", category: .office, pages: [("EXISTING PAGE", "Destination page before import")])
			try seedRecoveryTasks(run: run, destination: destination)
			if run.fixture == .corruptTaskRecovery {
				let incomplete = run.taskRootURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
				try FileManager.default.createDirectory(at: incomplete, withIntermediateDirectories: false)
			}
		case .cameraBusy:
			let destination = try makeScan(context: context, id: run.id, title: "fixture-camera-busy-destination", category: .office, pages: [("EXISTING PAGE", "Destination page before import")])
			try seedCameraBusyRecovery(run: run, destination: destination)
		case .ocrRecovery:
			let destination = try makeScan(context: context, id: run.id, title: "fixture-ocr-revision", category: .office, pages: [("BACKGROUND OCR FIXTURE", "A confirmed real recognition run must invalidate the open draft")])
			try seedPendingOCRTask(run: run, destination: destination)
		case .ocrRevisionRace:
			let destination = try makeScan(context: context, id: run.id, title: "fixture-ocr-revision-race", category: .office, pages: [("BACKGROUND OCR FIXTURE", "A confirmed real recognition run must invalidate the open draft")])
			try seedPendingOCRTask(run: run, destination: destination)
		case .ocrCancellation:
			let pages = (0..<30).map { ("OCR PAGE \($0 + 1)", "Synthetic multi-page OCR cancellation fixture \($0 + 1)") }
			let scan = try makeScan(context: context, id: run.id, title: "fixture-ocr-cancellation", category: .office, pages: pages)
			for page in scan.capturesArray {
				for item in page.recognizedItemsArray { context.delete(item) }
				page.ocrRevision = -1
			}
			try context.save()
		case .quality:
			let scan = try makeScan(context: context, id: run.id, title: "fixture-quality-scan", category: .office, pages: [("QUALITY FIXTURE", "Test-only page that intentionally simulates blur")])
			if let capture = scan.capturesArray.first, let imageData = capture.imageData,
				let image = CIImage(data: imageData), let filter = CIFilter(name: "CIGaussianBlur") {
				filter.setValue(image, forKey: kCIInputImageKey)
				filter.setValue(8.0, forKey: kCIInputRadiusKey)
				if let output = filter.outputImage?.cropped(to: image.extent),
					let cgImage = CIContext().createCGImage(output, from: image.extent),
					let blurred = UIImage(cgImage: cgImage).pngData() {
					capture.imageData = blurred
					capture.thumbnailData = blurred
				}
			}
			try context.save()
		case .libraryTools:
			_ = try makeScan(context: context, id: run.id, title: "fixture-library-tools", category: .office, pages: [("LIBRARY TOOLS", "Fictional document for folders and tags")])
		case .bulkArchive:
			let first = try makeScan(context: context, id: run.id, title: "QA Archive Alpha", category: .office, pages: [("ALPHA", "First batch archive document")])
			let second = try makeScan(context: context, id: UUID(), title: "QA Archive Beta", category: .office, pages: [("BETA", "Second batch archive document")])
			_ = try makeScan(context: context, id: UUID(), title: "QA Archive Unselected", category: .office, pages: [("UNSELECTED", "Document outside this batch archive")])
			first.tags = ["Alpha Original"]
			second.tags = ["Beta Original"]
			guard ScanLibraryTools.createFolder("QA Destination", in: context) != nil else { throw ScanTaskError.missingDestination }
			try context.save()
		}
	}

	private static func makeScan(
		context: NSManagedObjectContext,
		id: UUID,
		title: String,
		category: ScanCategory,
		pages: [(String, String)],
		imageScale: CGFloat? = nil
	) throws -> Scan {
		let scan = Scan(context: context)
		scan.createDefaults()
		scan.id = id
		scan.title = title
		scan.scanCategory = category
		scan.locked = false
		for (order, page) in pages.enumerated() {
			let imageData = try autoreleasepool {
				try pageImage(title: page.0, detail: page.1, scale: imageScale)
			}
			let capture = ScanCapture(context: context)
			capture.id = UUID()
			capture.order = Int32(order)
			capture.timestamp = Date(timeIntervalSince1970: TimeInterval(order + 1))
			capture.imageData = imageData
			capture.thumbnailData = imageData
			capture.ocrRevision = capture.imageRevision
			scan.addToCaptures(capture)

			for (itemOrder, content) in [(page.0, Self.titleRect), (page.1, Self.detailRect)].enumerated() {
				let item = ScanRecognizedItem(context: context)
				item.id = UUID()
				item.order = Int32(itemOrder)
				item.transcript = content.0
				item.boxX = Double(content.1.minX / Self.pageSize.width)
				item.boxY = Double(1 - content.1.maxY / Self.pageSize.height)
				item.boxWidth = Double(content.1.width / Self.pageSize.width)
				item.boxHeight = Double(content.1.height / Self.pageSize.height)
				capture.addToRecognizedItems(item)
			}
		}
		try context.save()
		return scan
	}

	private static let pageSize = CGSize(width: 420, height: 594)
	private static let titleRect = CGRect(x: 28, y: 44, width: 364, height: 42)
	private static let detailRect = CGRect(x: 28, y: 120, width: 364, height: 80)

	private static func pageImage(title: String, detail: String, scale: CGFloat? = nil) throws -> Data {
		let format = UIGraphicsImageRendererFormat.default()
		if let scale { format.scale = scale }
		let renderer = UIGraphicsImageRenderer(size: pageSize, format: format)
		let image = renderer.image { output in
			UIColor.white.setFill()
			output.fill(CGRect(origin: .zero, size: pageSize))
			let titleAttributes: [NSAttributedString.Key: Any] = [.font: UIFont.boldSystemFont(ofSize: 25), .foregroundColor: UIColor.black]
			let bodyAttributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 19), .foregroundColor: UIColor.darkGray]
			(title as NSString).draw(in: titleRect, withAttributes: titleAttributes)
			(detail as NSString).draw(in: detailRect, withAttributes: bodyAttributes)
			for row in 0..<12 {
				let y = CGFloat(240 + row * 22)
				UIColor(white: 0.72, alpha: 1).setStroke()
				let path = UIBezierPath()
				path.move(to: CGPoint(x: 28, y: y))
				path.addLine(to: CGPoint(x: CGFloat(390 - (row % 4) * 16), y: y))
				path.lineWidth = 1
				path.stroke()
			}
		}
		guard let data = image.pngData() else { throw CocoaError(.fileWriteUnknown) }
		return data
	}

	private static func seedRecoveryTasks(run: ScannerUITestRun, destination: Scan) throws {
		let taskStore = ScanTaskStore(rootURL: run.taskRootURL)
		let unavailableID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
		let blocked = try taskStore.createImport(category: .office, existingDestinationID: UUID(uuidString: "00000000-0000-0000-0000-000000000099")!, requestedSourceCount: 0, id: unavailableID)
		_ = try taskStore.finishAcquisition(blocked.id)

		let missingSlotsID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
		let missingSlots = try taskStore.createImport(category: .office, existingDestinationID: destination.id, requestedSourceCount: 3, id: missingSlotsID)
		try taskStore.stageData(singlePagePDF(), for: missingSlots.id, selectionIndex: 0, fileExtension: "pdf", pageCount: 1)
		try taskStore.update(missingSlots.id) { $0.acquisitionKind = "files" }
		_ = try taskStore.finishAcquisition(missingSlots.id)

		let resumableID = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
		let resumable = try taskStore.createImport(category: .office, existingDestinationID: destination.id, requestedSourceCount: 1, id: resumableID)
		try taskStore.stageData(multiPagePDF(), for: resumable.id, selectionIndex: 0, fileExtension: "pdf", pageCount: 30)
		_ = try taskStore.finishAcquisition(resumable.id)

		try seedPendingOCRTask(run: run, destination: destination)

		guard let page = destination.capturesArray.first, let destinationID = destination.id, let pageID = page.id else {
			throw NSError(domain: "com.yunxin.scanner.ui-test-fixture", code: 2, userInfo: [NSLocalizedDescriptionKey: "Export recovery fixture needs a saved destination page"])
		}
		var pendingExport = ScanTaskCheckpoint(id: UUID(uuidString: "00000000-0000-0000-0000-000000000005")!, kind: .export, destinationScanID: destinationID)
		pendingExport.orderedPageReferences = [ScanPageReference(scanID: destinationID, pageID: pageID)]
		pendingExport.expectedContentRevisions = [pageID: page.contentRevision]
		pendingExport.preset = ScanExportPreset(name: "resume", kind: .pdf, quality: .standard, filter: .color, paper: .a4, targetBytes: nil)
		try taskStore.save(pendingExport)
	}

	private static func seedCameraBusyRecovery(run: ScannerUITestRun, destination: Scan) throws {
		let taskStore = ScanTaskStore(rootURL: run.taskRootURL)
		let task = try taskStore.createImport(category: .office, existingDestinationID: destination.id, requestedSourceCount: 1)
		_ = try taskStore.finishAcquisition(task.id)
	}

	private static func seedPendingOCRTask(run: ScannerUITestRun, destination: Scan) throws {
		guard let page = destination.capturesArray.first, let destinationID = destination.id, let pageID = page.id,
			let firstOCR = page.currentOCRItems.first, let context = page.managedObjectContext else {
			throw NSError(domain: "com.yunxin.scanner.ui-test-fixture", code: 3, userInfo: [NSLocalizedDescriptionKey: "OCR recovery fixture requires a saved page with current OCR"])
		}
		firstOCR.correctedText = "Recovery fixture manual correction"
		page.contentRevision += 1
		try context.save()
		var pendingOCR = ScanTaskCheckpoint(id: UUID(uuidString: "00000000-0000-0000-0000-000000000004")!, kind: .ocr, destinationScanID: destinationID)
		pendingOCR.orderedPageReferences = [ScanPageReference(scanID: destinationID, pageID: pageID)]
		pendingOCR.expectedContentRevisions = [pageID: page.contentRevision]
		pendingOCR.expectedImageRevisions = [pageID: page.imageRevision]
		pendingOCR.requiresFreshOCRConfirmation = true
		try ScanTaskStore(rootURL: run.taskRootURL).save(pendingOCR)
	}

	private static func multiPagePDF() -> Data {
		let bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
		let renderer = UIGraphicsPDFRenderer(bounds: bounds)
		return renderer.pdfData { context in
			for page in 1...30 {
				context.beginPage()
				let title = "TEST ONLY · IMPORT PAGE \(page)"
				(title as NSString).draw(at: CGPoint(x: 54, y: 54), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 24), .foregroundColor: UIColor.black])
				for row in 0..<80 {
					let y = CGFloat(120 + row * 7)
					let line = UIBezierPath()
					line.move(to: CGPoint(x: 54, y: y))
				line.addLine(to: CGPoint(x: CGFloat(520 - (row % 5) * 9), y: y))
					line.lineWidth = 0.5
				UIColor(white: 0.35 + Double(row % 4) * 0.08, alpha: 1).setStroke()
					line.stroke()
				}
			}
		}
	}

	private static func singlePagePDF() -> Data {
		let bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
		let renderer = UIGraphicsPDFRenderer(bounds: bounds)
		return renderer.pdfData { context in
			context.beginPage()
			("TEST ONLY · PARTIAL SOURCE 1" as NSString).draw(at: CGPoint(x: 54, y: 54), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 24), .foregroundColor: UIColor.black])
			("One source retained for explicit partial-import confirmation." as NSString).draw(in: CGRect(x: 54, y: 120, width: 500, height: 80), withAttributes: [.font: UIFont.systemFont(ofSize: 18), .foregroundColor: UIColor.darkGray])
		}
	}
}
#endif
