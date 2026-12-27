import CoreData
import CryptoKit
import PDFKit
import SwiftUI
import UIKit
import XCTest
@testable import scanner

@MainActor
final class ScanExportTests: XCTestCase {
	override func setUpWithError() throws {
		try super.setUpWithError()
		try ScanExportTemporaryStorage.prepare()
	}

	func testPreparingPagesPublishesAUniqueArtifactWithActualBytes() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 2)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "export test")
		let request = ScanExportRequest(
			pages: scan.capturesArray.map { ScanPageReference(scanID: scan.id!, pageID: $0.id!) },
			kind: .pdf, options: ScanExportOptions(), targetBytes: nil,
			redactions: [], displayName: "同名文档"
		)
		let service = ScanExportService(access: access)
		let artifact = try await service.prepare(request, grant: grant, context: context) { _, _ in }
		defer { service.release(artifact) }
		XCTAssertEqual(artifact.pageCount, 2)
		XCTAssertEqual(try XCTUnwrap(PDFDocument(url: try XCTUnwrap(artifact.urls.first))).pageCount, 2)
		XCTAssertEqual(artifact.byteCount, try XCTUnwrap(artifact.urls.first).resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init))
	}

	func testPDFPreviewRemainsInteractiveButBlocksNativeCopy() throws {
		let directory = FileManager.default.temporaryDirectory.appendingPathComponent("scanner-pdf-preview-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
		defer { try? FileManager.default.removeItem(at: directory) }
		let sourceURL = directory.appendingPathComponent("source.pdf")
		let pageBounds = CGRect(x: 0, y: 0, width: 612, height: 792)
		let renderer = UIGraphicsPDFRenderer(bounds: pageBounds)
		let pdfData = renderer.pdfData { rendererContext in
			rendererContext.beginPage()
			("SAFE PREVIEW COPY TOKEN" as NSString).draw(at: CGPoint(x: 80, y: 120), withAttributes: [
				.font: UIFont.systemFont(ofSize: 24),
				.foregroundColor: UIColor.black
			])
		}
		try pdfData.write(to: sourceURL)

		let host = UIHostingController(rootView: ScanPDFPreview(url: sourceURL).frame(height: 420))
		let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 420))
		window.rootViewController = host
		window.makeKeyAndVisible()
		defer { window.isHidden = true; window.rootViewController = nil }
		host.view.frame = window.bounds
		host.view.setNeedsLayout()
		host.view.layoutIfNeeded()
		RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
		let pdfView = try XCTUnwrap(firstPDFView(in: host.view))
		let document = try XCTUnwrap(pdfView.document)
		let page = try XCTUnwrap(document.page(at: 0))
		XCTAssertFalse(document.allowsCopying, "The preview must not expose PDFKit's native copy channel.")
		XCTAssertEqual(page.string, "SAFE PREVIEW COPY TOKEN")
		XCTAssertTrue(pdfView.isUserInteractionEnabled, "Scrolling and zooming must remain available.")
		XCTAssertTrue(pdfView.autoScales)

		let selection = try XCTUnwrap(page.selection(for: page.bounds(for: .mediaBox)))
		pdfView.currentSelection = selection
		UIPasteboard.general.string = "preserve existing clipboard"
		pdfView.copy(nil)
		XCTAssertEqual(UIPasteboard.general.string, "preserve existing clipboard")
	}

	func testIdentityArtifactConfirmationRequiresEveryRenderedPreviewAndExactArtifactID() {
		let finalID = UUID()
		let firstPreviewID = UUID()
		let secondPreviewID = UUID()
		let required = Set([firstPreviewID, secondPreviewID])
		var state = ScanExportPreviewConfirmationState()
		state.configure(artifactID: finalID, requiredPreviewIDs: required)

		XCTAssertFalse(state.canConfirm(artifactID: finalID, requiredPreviewIDs: required))
		state.recordRenderedPreview(firstPreviewID, artifactID: finalID)
		XCTAssertFalse(state.canConfirm(artifactID: finalID, requiredPreviewIDs: required), "One visible constituent must not confirm a two-document ZIP.")
		state.recordRenderedPreview(secondPreviewID, artifactID: UUID())
		XCTAssertFalse(state.canConfirm(artifactID: finalID, requiredPreviewIDs: required), "A stale preview callback for another final artifact must be ignored.")
		state.recordRenderedPreview(secondPreviewID, artifactID: finalID)
		XCTAssertTrue(state.canConfirm(artifactID: finalID, requiredPreviewIDs: required))
		XCTAssertFalse(state.confirm(artifactID: finalID, requiredPreviewIDs: required, validateArtifact: { false }), "Artifact/source validation must still gate confirmation.")
		XCTAssertTrue(state.confirm(artifactID: finalID, requiredPreviewIDs: required, validateArtifact: { true }))
		XCTAssertTrue(state.isConfirmed(artifactID: finalID))
		XCTAssertFalse(state.isConfirmed(artifactID: UUID()), "Confirmation must remain bound to the exact output artifact.")

		let replacementID = UUID()
		state.configure(artifactID: replacementID, requiredPreviewIDs: required)
		XCTAssertFalse(state.canConfirm(artifactID: replacementID, requiredPreviewIDs: required))
		XCTAssertFalse(state.isConfirmed(artifactID: replacementID))
	}

	func testTemporaryExportCleanupRemovesOnlyUUIDDirectoriesWithoutFollowingSymlinks() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("ScanExportCleanup-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: root) }
		let owned = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
		let unknown = root.appendingPathComponent("keep-this", isDirectory: true)
		try FileManager.default.createDirectory(at: owned, withIntermediateDirectories: true)
		try FileManager.default.createDirectory(at: unknown, withIntermediateDirectories: true)
		let link = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
		try FileManager.default.createSymbolicLink(at: link, withDestinationURL: owned)

		try ScanExportTemporaryStorage.prepare(root: root)

		XCTAssertFalse(FileManager.default.fileExists(atPath: owned.path), "A direct UUID-owned task directory should be cleaned.")
		XCTAssertTrue(FileManager.default.fileExists(atPath: unknown.path), "Unknown entries must be retained.")
		let linkValues = try link.resourceValues(forKeys: [.isSymbolicLinkKey])
		XCTAssertTrue(linkValues.isSymbolicLink == true, "Cleanup must retain symlinks instead of following them.")
	}

	func testReceiptExportBatchProducesMatchingCSVAndZIP() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let excluded = try ScanTestFixture(context: context).makeScan(pageCount: 0)
		scan.scanCategory = .receipt
		scan.merchant = "测试商户"
		scan.amountText = "0.30"
		scan.receiptCurrency = "CNY"
		scan.receiptConfirmedAt = Date()
		excluded.scanCategory = .receipt
		excluded.merchant = "本次排除商户"
		excluded.amountText = "8.00"
		excluded.receiptCurrency = "CNY"
		excluded.receiptConfirmedAt = Date()
		var calendar = Calendar(identifier: .gregorian)
		calendar.timeZone = TimeZone(secondsFromGMT: 0)!
		let month = calendar.date(from: DateComponents(year: 2025, month: 4, day: 15))!
		scan.receiptDate = calendar.date(from: DateComponents(year: 2025, month: 4, day: 2))
		excluded.receiptDate = calendar.date(from: DateComponents(year: 2025, month: 4, day: 10))
		try context.save()
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan, excluded], reason: "receipt batch export test")
		let service = ScanExportService(access: access)
		let receipts = ScanReceipts(access: access)
		let batch = try await receipts.prepareExport(scans: [scan, excluded], month: month, calendar: calendar, grant: grant, context: context, service: service, selectedIDs: [try XCTUnwrap(scan.id)])
		defer { service.releaseGroup(batch.artifacts) }
		XCTAssertEqual(batch.artifacts.map(\.kind), [.csv, .zip])
		XCTAssertEqual(batch.constituentPDFs.count, 1)
		XCTAssertEqual(batch.manifest, ["2025-04-receipts.csv", "001-receipt.pdf"])
		XCTAssertTrue(batch.summary.contains("本次未选"))
		let csvArtifact = try XCTUnwrap(batch.artifacts.first(where: { $0.kind == .csv }))
		let zipArtifact = try XCTUnwrap(batch.artifacts.first(where: { $0.kind == .zip }))
		let csvData = try Data(contentsOf: XCTUnwrap(csvArtifact.urls.first))
		XCTAssertEqual(csvData.prefix(3), Data([0xEF, 0xBB, 0xBF]))
		let csvText = try XCTUnwrap(String(data: csvData, encoding: .utf8))
		XCTAssertTrue(csvText.contains("测试商户"))
		XCTAssertTrue(csvText.contains("001-receipt.pdf"))
		XCTAssertFalse(csvText.contains("本次排除商户"))
		let zipURL = try XCTUnwrap(zipArtifact.urls.first)
		let zipData = try Data(contentsOf: zipURL)
		XCTAssertEqual(zipData.prefix(4), Data([0x50, 0x4b, 0x03, 0x04]))
		XCTAssertEqual(zipArtifact.byteCount, Int64(zipData.count))
		try service.validate(csvArtifact, grant: grant, context: context)
		try service.validate(zipArtifact, grant: grant, context: context)
		try service.validate(try XCTUnwrap(batch.constituentPDFs.first), grant: grant, context: context)
		scan.receiptCurrency = "USD"
		XCTAssertThrowsError(try service.validate(zipArtifact, grant: grant, context: context), "receipt currency changes must invalidate both files")
		XCTAssertThrowsError(try service.validate(try XCTUnwrap(batch.constituentPDFs.first), grant: grant, context: context), "child PDFs must carry the same metadata snapshot")
		service.releaseGroup(batch.artifacts)
		XCTAssertThrowsError(try service.validate(csvArtifact, grant: grant, context: context), "result group completion releases its CSV dependency")
		let noPageBatch = try await receipts.prepareExport(scans: [excluded], month: month, calendar: calendar, grant: try await access.authorize(scans: [excluded], reason: "CSV-only receipt test"), context: context, service: service, selectedIDs: [try XCTUnwrap(excluded.id)])
		defer { service.releaseGroup(noPageBatch.artifacts) }
		XCTAssertEqual(noPageBatch.artifacts.map(\.kind), [.csv], "an export without PDF pages must not advertise an empty ZIP")
		XCTAssertTrue(noPageBatch.summary.contains("扫描页"))
	}

	func testTask10CombinedPDFPreservesOrderedRepeatedSafePDFs() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let first = try fixture.makeScan(pageCount: 2)
		first.title = "张三 610102199001011234"
		let second = try fixture.makeScan(pageCount: 1)
		first.capturesArray[0].imageData = try task10Page(label: "ALPHA", color: .systemRed)
		first.capturesArray[1].imageData = try task10Page(label: "BRAVO", color: .systemGreen)
		second.capturesArray[0].imageData = try task10Page(label: "CHARLIE", color: .systemBlue)
		try fixture.setLines([("ALPHA", CGRect(x: 0.05, y: 0.2, width: 0.9, height: 0.25))], on: first.capturesArray[0])
		try fixture.setLines([("BRAVO", CGRect(x: 0.05, y: 0.2, width: 0.9, height: 0.25))], on: first.capturesArray[1])
		try fixture.setLines([("CHARLIE", CGRect(x: 0.05, y: 0.2, width: 0.9, height: 0.25))], on: second.capturesArray[0])
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [first, second], reason: "Task10 package PDF test")
		let service = ScanExportService(access: access)
		let package = try ScanPackages.create(name: "Task10", template: .init(name: "Test", entries: [.init(title: "已有材料", required: true), .init(title: "缺失材料", required: true)]), in: context)
		let item = try XCTUnwrap(package.itemsArray.first)
		_ = try ScanPackages.addSource(first, to: item, in: context)
		_ = try ScanPackages.addSource(second, to: item, in: context)
		_ = try ScanPackages.addSource(first, to: item, in: context)
		let snapshot = try ScanPackages.snapshot(package, in: context)
		let validate: @MainActor () throws -> Void = {
			try ScanPackages.validate(snapshot, package: package, in: context)
			try access.validate(grant, scans: [first, second])
		}
		let pdfBatch = try await ScanPackageExportBuilder.prepare(package: package, snapshot: snapshot, sources: [first, second], identityRequests: [:], purpose: "Task10 purpose", format: .pdf, grant: grant, context: context, exportService: service, validate: validate)
		let zipBatch = try await ScanPackageExportBuilder.prepare(package: package, snapshot: snapshot, sources: [first, second], identityRequests: [:], purpose: "Task10 purpose", format: .zip, grant: grant, context: context, exportService: service, validate: validate)
		defer { service.releaseGroup(pdfBatch.artifacts + pdfBatch.constituentPDFs + zipBatch.artifacts + zipBatch.constituentPDFs) }
		let combined = try XCTUnwrap(pdfBatch.artifacts.first)
		let archive = try XCTUnwrap(zipBatch.artifacts.first)
		let zipNames = zipBatch.manifest
		let slotLabel = ScanExportArchive.asciiLabel("已有材料", fallback: "document")
		XCTAssertEqual(zipNames, (1...3).map { String(format: "%03d-", $0) + slotLabel + ".pdf" }, "ZIP members are named after the checklist slot, never after the scan's own title")
		XCTAssertTrue(pdfBatch.summary.contains("未齐全"))
		XCTAssertTrue(combined.urls.first?.lastPathComponent.contains("未齐全") == true)
		let combinedURL = try XCTUnwrap(combined.urls.first)
		let document = try XCTUnwrap(PDFDocument(url: combinedURL))
		XCTAssertEqual(document.pageCount, 5)
		let pdfSources = pdfBatch.constituentPDFs
		XCTAssertEqual(pdfSources.count, 2)
		let firstPackagePDF = try XCTUnwrap(pdfSources.first)
		let secondPackagePDF = try XCTUnwrap(pdfSources.dropFirst().first)
		let firstText = PDFDocument(url: try XCTUnwrap(firstPackagePDF.urls.first))?.string?.filter { !$0.isWhitespace } ?? ""
		let secondText = PDFDocument(url: try XCTUnwrap(secondPackagePDF.urls.first))?.string?.filter { !$0.isWhitespace } ?? ""
		XCTAssertTrue(firstText.contains("ALPHA"))
		XCTAssertTrue(firstText.contains("BRAVO"))
		XCTAssertTrue(secondText.contains("CHARLIE"))
		let strings = (0..<document.pageCount).map { document.page(at: $0)?.string?.filter { !$0.isWhitespace } ?? "" }
		let markers = ["ALPHA", "BRAVO", "CHARLIE", "ALPHA", "BRAVO"]
		let actualMarkers = strings.compactMap { value in markers.first(where: { value.contains($0) }) }
		XCTAssertEqual(actualMarkers, markers, "Page text order: \(strings)")
		let expectedPages = [firstPackagePDF, secondPackagePDF, firstPackagePDF].flatMap { artifact in
			artifact.sourcePages.map { "\($0.scanID.uuidString)\t\($0.pageID.uuidString)" }
		}.joined(separator: "\n")
		let sourceAttachment = XCTAttachment(contentsOfFile: try XCTUnwrap(firstPackagePDF.urls.first))
		sourceAttachment.name = "Task10-safe-source-001.pdf"; sourceAttachment.lifetime = .keepAlways; add(sourceAttachment)
		let secondAttachment = XCTAttachment(contentsOfFile: try XCTUnwrap(secondPackagePDF.urls.first))
		secondAttachment.name = "Task10-safe-source-002.pdf"; secondAttachment.lifetime = .keepAlways; add(secondAttachment)
		let combinedAttachment = XCTAttachment(contentsOfFile: try XCTUnwrap(combined.urls.first))
		combinedAttachment.name = "Task10-combined-未齐全.pdf"; combinedAttachment.lifetime = .keepAlways; add(combinedAttachment)
		let manifestAttachment = XCTAttachment(string: expectedPages)
		manifestAttachment.name = "Task10-expected-page-order.tsv"; manifestAttachment.lifetime = .keepAlways; add(manifestAttachment)
		let zipSources = zipBatch.constituentPDFs
		XCTAssertEqual(zipSources.count, 2)
		let zipFirstPDF = try XCTUnwrap(zipSources.first)
		let zipSecondPDF = try XCTUnwrap(zipSources.dropFirst().first)
		let expectedPDFBytes = try [zipFirstPDF, zipSecondPDF, zipFirstPDF].map { try Data(contentsOf: try XCTUnwrap($0.urls.first)) }
		let expectedMembers = zip(zipNames, expectedPDFBytes).map { "\($0.0)\t\($0.1.count)\t\(Self.sha256($0.1))" }.joined(separator: "\n")
		let archiveBytes = try Data(contentsOf: try XCTUnwrap(archive.urls.first))
		XCTAssertEqual(archiveBytes.prefix(4), Data([0x50, 0x4b, 0x03, 0x04]))
		XCTAssertEqual(archive.byteCount, Int64(archiveBytes.count))
		XCTContext.runActivity(named: "Task10 package ZIP inputs and hashes") { activity in
			for (name, data) in zip(zipNames, expectedPDFBytes) {
				let attachment = XCTAttachment(data: data); attachment.name = "Task10-\(name)"; attachment.lifetime = .keepAlways; activity.add(attachment)
			}
			let zipAttachment = XCTAttachment(data: archiveBytes, uniformTypeIdentifier: "com.pkware.zip-archive")
			zipAttachment.name = "Task10-package-未齐全.zip"; zipAttachment.lifetime = .keepAlways; activity.add(zipAttachment)
			let membersAttachment = XCTAttachment(string: expectedMembers)
			membersAttachment.name = "Task10-expected-zip-members.tsv"; membersAttachment.lifetime = .keepAlways; activity.add(membersAttachment)
		}
	}

	func testPackageBuilderRejectsConfirmedIdentityJPEG() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 2)
		scan.scanCategory = .identity
		let package = try ScanPackages.create(name: "身份包", template: .init(name: "身份", entries: [.init(title: "身份证", required: true)]), in: context)
		_ = try ScanPackages.addSource(scan, to: try XCTUnwrap(package.itemsArray.first), in: context)
		let snapshot = try ScanPackages.snapshot(package, in: context)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "package identity output test")
		let service = ScanExportService(access: access)
		var request = makeIdentityRequest(scan, kind: .jpeg, layout: .pages)
		request.options.watermark = "Task10 purpose"
		let confirmed = ScanIdentityConfirmedRequest(request: request, pageRevisions: request.manualReviewRevisions)
		let before = exportDirectories()
		let validate: @MainActor () throws -> Void = {
			try ScanPackages.validate(snapshot, package: package, in: context)
			try ScanPackages.validateIdentityRequest(confirmed, in: context)
			try access.validate(grant, scans: [scan])
		}
		do {
			_ = try await ScanPackageExportBuilder.prepare(package: package, snapshot: snapshot, sources: [scan], identityRequests: [try XCTUnwrap(scan.id): confirmed], purpose: "Task10 purpose", format: .zip, grant: grant, context: context, exportService: service, validate: validate)
			XCTFail("package identity output must reject a confirmed JPEG request")
		} catch let error as ScanExportError {
			guard case .invalidRequest = error else { XCTFail("expected invalidRequest, received \(error)"); return }
		}
		XCTAssertEqual(exportDirectories(), before, "a rejected format must not leave generated artifacts")
	}

	func testPackagePDFAndZIPKeepUnmetIdentitySizeTarget() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		scan.scanCategory = .identity
		let package = try ScanPackages.create(name: "Test", template: .init(name: "List", entries: [.init(title: "Proof", required: true)]), in: context)
		_ = try ScanPackages.addSource(scan, to: XCTUnwrap(package.itemsArray.first), in: context)
		let snapshot = try ScanPackages.snapshot(package, in: context)
		var request = makeIdentityRequest(scan, kind: .pdf, layout: .pages)
		request.targetBytes = try ScanExportRequest.byteTarget(megabytes: 0.001)
		let confirmed = ScanIdentityConfirmedRequest(request: request, pageRevisions: request.manualReviewRevisions)
		let service = ScanExportService(access: access)
		for format in [ScanPackageOutputFormat.pdf, .zip] {
			let batch = try await ScanPackageExportBuilder.prepare(package: package, snapshot: snapshot, sources: [scan], identityRequests: [XCTUnwrap(scan.id): confirmed], purpose: request.options.watermark ?? "", format: format, grant: grant, context: context, exportService: service) {
				try ScanPackages.validate(snapshot, package: package, in: context)
				try ScanPackages.validateIdentityRequest(confirmed, in: context)
				try access.validate(grant, scans: [scan])
			}
			defer { service.releaseGroup(batch.artifacts) }
			let child = try XCTUnwrap(batch.constituentPDFs.first)
			XCTAssertGreaterThan(child.byteCount, 1_000)
			XCTAssertFalse(child.targetMet)
			XCTAssertFalse(try XCTUnwrap(batch.artifacts.first).targetMet)
			XCTAssertTrue(batch.summary.contains(L10n.t("1 份材料超过各自的大小目标", "Documents over their individual size targets: 1")))
		}
	}

	func testPackageBuilderPreservesConfirmedIdentityPDFLayoutAndMasks() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let scan = try fixture.makeScan(pageCount: 2)
		scan.scanCategory = .identity
		let pages = scan.capturesArray
		pages[0].imageData = try task10IdentityPage(safe: "FRONT-SAFE", secret: "SECRET-ID-1234", color: .systemRed)
		pages[1].imageData = try task10IdentityPage(safe: "BACK-SAFE", secret: "SECRET-ID-5678", color: .systemBlue)
		try fixture.setLines([
			("FRONT-SAFE-TEXT", CGRect(x: 0.1, y: 0.8, width: 0.7, height: 0.08)),
			("SECRET-ID-1234", CGRect(x: 0.05, y: 0.55, width: 0.9, height: 0.2))
		], on: pages[0])
		try fixture.setLines([
			("BACK-SAFE-TEXT", CGRect(x: 0.1, y: 0.8, width: 0.7, height: 0.08)),
			("SECRET-ID-5678", CGRect(x: 0.05, y: 0.55, width: 0.9, height: 0.2))
		], on: pages[1])
		let package = try ScanPackages.create(name: "身份包", template: .init(name: "身份", entries: [.init(title: "身份证", required: true)]), in: context)
		_ = try ScanPackages.addSource(scan, to: try XCTUnwrap(package.itemsArray.first), in: context)
		let snapshot = try ScanPackages.snapshot(package, in: context)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "package identity PDF test")
		let service = ScanExportService(access: access)
		let purpose = "Task10 purpose"
		var request = makeIdentityRequest(scan, kind: .pdf, layout: .frontBack)
		request.options.watermark = purpose
		request.redactions = pages.compactMap { page in page.id.map { ScanRedactionPlan(pageID: $0, manualRects: [CGRect(x: 0.05, y: 0.55, width: 0.9, height: 0.2)], excludedAutomaticItemIDs: []) } }
		let confirmed = ScanIdentityConfirmedRequest(request: request, pageRevisions: request.manualReviewRevisions)
		let validate: @MainActor () throws -> Void = {
			try ScanPackages.validate(snapshot, package: package, in: context)
			try ScanPackages.validateIdentityRequest(confirmed, in: context)
			try access.validate(grant, scans: [scan])
		}
		let batch = try await ScanPackageExportBuilder.prepare(package: package, snapshot: snapshot, sources: [scan], identityRequests: [try XCTUnwrap(scan.id): confirmed], purpose: purpose, format: .pdf, grant: grant, context: context, exportService: service, validate: validate)
		defer { service.releaseGroup(batch.artifacts + batch.constituentPDFs) }
		let child = try XCTUnwrap(batch.constituentPDFs.first)
		XCTAssertEqual(child.kind, .pdf)
		XCTAssertEqual(child.pageCount, 1, "the confirmed front/back layout must survive package preparation")
		let pdf = try XCTUnwrap(PDFDocument(url: try XCTUnwrap(child.urls.first)))
		XCTAssertEqual(pdf.pageCount, 1)
		XCTAssertFalse(pdf.string?.contains("SECRET-ID-1234") ?? false, "the manually confirmed mask must be retained by the package builder")
		XCTAssertFalse(pdf.string?.contains("SECRET-ID-5678") ?? false)
		XCTAssertTrue(pdf.string?.contains("FRONT-SAFE-TEXT") ?? false, "safe OCR text on the front is a positive control")
		XCTAssertTrue(pdf.string?.contains("BACK-SAFE-TEXT") ?? false, "safe OCR text on the back is a positive control")
		let page = try XCTUnwrap(pdf.page(at: 0))
		let thumbnail = page.thumbnail(of: CGSize(width: 360, height: 510), for: .mediaBox)
		let imageData = try XCTUnwrap(thumbnail.cgImage?.dataProvider?.data as Data?)
		let bytes = [UInt8](imageData)
		let cgImage = try XCTUnwrap(thumbnail.cgImage)
		let blackPixels = stride(from: 0, to: bytes.count, by: cgImage.bitsPerPixel / 8).filter { offset in
			guard offset + 2 < bytes.count else { return false }
			return bytes[offset] < 24 && bytes[offset + 1] < 24 && bytes[offset + 2] < 24
		}.count
		XCTAssertGreaterThan(blackPixels, 10_000, "the explicit mask must produce a visible blacked-out region")
		for (name, artifact) in [("Task10-confirmed-identity-package-child.pdf", child), ("Task10-confirmed-identity-package-final.pdf", try XCTUnwrap(batch.artifacts.first))] {
			let attachment = XCTAttachment(contentsOfFile: try XCTUnwrap(artifact.urls.first))
			attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
		}
		let manifest = XCTAttachment(string: batch.manifest.joined(separator: "\n"))
		manifest.name = "Task10-confirmed-identity-package-manifest.txt"; manifest.lifetime = .keepAlways; add(manifest)
	}

	private func task10IdentityPage(safe: String, secret: String, color: UIColor) throws -> Data {
		let image = UIGraphicsImageRenderer(size: CGSize(width: 240, height: 320)).image { renderer in
			color.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 240, height: 320))
			let safeAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 24, weight: .bold), .foregroundColor: UIColor.black]
			let secretAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 19, weight: .bold), .foregroundColor: UIColor.black]
			(safe as NSString).draw(at: CGPoint(x: 18, y: 250), withAttributes: safeAttrs)
			(secret as NSString).draw(at: CGPoint(x: 18, y: 95), withAttributes: secretAttrs)
		}
		guard let data = image.jpegData(compressionQuality: 0.95) else { throw CocoaError(.fileWriteUnknown) }
		return data
	}

	func testPackageCancelReleasesOnlyAnInvalidatedActiveConsumer() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let package = try ScanPackages.create(name: "待撤销", template: .init(name: "Test", entries: [.init(title: "材料", required: true)]), in: context)
		_ = try ScanPackages.addSource(scan, to: try XCTUnwrap(package.itemsArray.first), in: context)
		let snapshot = try ScanPackages.snapshot(package, in: context)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "package consumer cancellation")
		let service = ScanExportService(access: access)
		let validate: @MainActor () throws -> Void = {
			try ScanPackages.validate(snapshot, package: package, in: context)
			try access.validate(grant, scans: [scan])
		}
		let batch = try await ScanPackageExportBuilder.prepare(package: package, snapshot: snapshot, sources: [scan], identityRequests: [:], purpose: "test", format: .pdf, grant: grant, context: context, exportService: service, validate: validate)
		let artifact = try XCTUnwrap(batch.artifacts.first)
		var state = ScanExportBatchState()
		let generation = state.beginGeneration()
		XCTAssertNil(state.publish(batch, token: generation.token))
		XCTAssertTrue(state.beginConsumer(batch.id))
		XCTAssertNil(state.invalidate(), "invalidating an active consumer defers cleanup")
		XCTAssertTrue(ScanPackageExportConsumer.cancel(batch.id, state: &state, service: service), "the actual package cancellation path releases the obsolete group")
		XCTAssertThrowsError(try service.validate(artifact, grant: grant, context: context))
		XCTAssertFalse(state.isConsuming)
	}

	private func task10Page(label: String, color: UIColor) throws -> Data {
		let image = UIGraphicsImageRenderer(size: CGSize(width: 240, height: 320)).image { renderer in
			color.setFill()
			renderer.fill(CGRect(x: 0, y: 0, width: 240, height: 320))
			(label as NSString).draw(at: CGPoint(x: 22, y: 142), withAttributes: [
				.font: UIFont.systemFont(ofSize: 30, weight: .bold),
				.foregroundColor: UIColor.black
			])
		}
		guard let data = image.jpegData(compressionQuality: 0.95) else { throw CocoaError(.fileWriteUnknown) }
		return data
	}

	func testTask10CombinedPDFRejectsMetadataChangedDuringPreparation() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "Task10 package snapshot test")
		let service = ScanExportService(access: access)
		let source = try await service.prepare(makeRequest(scan, kind: .pdf), grant: grant, context: context) { _, _ in }
		defer { service.release(source) }
		let frozenName = scan.title
		scan.title = "内容已变更"

		await XCTAssertThrowsErrorAsync({
			try await service.prepareCombinedPDF(parts: [source], displayName: "未齐全", grant: grant, context: context) {
			guard scan.title == frozenName else { throw ScanExportError.stale }
			}
		})
	}

	func testTask10ConfirmedIdentityRequestRequiresExactCurrentPageRevisions() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 2)
		var request = makeRequest(scan, kind: .pdf)
		request.identityLayout = .pages
		request.options.watermark = "本次用途"
		request.manualReviewRevisions = Dictionary(uniqueKeysWithValues: scan.capturesArray.compactMap { page in page.id.map { ($0, Int64(page.contentRevision)) } })
		let confirmed = ScanIdentityConfirmedRequest(request: request, pageRevisions: request.manualReviewRevisions)
		XCTAssertNoThrow(try ScanPackages.validateIdentityRequest(confirmed, in: context))

		scan.capturesArray[0].contentRevision += 1

		XCTAssertThrowsError(try ScanPackages.validateIdentityRequest(confirmed, in: context))
	}

	func testTask10CombinedPDFCancellationDoesNotPublishOrLeakDirectory() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 2)
		let service = ScanExportService(access: access)
		let child = try await service.prepare(makeRequest(scan, kind: .pdf), grant: grant, context: context) { _, _ in }
		defer { service.release(child) }
		let barrier = PDFAssemblyBarrier()
		ScanExportService.combinedPDFHookForTesting = { _ in barrier.pauseOnce() }
		defer { ScanExportService.combinedPDFHookForTesting = nil; barrier.release() }
		let before = exportDirectories()
		let task = Task { try await service.prepareCombinedPDF(parts: [child], displayName: "取消合并", grant: grant, context: context) {} }
		let canceller = Task.detached(priority: .userInitiated) {
			barrier.waitUntilPaused()
			task.cancel()
			barrier.release()
		}
		let result = await task.result
		await canceller.value
		switch result {
		case .success(let artifact): service.release(artifact); XCTFail("cancelled combined PDF must not be published")
		case .failure(let error): XCTAssertTrue((error as? ScanExportError)?.isCancellation == true)
		}
		XCTAssertEqual(exportDirectories(), before)
	}

	func testTask10CombinedPDFRevalidatesPackageMetadataAfterAssembly() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		let service = ScanExportService(access: access)
		let child = try await service.prepare(makeRequest(scan, kind: .pdf), grant: grant, context: context) { _, _ in }
		defer { service.release(child) }
		let package = try ScanPackages.create(name: "冻结名称", template: nil, in: context)
		let frozenName = package.name
		let barrier = PDFAssemblyBarrier()
		ScanExportService.combinedPDFHookForTesting = { _ in barrier.pauseOnce() }
		defer { ScanExportService.combinedPDFHookForTesting = nil; barrier.release() }
		let task = Task {
			try await service.prepareCombinedPDF(parts: [child], displayName: "材料包", grant: grant, context: context) {
				guard package.name == frozenName else { throw ScanPackageError.stale }
			}
		}
		let editor = Task.detached(priority: .userInitiated) {
			barrier.waitUntilPaused()
			await MainActor.run { package.name = "发生变化" }
			barrier.release()
		}
		let result = await task.result
		await editor.value
		switch result {
		case .success(let artifact): service.release(artifact); XCTFail("changed package metadata must revoke the combined output")
		case .failure: break
		}
	}

	func testTask10ArchiveCancellationDoesNotPublishOrLeakDirectory() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		let service = ScanExportService(access: access)
		let child = try await service.prepare(makeRequest(scan, kind: .pdf), grant: grant, context: context) { _, _ in }
		defer { service.release(child) }
		let barrier = PDFAssemblyBarrier()
		ScanExportArchive.archiveHookForTesting = { _ in barrier.pauseOnce() }
		defer { ScanExportArchive.archiveHookForTesting = nil; barrier.release() }
		let before = exportDirectories()
		let task = Task {
			try await service.prepareArchive(parts: [(artifact: child, names: ["001-document.pdf"])], displayName: "取消归档", grant: grant, context: context) {}
		}
		let canceller = Task.detached(priority: .userInitiated) {
			barrier.waitUntilPaused()
			task.cancel()
			barrier.release()
		}
		let result = await task.result
		await canceller.value
		switch result {
		case .success(let artifact): service.releaseGroup([artifact]); XCTFail("cancelled archive must not be published")
		case .failure(let error): XCTAssertTrue((error as? ScanExportError)?.isCancellation == true)
		}
		XCTAssertEqual(exportDirectories(), before)
	}

	func testTask10ArchiveRejectsSourceRevisionChangedDuringAssembly() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		let page = scan.capturesArray[0]
		let service = ScanExportService(access: access)
		let child = try await service.prepare(makeRequest(scan, kind: .pdf), grant: grant, context: context) { _, _ in }
		defer { service.release(child) }
		let barrier = PDFAssemblyBarrier()
		ScanExportArchive.archiveHookForTesting = { _ in barrier.pauseOnce() }
		defer { ScanExportArchive.archiveHookForTesting = nil; barrier.release() }
		let task = Task {
			try await service.prepareArchive(parts: [(artifact: child, names: ["001-document.pdf"])], displayName: "来源变更", grant: grant, context: context) {}
		}
		let editor = Task.detached(priority: .userInitiated) {
			barrier.waitUntilPaused()
			await MainActor.run { page.contentRevision += 1; try? context.save() }
			barrier.release()
		}
		let result = await task.result
		await editor.value
		switch result {
		case .success(let artifact): service.releaseGroup([artifact]); XCTFail("source revision change during archive must revoke it")
		case .failure: break
		}
	}

	func testReceiptArchiveOutputsAreAttachedWithMemberHashes() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let fixture = ScanTestFixture(context: context)
		let first = try fixture.makeScan(pageCount: 1)
		let second = try fixture.makeScan(pageCount: 2)
		let excluded = try fixture.makeScan(pageCount: 1)
		var calendar = Calendar(identifier: .gregorian)
		calendar.timeZone = TimeZone(secondsFromGMT: 0)!
		let month = calendar.date(from: DateComponents(year: 2025, month: 3, day: 15))!
		for (scan, merchant, amount, day) in [(first, "附件商户甲", "0.30", 2), (second, "附件商户乙", "12.45", 3), (excluded, "附件排除商户", "99.00", 4)] {
			scan.scanCategory = .receipt
			scan.merchant = merchant
			scan.amountText = amount
			scan.receiptCurrency = "CNY"
			scan.receiptDate = calendar.date(from: DateComponents(year: 2025, month: 3, day: day))
			scan.receiptConfirmedAt = Date()
		}
		try context.save()
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [first, second, excluded], reason: "receipt archive attachment test")
		let receipts = ScanReceipts(access: access)
		let service = ScanExportService(access: access)
		let batch = try await receipts.prepareExport(scans: [first, second, excluded], month: month, calendar: calendar, grant: grant, context: context, service: service, selectedIDs: [first.id!, second.id!])
		defer { service.releaseGroup(batch.artifacts) }
		let csv = try XCTUnwrap(batch.artifacts.first(where: { $0.kind == .csv }))
		let archive = try XCTUnwrap(batch.artifacts.first(where: { $0.kind == .zip }))
		let csvText = try String(contentsOf: try XCTUnwrap(csv.urls.first), encoding: .utf8)
		XCTAssertTrue(csvText.contains("附件商户甲")); XCTAssertTrue(csvText.contains("附件商户乙"))
		XCTAssertFalse(csvText.contains("附件排除商户"))
		XCTAssertTrue(csvText.contains("附件商户甲,2025-03-02,0.3,CNY,待报销,001-receipt.pdf"))
		XCTAssertTrue(csvText.contains("附件商户乙,2025-03-03,12.45,CNY,待报销,002-receipt.pdf"))
		XCTAssertEqual(batch.manifest, ["2025-03-receipts.csv", "001-receipt.pdf", "002-receipt.pdf"])
		XCTAssertEqual(batch.constituentPDFs.count, 2)
		let expectedNames = batch.manifest
		let expectedFiles = [try Data(contentsOf: XCTUnwrap(csv.urls.first))] + (try batch.constituentPDFs.map { try Data(contentsOf: $0.urls[0]) })
		let archiveData = try Data(contentsOf: XCTUnwrap(archive.urls.first))
		let evidence = zip(expectedNames, expectedFiles).map { name, data in "\(name)\t\(data.count)\t\(Self.sha256(data))" }.joined(separator: "\n")
		XCTContext.runActivity(named: "Receipt ZIP members and hashes") { activity in
			for (name, data) in zip(expectedNames, expectedFiles) {
				let attachment = XCTAttachment(data: data)
				attachment.name = "Task9-\(name)"
				attachment.lifetime = .keepAlways
				activity.add(attachment)
			}
			let zipAttachment = XCTAttachment(data: archiveData)
			zipAttachment.name = "Task9-2025-03-收据.zip"
			zipAttachment.lifetime = .keepAlways
			activity.add(zipAttachment)
			let manifestAttachment = XCTAttachment(string: evidence)
			manifestAttachment.name = "Task9-expected-members.tsv"
			manifestAttachment.lifetime = .keepAlways
			activity.add(manifestAttachment)
		}
		XCTAssertEqual(batch.constituentPDFs.map { PDFDocument(url: $0.urls[0])?.pageCount }, [1, 2])
		XCTAssertEqual(archive.byteCount, Int64(archiveData.count))
		XCTAssertTrue(evidence.contains("2025-03-receipts.csv"))
	}

	func testReceiptActivePageOrderChangeInvalidatesCSVWithoutRevisionChange() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 2)
		scan.scanCategory = .receipt
		scan.receiptConfirmedAt = Date()
		XCTAssertTrue(ScanSave.context(context))
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "receipt page snapshot test")
		let pages = scan.capturesArray.sorted { $0.order < $1.order }
		let references = pages.map { ScanPageReference(scanID: scan.id!, pageID: $0.id!) }
		let service = ScanExportService(access: access)
		let snapshot = try ScanReceipts(access: access).businessSnapshot(scans: [scan], grant: grant)
		let artifact = try service.prepareCSV(data: Data("row".utf8), displayName: "页面顺序", scanIDs: [scan.id!], pages: references, grant: grant, context: context, validateMetadata: ScanReceipts.validator(for: snapshot, in: context))
		defer { service.release(artifact) }
		let firstRevision = pages[0].contentRevision
		pages[0].order = 1; pages[1].order = 0
		XCTAssertEqual(pages[0].contentRevision, firstRevision, "plain Core Data order changes do not increment the page revision")
		XCTAssertThrowsError(try service.validate(artifact, grant: grant, context: context))
	}

	func testReceiptMetadataEditDuringPDFPreparationCancelsWholeBatch() async throws {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		scan.scanCategory = .receipt
		scan.merchant = "原商户"; scan.amountText = "0.30"; scan.receiptCurrency = "CNY"
		scan.receiptDate = Date(timeIntervalSince1970: 1_742_544_000); scan.receiptConfirmedAt = Date()
		XCTAssertTrue(ScanSave.context(context))
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "receipt async metadata test")
		let service = ScanExportService(access: access)
		let before = exportDirectories()
		let barrier = PDFAssemblyBarrier()
		ScanExportService.pdfAssemblyHookForTesting = { _, _ in barrier.pauseOnce() }
		defer { ScanExportService.pdfAssemblyHookForTesting = nil; barrier.release() }
		let task = Task { try await ScanReceipts(access: access).prepareExport(scans: [scan], month: scan.receiptDate!, calendar: Calendar(identifier: .gregorian), grant: grant, context: context, service: service) }
		let editor = Task.detached(priority: .userInitiated) {
			barrier.waitUntilPaused()
			await MainActor.run { scan.receiptCurrency = "USD"; try? context.save() }
			barrier.release()
		}
		let result = await task.result
		await editor.value
		switch result {
		case .success(let batch): service.releaseGroup(batch.artifacts); XCTFail("metadata changes must invalidate the entire CSV/PDF/ZIP group")
		case .failure(let error): XCTAssertTrue(error is ScanExportError)
		}
		XCTAssertEqual(exportDirectories(), before)
	}

	private static func sha256(_ data: Data) -> String {
		SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
	}

	func testSameNameExportsUseDifferentTaskDirectories() async throws {
		let (scan, context, access, grant) = try await makeSource()
		let service = ScanExportService(access: access)
		let request = makeRequest(scan, kind: .pdf)
		let first = try await service.prepare(request, grant: grant, context: context) { _, _ in }
		let second = try await service.prepare(request, grant: grant, context: context) { _, _ in }
		defer { service.release(first); service.release(second) }
		XCTAssertNotEqual(first.urls[0], second.urls[0])
		XCTAssertEqual(first.pageCount, 2)
	}

	func testSavedIdentityCopyCannotRecoverMaskedSource() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		let page = scan.capturesArray[0]
		let number = "1234567890123456"
		try ScanTestFixture(context: context).setLines([(number, CGRect(x: 0.1, y: 0.2, width: 0.6, height: 0.1)), ("Keep this", CGRect(x: 0.1, y: 0.7, width: 0.3, height: 0.1))], on: page)
		let originalBytes = try XCTUnwrap(page.imageData)
		let originalThumbnail = page.thumbnailData
		scan.merchant = "Original merchant"
		scan.tagsJSON = "[\"private tag\"]"
		scan.watermarkText = "old watermark"
		try context.save()
		let originalTranscript = page.currentOCRItems.compactMap(\.transcript)
		var request = makeRequest(scan, kind: .jpeg)
		request.identityLayout = .pages
		request.options.redactDigits = true
		request.options.watermark = "仅用于测试"
		request.manualReviewRevisions = [page.id!: Int64(page.contentRevision)]
		request.redactions = [ScanRedactionPlan(pageID: page.id!, manualRects: [], excludedAutomaticItemIDs: [])]
		let service = ScanExportService(access: access)
		let artifact = try await service.prepare(request, grant: grant, context: context) { _, _ in }
		defer { service.release(artifact) }
		let copy = try service.saveIdentityCopy(from: artifact, title: "遮挡用途副本", grant: grant, context: context)
		let copyText = copy.capturesArray.flatMap(\.currentOCRItems).compactMap(\.effectiveText).joined()
		XCTAssertFalse(copyText.contains(number))
		XCTAssertTrue(copyText.contains("Keep this"))
		XCTAssertNil(copy.searchHit(for: number))
		XCTAssertNotNil(copy.searchHit(for: "Keep this"))
		XCTAssertEqual(page.imageData, originalBytes)
		XCTAssertEqual(page.currentOCRItems.compactMap(\.transcript), originalTranscript)
		XCTAssertNotEqual(copy.capturesArray[0].imageData, originalBytes)
		XCTAssertNotEqual(copy.capturesArray[0].thumbnailData, originalThumbnail)
		XCTAssertNotEqual(copy.id, scan.id)
		XCTAssertNotEqual(copy.capturesArray[0].id, page.id)
		XCTAssertNil(copy.merchant); XCTAssertNil(copy.tagsJSON); XCTAssertNil(copy.watermarkText)
		XCTAssertTrue(copy.capturesArray.flatMap(\.recognizedItemsArray).allSatisfy { !($0.transcript ?? "").contains(number) && $0.correctedText == nil && !$0.isSuppressed })
		XCTAssertNil(copy.capturesArray[0].recognizedItemsArray.first?.parent?.importTaskID)
		let copyGrant = try await access.authorize(scans: [copy], reason: "re-export safe copy")
		var copyRequest = makeRequest(copy, kind: .text); copyRequest.options.redactDigits = true
		copyRequest.manualReviewRevisions = Dictionary(uniqueKeysWithValues: copy.capturesArray.compactMap { page in page.id.map { ($0, Int64(page.contentRevision)) } })
		let reexport = try await service.prepare(copyRequest, grant: copyGrant, context: context) { _, _ in }
		defer { service.release(reexport) }
		let reexportedText = try String(contentsOf: try XCTUnwrap(reexport.urls.first), encoding: .utf8)
		XCTAssertFalse(reexportedText.contains(number)); XCTAssertTrue(reexportedText.contains("Keep this"))
	}

	func testIdentityPagesAndFrontBackUseFinalA4ImagesAndOCR() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 2)
		let sourcePages = scan.capturesArray
		let sourceFormat = UIGraphicsImageRendererFormat(); sourceFormat.scale = 1
		let darkPage = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32), format: sourceFormat).image { renderer in
			UIColor(white: 0.2, alpha: 1).setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
		}
		for page in sourcePages { page.imageData = darkPage.jpegData(compressionQuality: 1) }
		try ScanTestFixture(context: context).setLines([("Front text", CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1))], on: sourcePages[0])
		try ScanTestFixture(context: context).setLines([("Back text", CGRect(x: 0.3, y: 0.6, width: 0.3, height: 0.1))], on: sourcePages[1])
		let sourceBytes = sourcePages.map(\.imageData)
		let sourceCount = scan.capturesArray.count
		let service = ScanExportService(access: access)
		var pagesRequest = makeIdentityRequest(scan, kind: .jpeg, layout: .pages)
		pagesRequest.options.paper = .a4
		pagesRequest.options.quality = .sharp
		let pagesArtifact = try await service.prepare(pagesRequest, grant: grant, context: context) { _, _ in }
		let pagesSafeURLs = try service.identityPreviewURLs(for: pagesArtifact, grant: grant, context: context)
		XCTAssertEqual(pagesArtifact.pageCount, 2)
		XCTAssertEqual(pagesSafeURLs.count, 2)
		let expectedWidth = Int(ScanExportQuality.sharp.maxWidth)
		let expectedHeight = Int((CGFloat(expectedWidth) * ScanA4.size.height / ScanA4.size.width).rounded())
		for (url, outputURL) in zip(pagesSafeURLs, pagesArtifact.urls) {
			let safeBytes = try Data(contentsOf: url)
			XCTAssertEqual(safeBytes, try Data(contentsOf: outputURL))
			let image = try XCTUnwrap(UIImage(contentsOfFile: url.path)?.cgImage)
			XCTAssertEqual(image.width, expectedWidth)
			XCTAssertEqual(image.height, expectedHeight)
			XCTAssertTrue(pixelIsLight(image, atVisionPoint: CGPoint(x: 0.5, y: 0.02)), "A4 padding must be white")
			XCTAssertTrue(pixelIsDark(image, atVisionPoint: CGPoint(x: 0.5, y: 0.5)), "the center must contain the source page")
		}
		let pageAttachment = XCTAttachment(contentsOfFile: pagesSafeURLs[0])
		pageAttachment.name = "task6-synthetic-pages-a4-safe.jpg"; pageAttachment.lifetime = .keepAlways; add(pageAttachment)
		let savedPages = try service.saveIdentityCopy(from: pagesArtifact, title: "安全逐页副本", grant: grant, context: context)
		XCTAssertEqual(savedPages.capturesArray.count, 2)
		XCTAssertEqual(savedPages.capturesArray.map { $0.imageData ?? Data() }, try pagesSafeURLs.map { try Data(contentsOf: $0) })
		service.release(pagesArtifact)

		var mergedRequest = makeIdentityRequest(scan, kind: .pdf, layout: .frontBack)
		mergedRequest.options.paper = .a4
		mergedRequest.options.quality = .sharp
		let mergedArtifact = try await service.prepare(mergedRequest, grant: grant, context: context) { _, _ in }
		defer { service.release(mergedArtifact) }
		XCTAssertEqual(mergedArtifact.pageCount, 1)
		let mergedSafeURLs = try service.identityPreviewURLs(for: mergedArtifact, grant: grant, context: context)
		XCTAssertEqual(mergedSafeURLs.count, 1)
		let mergedImage = try XCTUnwrap(UIImage(contentsOfFile: mergedSafeURLs[0].path)?.cgImage)
		XCTAssertEqual(mergedImage.width, expectedWidth)
		XCTAssertEqual(mergedImage.height, expectedHeight)
		XCTAssertTrue(pixelIsLight(mergedImage, atVisionPoint: CGPoint(x: 0.01, y: 0.2)), "front/back A4 side padding must be white")
		XCTAssertTrue(pixelIsDark(mergedImage, atVisionPoint: CGPoint(x: 0.5, y: 0.2)), "the composed front must be inside the A4 page")
		let pdf = try XCTUnwrap(PDFDocument(url: try XCTUnwrap(mergedArtifact.urls.first)))
		XCTAssertEqual(pdf.pageCount, 1)
		XCTAssertEqual(try XCTUnwrap(pdf.page(at: 0)?.bounds(for: .mediaBox).width), ScanA4.size.width, accuracy: 0.01)
		XCTAssertEqual(try XCTUnwrap(pdf.page(at: 0)?.bounds(for: .mediaBox).height), ScanA4.size.height, accuracy: 0.01)
		XCTAssertTrue((pdf.string ?? "").contains("Front text"))
		XCTAssertTrue((pdf.string ?? "").contains("Back text"))
		let pdfAttachment = XCTAttachment(contentsOfFile: try XCTUnwrap(mergedArtifact.urls.first))
		pdfAttachment.name = "task6-synthetic-frontback-a4.pdf"; pdfAttachment.lifetime = .keepAlways; add(pdfAttachment)
		let savedMerged = try service.saveIdentityCopy(from: mergedArtifact, title: "安全合页副本", grant: grant, context: context)
		XCTAssertEqual(savedMerged.capturesArray.count, 1)
		XCTAssertEqual(savedMerged.capturesArray[0].imageData, try Data(contentsOf: mergedSafeURLs[0]))
		let mergedRows = savedMerged.capturesArray[0].recognizedItemsArray
		XCTAssertEqual(mergedRows.map(\.transcript), ["Front text", "Back text"])
		XCTAssertEqual(mergedRows[0].boxX, 0.294, accuracy: 0.02)
		XCTAssertGreaterThan(mergedRows[0].boxY, mergedRows[1].boxY)
		XCTAssertEqual(sourcePages.map(\.imageData), sourceBytes)
		XCTAssertEqual(scan.capturesArray.count, sourceCount)
	}

	func testTaggedIdentityNumberRequiresABoundedToken() {
		let digits = "00000020000101999"
		let labeled = "公民身份号码："
		for text in [
			"\(labeled)\(digits)9",
			"\(labeled)\(digits)X",
			"公民身份号码: \(digits)X 2028",
			"证件号码\(digits)x已核对",
			"\(labeled)００００００２００００１０１９９９ｘ",
			"\(labeled)000000 20000101 9999",
			"身份证号码: 000000-20000101-999X",
			"公民身份 号码：００００００－２００００１０１–９９９ ｘ",
			"6222 0202-0000 1234",
			"卡号：6222 0212 3456 7890",
			"卡号:6222021234567890",
			"卡号：6222021234567890123",
			"账号 6222021234567890",
			"收款账号:6217000010012345678",
			"银行卡号 6217 0000 1234 5678 901",
			"帐号：６２２２０２１２３４５６７８９０",
			"账户：中国工商银行 3700012345678901234",
			"Card No. 6222 0212 3456 7890",
			"Account No.: 6222-0212-3456-7890",
			"开户行及账号：中国建设银行股份有限公司西安高新技术产业开发区支行 61001234567890123456",
			"账号1：6222021234567890"
		] {
			XCTAssertTrue(ScanImageFX.looksLikeSensitiveNumber(text), text)
		}
		for text in [
			"\(labeled)\(digits)",
			"\(labeled)\(digits)99",
			"\(labeled)A\(digits)X",
			"\(labeled)\(digits)XA",
			"\(labeled)\(digits)X１",
			"\(labeled)000000-20000101-9999-0",
			"\(labeled)1-\(digits)X",
			"\(labeled)\(digits)X-1",
			"\(labeled)\(digits)X - 1",
			"订单流水：000000 20000101 9999",
			"订单流水编号 000000\n20000101-9999",
			"日期 2026年8月15日",
			"合计 1234.56",
			"电话：138 1234 5678",
			"联系电话 029-88881234 / 13812345678",
			"账号 13812345678",
			"账户余额 1234.56 元",
			"卡号后四位 1234",
			"发票号码：25117000000123456789",
			"开票日期：2026年08月15日 金额 12345.00"
		] {
			XCTAssertFalse(ScanImageFX.looksLikeSensitiveNumber(text), text)
		}
	}

	func testIdentityA4VisiblePixelsSavedOCRAndPDFGlyphStayAlignedAcrossReexport() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 2)
		let pages = scan.capturesArray
		let safeBox = CGRect(x: 0.12, y: 0.70, width: 0.48, height: 0.08)
		let descenderBox = CGRect(x: 0.12, y: 0.56, width: 0.70, height: 0.08)
		let secretBox = CGRect(x: 0.12, y: 0.42, width: 0.67, height: 0.09)
		let mixedBox = CGRect(x: 0.12, y: 0.20, width: 0.62, height: 0.08)
		let labels = ["ASYMMETRIC FRONT", "ASYMMETRIC BACK"]
		let extraLabels = [["lowercase front gap gyp", "混排票据前 Ab3"], ["lowercase back gap gyp", "混排票据后 Ab3"]]
		let secrets = ["000000200001019999", "000000-20000101-999X"]
		let sensitiveRows = secrets.map { "证件号码：\($0)" }
		for index in pages.indices {
			let format = UIGraphicsImageRendererFormat(); format.scale = 1
			let image = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 800), format: format).image { renderer in
				UIColor.white.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 1200, height: 800))
				let font = UIFont.systemFont(ofSize: 48, weight: .bold)
				let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.black]
				for (text, box) in [(labels[index], safeBox), (extraLabels[index][0], descenderBox), (extraLabels[index][1], mixedBox), (sensitiveRows[index], secretBox)] {
					let drawingRect = CGRect(x: box.minX * 1200, y: (1 - box.maxY) * 800, width: box.width * 1200, height: box.height * 800)
					(text as NSString).draw(in: drawingRect, withAttributes: attributes)
				}
			}
			pages[index].imageData = try XCTUnwrap(image.jpegData(compressionQuality: 1))
			try ScanTestFixture(context: context).setLines([(labels[index], safeBox), (extraLabels[index][0], descenderBox), (extraLabels[index][1], mixedBox), (sensitiveRows[index], secretBox)], on: pages[index])
		}
		let service = ScanExportService(access: access)
		for layout in [ScanIdentityLayout.pages, .frontBack] {
			for turns in Int16(0)...3 {
				var request = makeIdentityRequest(scan, kind: .pdf, layout: layout)
				if layout == .pages {
					request.pages = [ScanPageReference(scanID: scan.id!, pageID: pages[0].id!)]
					request.manualReviewRevisions = [pages[0].id!: Int64(pages[0].contentRevision)]
					request.redactions = [ScanRedactionPlan(pageID: pages[0].id!, manualRects: [], excludedAutomaticItemIDs: [])]
				}
				request.additionalQuarterTurns = Dictionary(uniqueKeysWithValues: request.pages.map { ($0.pageID, turns) })
				request.options.paper = .a4; request.options.quality = .sharp
				let artifact = try await service.prepare(request, grant: grant, context: context) { _, _ in }
				defer { service.release(artifact) }
				let safeURL = try XCTUnwrap(service.identityPreviewURLs(for: artifact, grant: grant, context: context).first)
				let safeImage = try XCTUnwrap(UIImage(contentsOfFile: safeURL.path)?.cgImage)
				let saved = try service.saveIdentityCopy(from: artifact, title: "非对称文字定位副本", grant: grant, context: context)
				let savedRows = saved.capturesArray[0].recognizedItemsArray
				XCTAssertEqual(saved.capturesArray.count, 1, "layout \(layout) turns \(turns)")
				for secret in secrets {
					XCTAssertFalse(savedRows.contains { $0.transcript?.contains(secret) == true }, "sensitive OCR stays out of the safe layer; layout \(layout), turns \(turns)")
				}
				let pdf = try XCTUnwrap(PDFDocument(url: try XCTUnwrap(artifact.urls.first)))
				let pdfPage = try XCTUnwrap(pdf.page(at: 0))
				var pageEvidence: [[String: Any]] = []
				for sourceIndex in request.pages.indices {
					let rowIndex = layout == .pages ? 0 : sourceIndex
					let label = labels[rowIndex]
					let secret = secrets[rowIndex]
					let visibleLabels = [label] + extraLabels[rowIndex]
					for visibleLabel in visibleLabels {
						let savedText = try XCTUnwrap(savedRows.first { $0.transcript == visibleLabel }, "saved OCR label missing: \(visibleLabel), layout \(layout), turns \(turns)")
						let savedBox = CGRect(x: savedText.boxX, y: savedText.boxY, width: savedText.boxWidth, height: savedText.boxHeight)
						XCTAssertTrue(regionHasDarkPixels(safeImage, normalizedVisionRect: savedBox), "visible source words align with saved OCR: \(visibleLabel), layout \(layout), turns \(turns)")
						let selection = try XCTUnwrap(pdf.findString(visibleLabel, withOptions: []).first, "PDF safe text missing: \(visibleLabel), layout \(layout), turns \(turns)")
						XCTAssertEqual(selection.string, visibleLabel, "PDFKit should identify only the matching row")
						let selectionBounds = selection.bounds(for: pdfPage)
						XCTAssertFalse(selectionBounds.isNull, "PDFKit must return a selection bound: \(visibleLabel)")
						pageEvidence.append([
							"text": visibleLabel,
							"safeOCRUnitRect": rectJSON(savedBox),
							"expectedPDFRect": rectJSON(CGRect(x: savedBox.minX * ScanA4.size.width, y: savedBox.minY * ScanA4.size.height, width: savedBox.width * ScanA4.size.width, height: savedBox.height * ScanA4.size.height)),
							"pdfKitSelection": pdfSelectionGeometryMetadata(selection, page: pdfPage)
						])
					}
					let secretBox = finalA4Box(sourceRect: secretBox, quarterTurns: turns, layout: layout, side: sourceIndex)
					XCTAssertTrue(pixelIsDark(safeImage, atVisionPoint: CGPoint(x: secretBox.midX, y: secretBox.midY)), "number mask pixel is black: \(secret), layout \(layout), turns \(turns)")
				XCTAssertTrue(pdf.findString(secret, withOptions: []).isEmpty, "sensitive number is not extractable from PDF: \(secret), layout \(layout), turns \(turns)")
			}
				let json = try JSONSerialization.data(withJSONObject: ["layout": layout == .pages ? "pages" : "frontBack", "quarterTurns": turns, "sourcePages": pageEvidence], options: [.prettyPrinted, .sortedKeys])
				let evidenceAttachment = XCTAttachment(data: json, uniformTypeIdentifier: "public.json"); evidenceAttachment.name = "task6-multiline-\(layout)-turn\(turns)-ocr-rects.json"; evidenceAttachment.lifetime = .keepAlways; add(evidenceAttachment)
				let jpegAttachment = XCTAttachment(contentsOfFile: safeURL); jpegAttachment.name = "task6-asymmetric-\(layout)-turn\(turns)-a4-safe.jpg"; jpegAttachment.lifetime = .keepAlways; add(jpegAttachment)
				let pdfAttachment = XCTAttachment(contentsOfFile: try XCTUnwrap(artifact.urls.first)); pdfAttachment.name = "task6-asymmetric-\(layout)-turn\(turns)-a4.pdf"; pdfAttachment.lifetime = .keepAlways; add(pdfAttachment)
				if layout == .frontBack && (turns == 1 || turns == 3) {
					let savedGrant = try await access.authorize(scans: [saved], reason: "verify identity re-export")
					var reexportRequest = makeIdentityRequest(saved, kind: .pdf, layout: .pages)
					reexportRequest.options.paper = .a4; reexportRequest.options.quality = .sharp
					var reexportJPEGRequest = reexportRequest
					reexportJPEGRequest.kind = .jpeg
					let reexport = try await service.prepare(reexportRequest, grant: savedGrant, context: context) { _, _ in }
					defer { service.release(reexport) }
					let reexportJPEG = try await service.prepare(reexportJPEGRequest, grant: savedGrant, context: context) { _, _ in }
					defer { service.release(reexportJPEG) }
					let reexportURL = try XCTUnwrap(service.identityPreviewURLs(for: reexport, grant: savedGrant, context: context).first)
					let reexportImage = try XCTUnwrap(UIImage(contentsOfFile: reexportURL.path)?.cgImage)
					let reexportSaved = try service.saveIdentityCopy(from: reexport, title: "再次导出", grant: savedGrant, context: context)
					let reexportPDF = try XCTUnwrap(PDFDocument(url: try XCTUnwrap(reexport.urls.first)))
					let reexportPDFPage = try XCTUnwrap(reexportPDF.page(at: 0))
					var reexportEvidence: [[String: Any]] = []
					for label in labels + extraLabels.flatMap({ $0 }) {
						let savedRow = try XCTUnwrap(savedRows.first { $0.transcript == label })
						let stableRow = try XCTUnwrap(reexportSaved.capturesArray[0].recognizedItemsArray.first { $0.transcript == label })
						XCTAssertEqual(stableRow.boxX, savedRow.boxX, accuracy: 0.002)
						XCTAssertEqual(stableRow.boxY, savedRow.boxY, accuracy: 0.002)
						XCTAssertEqual(stableRow.boxWidth, savedRow.boxWidth, accuracy: 0.002)
						XCTAssertEqual(stableRow.boxHeight, savedRow.boxHeight, accuracy: 0.002)
						XCTAssertTrue(regionHasDarkPixels(reexportImage, normalizedVisionRect: CGRect(x: stableRow.boxX, y: stableRow.boxY, width: stableRow.boxWidth, height: stableRow.boxHeight)))
						let selection = try XCTUnwrap(reexportPDF.findString(label, withOptions: []).first)
						XCTAssertEqual(selection.string, label, "re-export PDFKit should identify only \(label)")
						reexportEvidence.append([
							"text": label,
							"safeOCRUnitRect": rectJSON(CGRect(x: stableRow.boxX, y: stableRow.boxY, width: stableRow.boxWidth, height: stableRow.boxHeight)),
							"expectedPDFRect": rectJSON(CGRect(x: stableRow.boxX * ScanA4.size.width, y: stableRow.boxY * ScanA4.size.height, width: stableRow.boxWidth * ScanA4.size.width, height: stableRow.boxHeight * ScanA4.size.height)),
							"pdfKitSelection": pdfSelectionGeometryMetadata(selection, page: reexportPDFPage)
						])
					}
					for secret in secrets { XCTAssertTrue(reexportPDF.findString(secret, withOptions: []).isEmpty) }
					let reexportJSON = try JSONSerialization.data(withJSONObject: ["layout": "frontBack", "quarterTurns": turns, "savedCopyAdditionalQuarterTurns": 0, "sourcePages": reexportEvidence], options: [.prettyPrinted, .sortedKeys])
					let reexportJSONAttachment = XCTAttachment(data: reexportJSON, uniformTypeIdentifier: "public.json"); reexportJSONAttachment.name = "task6-reexport-frontBack-turn\(turns)-ocr-rects.json"; reexportJSONAttachment.lifetime = .keepAlways; add(reexportJSONAttachment)
					let reexportPDFAttachment = XCTAttachment(contentsOfFile: try XCTUnwrap(reexport.urls.first)); reexportPDFAttachment.name = "task6-reexport-frontBack-turn\(turns)-a4.pdf"; reexportPDFAttachment.lifetime = .keepAlways; add(reexportPDFAttachment)
					let reexportJPEGAttachment = XCTAttachment(contentsOfFile: try XCTUnwrap(reexportJPEG.urls.first)); reexportJPEGAttachment.name = "task6-reexport-frontBack-turn\(turns)-a4.jpg"; reexportJPEGAttachment.lifetime = .keepAlways; add(reexportJPEGAttachment)
				}
			}
		}
	}

	func testLegacyPDFTextSelectionsMapWholeNonSquareOCRRows() throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		let lines: [(String, CGRect)] = [
			("lowercase gap gyp", CGRect(x: 0.12, y: 0.72, width: 0.65, height: 0.10)),
			("混排票据 Ab3", CGRect(x: 0.12, y: 0.38, width: 0.62, height: 0.09))
		]
		let format = UIGraphicsImageRendererFormat(); format.scale = 1
		let image = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 800), format: format).image { renderer in
			UIColor.white.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 1200, height: 800))
			let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 48), .foregroundColor: UIColor.black]
			for (text, box) in lines {
				let rect = CGRect(x: box.minX * 1200, y: (1 - box.maxY) * 800, width: box.width * 1200, height: box.height * 800)
				(text as NSString).draw(in: rect, withAttributes: attributes)
			}
		}
		page.imageData = try XCTUnwrap(image.jpegData(compressionQuality: 1))
		try ScanTestFixture(context: context).setLines(lines, on: page)
		let pdf = try XCTUnwrap(scan.pdfData(options: ScanExportOptions()), "legacy Scan.pdfData must still produce a PDF")
		let document = try XCTUnwrap(PDFDocument(data: pdf))
		let pdfPage = try XCTUnwrap(document.page(at: 0))
		XCTAssertEqual(document.pageCount, 1)
		for (text, box) in lines {
			let selection = try XCTUnwrap(document.findString(text, withOptions: []).first)
			let bounds = selection.bounds(for: pdfPage)
			let expected = CGRect(x: box.minX * 1200, y: box.minY * 800, width: box.width * 1200, height: box.height * 800)
			XCTAssertLessThanOrEqual(abs(bounds.minX - expected.minX), 2, "legacy x: \(text)")
			XCTAssertLessThanOrEqual(abs(bounds.minY - expected.minY), 8, "legacy y: \(text)")
			XCTAssertLessThanOrEqual(abs(bounds.width - expected.width), 2, "legacy width: \(text)")
			XCTAssertLessThanOrEqual(abs(bounds.height - expected.height), 8, "legacy height: \(text)")
		}
		let attachment = XCTAttachment(data: pdf, uniformTypeIdentifier: "com.adobe.pdf")
		attachment.name = "task6-legacy-nonsquare-ascent-descent.pdf"
		attachment.lifetime = .keepAlways
		add(attachment)
	}

	func testPDFInvisibleTextSingleLineBoundsAcrossFontMetrics() throws {
		let cases: [(String, CGRect)] = [
			("ASYMMETRIC FRONT", CGRect(x: 140.464, y: 101.016, width: 44.896, height: 404.064)),
			("lowercase gap gyp", CGRect(x: 219.032, y: 101.016, width: 44.896, height: 589.26)),
			("混排票据前 Ab3", CGRect(x: 421.064, y: 101.016, width: 44.896, height: 521.916)),
			("lowercase gap gyp", CGRect(x: 40, y: 100, width: 300, height: 36))
		]
		for (index, item) in cases.enumerated() {
			let data = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: ScanA4.size)).pdfData { renderer in
				renderer.beginPage()
				let context = renderer.cgContext
				context.saveGState()
				context.translateBy(x: 0, y: ScanA4.size.height)
				context.scaleBy(x: 1, y: -1)
				ScanPDFInvisibleText.draw(item.0, in: item.1, context: context)
				context.restoreGState()
			}
			let document = try XCTUnwrap(PDFDocument(data: data))
			let page = try XCTUnwrap(document.page(at: 0))
			let selection = try XCTUnwrap(document.findString(item.0, withOptions: []).first)
			XCTAssertEqual(selection.string, item.0)
			let actual = selection.bounds(for: page)
			XCTAssertLessThanOrEqual(abs(actual.minX - item.1.minX), 2, "single-line x: \(item.0)")
			XCTAssertLessThanOrEqual(abs(actual.minY - item.1.minY), 8, "single-line y: \(item.0)")
			XCTAssertLessThanOrEqual(abs(actual.width - item.1.width), 2, "single-line width: \(item.0)")
			XCTAssertLessThanOrEqual(abs(actual.height - item.1.height), 8, "single-line height: \(item.0), actual=\(NSCoder.string(for: actual)), expected=\(NSCoder.string(for: item.1))")
			let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "com.adobe.pdf")
			attachment.name = "task6-helper-single-line-\(index).pdf"
			attachment.lifetime = .keepAlways
			add(attachment)
		}
	}

	func testIdentitySingleLinePDFBoundsAcrossServiceLayoutRotationAndReexport() async throws {
		let (scan, context, access, baseGrant) = try await makeSource(pageCount: 2)
		let pages = scan.capturesArray
		let secrets = ["1234567890123456", "9876543210987654"]
		let secretBox = CGRect(x: 0.15, y: 0.18, width: 0.68, height: 0.09)
		let cases: [(String, CGRect)] = [
			("ASYMMETRIC FRONT", CGRect(x: 0.12, y: 0.70, width: 0.48, height: 0.08)),
			("lowercase gap gyp", CGRect(x: 0.12, y: 0.70, width: 0.68, height: 0.10)),
			("混排票据前 Ab3", CGRect(x: 0.12, y: 0.70, width: 0.66, height: 0.10))
		]
		let service = ScanExportService(access: access)

		for layout in [ScanIdentityLayout.pages, .frontBack] {
			for turns in Int16(0)...3 {
				let targetSides = layout == .pages ? [0] : [0, 1]
				for targetSide in targetSides {
					for (caseIndex, textCase) in cases.enumerated() {
						let selectedSideIndices = layout == .pages ? [targetSide] : [0, 1]
						for sourceSide in selectedSideIndices {
							for item in pages[sourceSide].recognizedItemsArray { context.delete(item) }
							let format = UIGraphicsImageRendererFormat(); format.scale = 1
							let image = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 800), format: format).image { renderer in
								UIColor.white.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 1200, height: 800))
								let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 48), .foregroundColor: UIColor.black]
								let visibleText = sourceSide == targetSide ? textCase.0 : nil
								for (text, box) in [(visibleText, textCase.1), (Optional(secrets[sourceSide]), secretBox)] {
									guard let text else { continue }
									let rect = CGRect(x: box.minX * 1200, y: (1 - box.maxY) * 800, width: box.width * 1200, height: box.height * 800)
									(text as NSString).draw(in: rect, withAttributes: attributes)
								}
							}
							pages[sourceSide].imageData = try XCTUnwrap(image.jpegData(compressionQuality: 1))
							pages[sourceSide].imageRevision += 1
							pages[sourceSide].contentRevision += 1
							try context.save()
							var lines: [(String, CGRect)] = [(secrets[sourceSide], secretBox)]
							if sourceSide == targetSide { lines.insert((textCase.0, textCase.1), at: 0) }
							try ScanTestFixture(context: context).setLines(lines, on: pages[sourceSide])
						}

					var request = makeIdentityRequest(scan, kind: .pdf, layout: layout)
					if layout == .pages {
						request.pages = [ScanPageReference(scanID: scan.id!, pageID: pages[targetSide].id!)]
						request.redactions = [ScanRedactionPlan(pageID: pages[targetSide].id!, manualRects: [], excludedAutomaticItemIDs: [])]
					}
					request.additionalQuarterTurns = Dictionary(uniqueKeysWithValues: request.pages.map { ($0.pageID, turns) })
					request.manualReviewRevisions = Dictionary(uniqueKeysWithValues: request.pages.map { ref in
						(ref.pageID, Int64(pages.first(where: { $0.id == ref.pageID })!.contentRevision))
					})
					request.options.paper = .a4
					request.options.quality = .sharp
					request.redactions = request.pages.map { ScanRedactionPlan(pageID: $0.pageID, manualRects: [], excludedAutomaticItemIDs: []) }
					let artifact = try await service.prepare(request, grant: baseGrant, context: context) { _, _ in }
					defer { service.release(artifact) }
					let safeURL = try XCTUnwrap(service.identityPreviewURLs(for: artifact, grant: baseGrant, context: context).first)
					let safeImage = try XCTUnwrap(UIImage(contentsOfFile: safeURL.path)?.cgImage)
					let saved = try service.saveIdentityCopy(from: artifact, title: "单行隔离副本", grant: baseGrant, context: context)
					let savedRows = saved.capturesArray[0].recognizedItemsArray
					XCTAssertEqual(savedRows.count, 1, "exactly one normal searchable OCR row; layout \(layout), turns \(turns), side \(targetSide), text \(textCase.0)")
					let savedText = try XCTUnwrap(savedRows.first { $0.transcript == textCase.0 })
					let savedBox = CGRect(x: savedText.boxX, y: savedText.boxY, width: savedText.boxWidth, height: savedText.boxHeight)
					XCTAssertTrue(regionHasDarkPixels(safeImage, normalizedVisionRect: savedBox), "single visible line remains in safe OCR region")
					let safePDF = try XCTUnwrap(PDFDocument(url: try XCTUnwrap(artifact.urls.first)))
					let safePDFPage = try XCTUnwrap(safePDF.page(at: 0))
					for secret in secrets { XCTAssertTrue(safePDF.findString(secret, withOptions: []).isEmpty, "all side numbers remain unsearchable") }
					let selection = try XCTUnwrap(safePDF.findString(textCase.0, withOptions: []).first)
					assertPDFSelection(selection, page: safePDFPage, expected: CGRect(x: savedBox.minX * ScanA4.size.width, y: savedBox.minY * ScanA4.size.height, width: savedBox.width * ScanA4.size.width, height: savedBox.height * ScanA4.size.height), label: "service \(layout), turns \(turns), side \(targetSide), text \(textCase.0)")
					let maskRect = finalA4Box(sourceRect: secretBox, quarterTurns: turns, layout: layout, side: targetSide)
					let maskPoint = CGPoint(x: maskRect.midX, y: maskRect.midY)
					XCTAssertTrue(pixelIsDark(safeImage, atVisionPoint: maskPoint), "sensitive number is blacked out, layout \(layout), turns \(turns), side \(targetSide)")

					let savedGrant = try await access.authorize(scans: [saved], reason: "verify isolated one-line A4 re-export")
					var reexportRequest = makeIdentityRequest(saved, kind: .pdf, layout: .pages)
					reexportRequest.options.paper = .a4; reexportRequest.options.quality = .sharp
					var reexportJPEGRequest = reexportRequest
					reexportJPEGRequest.kind = .jpeg
					let reexport = try await service.prepare(reexportRequest, grant: savedGrant, context: context) { _, _ in }
					defer { service.release(reexport) }
					let reexportJPEG = try await service.prepare(reexportJPEGRequest, grant: savedGrant, context: context) { _, _ in }
					defer { service.release(reexportJPEG) }
					let reexportSafeURL = try XCTUnwrap(service.identityPreviewURLs(for: reexportJPEG, grant: savedGrant, context: context).first)
					let reexportSafeImage = try XCTUnwrap(UIImage(contentsOfFile: reexportSafeURL.path)?.cgImage)
					let reexportSaved = try service.saveIdentityCopy(from: reexport, title: "单行再次导出", grant: savedGrant, context: context)
					let reexportText = try XCTUnwrap(reexportSaved.capturesArray[0].recognizedItemsArray.first { $0.transcript == textCase.0 })
					let reexportBox = CGRect(x: reexportText.boxX, y: reexportText.boxY, width: reexportText.boxWidth, height: reexportText.boxHeight)
					XCTAssertEqual(reexportBox.minX, savedBox.minX, accuracy: 0.002)
					XCTAssertEqual(reexportBox.minY, savedBox.minY, accuracy: 0.002)
					XCTAssertEqual(reexportBox.width, savedBox.width, accuracy: 0.002)
					XCTAssertEqual(reexportBox.height, savedBox.height, accuracy: 0.002)
					XCTAssertTrue(regionHasDarkPixels(reexportSafeImage, normalizedVisionRect: reexportBox), "re-exported visible text stays within its safe OCR rect")
					let reexportPDF = try XCTUnwrap(PDFDocument(url: try XCTUnwrap(reexport.urls.first)))
					let reexportPDFPage = try XCTUnwrap(reexportPDF.page(at: 0))
					let reexportSelection = try XCTUnwrap(reexportPDF.findString(textCase.0, withOptions: []).first)
					assertPDFSelection(reexportSelection, page: reexportPDFPage, expected: CGRect(x: reexportBox.minX * ScanA4.size.width, y: reexportBox.minY * ScanA4.size.height, width: reexportBox.width * ScanA4.size.width, height: reexportBox.height * ScanA4.size.height), label: "re-export \(layout), turns \(turns), side \(targetSide), text \(textCase.0)")
					for secret in secrets { XCTAssertTrue(reexportPDF.findString(secret, withOptions: []).isEmpty) }

					if caseIndex == 0 && targetSide == 0 && (turns == 1 || turns == 3) {
					let pdfAttachment = XCTAttachment(contentsOfFile: try XCTUnwrap(artifact.urls.first)); pdfAttachment.name = "task6-isolated-\(layout)-turn\(turns)-a4.pdf"; pdfAttachment.lifetime = .keepAlways; add(pdfAttachment)
					let jpegArtifactRequest = request
					var jpegRequest = jpegArtifactRequest; jpegRequest.kind = .jpeg
					let jpegArtifact = try await service.prepare(jpegRequest, grant: baseGrant, context: context) { _, _ in }
					defer { service.release(jpegArtifact) }
					let jpegAttachment = XCTAttachment(contentsOfFile: try XCTUnwrap(jpegArtifact.urls.first)); jpegAttachment.name = "task6-isolated-\(layout)-turn\(turns)-a4.jpg"; jpegAttachment.lifetime = .keepAlways; add(jpegAttachment)
					let reexportAttachment = XCTAttachment(contentsOfFile: try XCTUnwrap(reexport.urls.first)); reexportAttachment.name = "task6-isolated-reexport-\(layout)-turn\(turns)-a4.pdf"; reexportAttachment.lifetime = .keepAlways; add(reexportAttachment)
					let reexportJPEGAttachment = XCTAttachment(contentsOfFile: try XCTUnwrap(reexportJPEG.urls.first)); reexportJPEGAttachment.name = "task6-isolated-reexport-\(layout)-turn\(turns)-a4.jpg"; reexportJPEGAttachment.lifetime = .keepAlways; add(reexportJPEGAttachment)
				}
				}
			}
		}
	}
	}

	func testExportRejectsMissingOrDuplicatePageIDsBeforeSelectionAndReview() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 2)
		let pages = scan.capturesArray
		let service = ScanExportService(access: access)
		var request = makeIdentityRequest(scan, kind: .jpeg, layout: .pages)
		request.pages.removeLast()
		let ref = request.pages[0]
		XCTAssertThrowsError(try ScanExportRequest.validatedReferences(for: scan, selection: [ref, ref]))
		var review = ScanIdentityReviewState()
		review.confirmPurpose()
		review.recordReviewedPages([(ref.pageID, 1), (ref.pageID, 2)])
		XCTAssertTrue(review.manualReviewRevisions.isEmpty)
		XCTAssertFalse(review.watermarkConfirmed)
		let artifact = try await service.prepare(request, grant: grant, context: context) { _, _ in }
		defer { service.release(artifact) }
		for id in [nil, pages[0].id] {
			pages[1].id = id
			try context.save()
			XCTAssertThrowsError(try ScanExportRequest.validatedReferences(for: scan, selection: request.pages))
			XCTAssertThrowsError(try service.identityPreviewURLs(for: artifact, grant: grant, context: context))
			await XCTAssertThrowsErrorAsync { try await service.prepare(request, grant: grant, context: context) { _, _ in } }
		}
	}

	func testSoftDeletedDuplicateAllowsNewExportsButCannotReplaceAnExistingPreview() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 2)
		let pages = scan.capturesArray
		pages[1].id = pages[0].id
		pages[1].order = pages[0].order
		pages[1].deletedAt = Date()
		try context.save()
		let service = ScanExportService(access: access)
		let request = makeIdentityRequest(scan, kind: .jpeg, layout: .pages)
		let original = try await service.prepare(request, grant: grant, context: context) { _, _ in }
		defer { service.release(original) }
		try service.validate(original, grant: grant, context: context)
		pages[0].deletedAt = Date()
		pages[1].deletedAt = nil
		try context.save()
		XCTAssertThrowsError(try service.identityPreviewURLs(for: original, grant: grant, context: context))
		XCTAssertThrowsError(try service.validateForFolderSave(original, fileIndex: 0, grant: grant, context: context))
		let replacement = try await service.prepare(request, grant: grant, context: context) { _, _ in }
		defer { service.release(replacement) }
		try service.validate(replacement, grant: grant, context: context)
	}

	func testQualityRetryRejectsAReplacedPageEvenWithTheSameUUIDAndRevision() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 2)
		let pages = scan.capturesArray
		pages[1].id = pages[0].id
		pages[1].order = pages[0].order
		pages[1].deletedAt = Date()
		try context.save()
		let service = ScanExportService(access: access)
		var request = makeIdentityRequest(scan, kind: .jpeg, layout: .pages)
		request.options.quality = .standard
		request.targetBytes = 1
		let before = exportDirectories()
		var passes = 0
		do {
			let unexpected = try await service.prepare(request, grant: grant, context: context) { _, _ in
				passes += 1
				guard passes == 1 else { return }
				pages[0].deletedAt = Date()
				pages[1].deletedAt = nil
				do { try context.save() }
				catch { XCTFail(error.localizedDescription) }
			}
			service.release(unexpected)
			XCTFail("A quality retry must remain bound to the original page")
		} catch ScanExportError.stale { }
		XCTAssertEqual(passes, 2)
		XCTAssertEqual(exportDirectories(), before)
	}

	func testIdentityLayoutRejectsWrongPageCountSnapshotAndEmptyMask() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 3)
		let service = ScanExportService(access: access)
		var request = makeIdentityRequest(scan, kind: .jpeg, layout: .frontBack)
		try await assertInvalidIdentityRequest(request, service: service, grant: grant, context: context)
		request.pages = Array(request.pages.prefix(2))
		request.manualReviewRevisions[request.pages[0].pageID] = -1
		request.redactions = [ScanRedactionPlan(pageID: request.pages[0].pageID, manualRects: [CGRect(x: 0.2, y: 0.2, width: 0, height: 0.1)], excludedAutomaticItemIDs: [])]
		request.manualReviewRevisions[request.pages[0].pageID] = Int64(scan.capturesArray[0].contentRevision)
		try await assertInvalidIdentityRequest(request, service: service, grant: grant, context: context)
		for rect in [CGRect(x: .nan, y: 0.2, width: 0.1, height: 0.1), CGRect(x: .infinity, y: 0.2, width: 0.1, height: 0.1)] {
			request.redactions = [ScanRedactionPlan(pageID: request.pages[0].pageID, manualRects: [rect], excludedAutomaticItemIDs: [])]
			try await assertInvalidIdentityRequest(request, service: service, grant: grant, context: context)
		}
		request.redactions = []
		request.manualReviewRevisions[request.pages[0].pageID] = -1
		do {
			_ = try await service.prepare(request, grant: grant, context: context) { _, _ in }
			XCTFail("identity request must not refresh a stale all-page review snapshot")
		} catch let error as ScanExportError {
			XCTAssertEqual(error.failureReason, .ocrReviewRequired)
		}
	}

	func testIdentityCopyRejectsChangedSourceLockEvenWithRenewedGrant() async throws {
		let (scan, context, access, _) = try await makeSource(pageCount: 1)
		let service = ScanExportService(access: access)
		for locked in [false, true] {
			scan.locked = locked
			try context.save()
			let initialGrant = try await access.authorize(scans: [scan], reason: "test")
			let artifact = try await service.prepare(makeIdentityRequest(scan, kind: .jpeg, layout: .pages), grant: initialGrant, context: context) { _, _ in }
			defer { service.release(artifact) }
			scan.locked = !locked
			try context.save()
			let renewed = try await access.authorize(scans: [scan], reason: "test")
			let before = try context.count(for: Scan.fetchRequest())
			XCTAssertThrowsError(try service.saveIdentityCopy(from: artifact, title: "stale copy", grant: renewed, context: context)) { error in
				guard case ScanExportError.stale = error else { return XCTFail("Expected stale, got \(error)") }
			}
			XCTAssertEqual(try context.count(for: Scan.fetchRequest()), before)
		}
	}

	func testUnmergedLockAndCategoryChangesInvalidateThePublishedArtifact() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		context.automaticallyMergesChangesFromParent = false
		let service = ScanExportService(access: access)
		let artifact = try await service.prepare(makeRequest(scan, kind: .jpeg), grant: grant, context: context) { _, _ in }
		defer { service.release(artifact) }
		let writer = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		writer.persistentStoreCoordinator = context.persistentStoreCoordinator
		let objectID = scan.objectID
		for lock in [true, false] {
			try writer.performAndWait {
				let stored = try XCTUnwrap(try writer.existingObject(with: objectID) as? Scan)
				stored.locked = lock
				if !lock { stored.scanCategory = .identity }
				try writer.save()
			}
			XCTAssertFalse(scan.locked)
			XCTAssertNotEqual(scan.scanCategory, .identity)
			XCTAssertThrowsError(try service.validate(artifact, grant: grant, context: context))
			XCTAssertThrowsError(try service.validateForFolderSave(artifact, fileIndex: 0, grant: grant, context: context))
		}
	}

	func testUnmergedPageVersionChangeInvalidatesOnlyItsIndividualJPEGAndTheFullBatch() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 2)
		context.automaticallyMergesChangesFromParent = false
		let service = ScanExportService(access: access)
		let artifact = try await service.prepare(makeRequest(scan, kind: .jpeg), grant: grant, context: context) { _, _ in }
		defer { service.release(artifact) }
		let page = scan.capturesArray[1]
		let pageID = page.objectID
		let original = page.imageRevision
		let writer = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		writer.persistentStoreCoordinator = context.persistentStoreCoordinator
		try writer.performAndWait {
			let stored = try XCTUnwrap(try writer.existingObject(with: pageID) as? ScanCapture)
			stored.imageRevision += 1
			try writer.save()
		}
		XCTAssertEqual(page.imageRevision, original)
		XCTAssertThrowsError(try service.validate(artifact, grant: grant, context: context))
		try service.validateForFolderSave(artifact, fileIndex: 0, grant: grant, context: context)
		XCTAssertThrowsError(try service.validateForFolderSave(artifact, fileIndex: 1, grant: grant, context: context))
	}

	func testIdentityCopyRejectsConcurrentSourceLockAtCommit() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		context.automaticallyMergesChangesFromParent = false
		let service = ScanExportService(access: access)
		let artifact = try await service.prepare(makeIdentityRequest(scan, kind: .jpeg, layout: .pages), grant: grant, context: context) { _, _ in }
		defer { service.release(artifact); ScanPageTransaction.beforeSaveForTesting = nil }
		let coordinator = try XCTUnwrap(context.persistentStoreCoordinator)
		let scanID = scan.objectID
		let writer = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
		writer.persistentStoreCoordinator = coordinator
		let countBefore = try context.count(for: Scan.fetchRequest())
		ScanPageTransaction.beforeSaveForTesting = {
			try writer.performAndWait {
				let source = try XCTUnwrap(try writer.existingObject(with: scanID) as? Scan)
				source.locked = true
				try writer.save()
			}
		}
		XCTAssertThrowsError(try service.saveIdentityCopy(from: artifact, title: "must not publish", grant: grant, context: context))
		ScanPageTransaction.beforeSaveForTesting = nil
		try writer.performAndWait { XCTAssertEqual(try writer.count(for: Scan.fetchRequest()), countBefore) }
	}

	func testArchiveMemberNamesRejectDrivePathsAndAllowNestedRelativePaths() throws {
		for name in ["C:/file.pdf", "C:file.pdf"] {
			XCTAssertThrowsError(try ScanExportArchive.normalizeMemberName(name))
		}
		XCTAssertEqual(try ScanExportArchive.normalizeMemberName("folder/file.pdf"), "folder/file.pdf")
	}

	func testIdentityCopyRejectsReleasedRevokedAndFailedTransactions() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		let service = ScanExportService(access: access)
		let request = makeIdentityRequest(scan, kind: .jpeg, layout: .pages)
		let released = try await service.prepare(request, grant: grant, context: context) { _, _ in }
		service.release(released)
		XCTAssertThrowsError(try service.saveIdentityCopy(from: released, title: "released", grant: grant, context: context))

		let artifact = try await service.prepare(request, grant: grant, context: context) { _, _ in }
		defer { service.release(artifact); ScanPageTransaction.beforeSaveForTesting = nil }
		let scanCountRequest = NSFetchRequest<NSFetchRequestResult>(entityName: "Scan")
		let beforeCount = try context.count(for: scanCountRequest)
		ScanPageTransaction.beforeSaveForTesting = { throw CocoaError(.fileWriteUnknown) }
		XCTAssertThrowsError(try service.saveIdentityCopy(from: artifact, title: "failed transaction", grant: grant, context: context))
		ScanPageTransaction.beforeSaveForTesting = nil
		XCTAssertEqual(try context.count(for: scanCountRequest), beforeCount)
		access.invalidate()
		XCTAssertThrowsError(try service.saveIdentityCopy(from: artifact, title: "revoked", grant: grant, context: context))
	}

	func testIdentityQuarterTurnsRotateManualMasksAndSafeOCRTogether() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		let page = scan.capturesArray[0]
		let format = UIGraphicsImageRendererFormat(); format.scale = 1
		let image = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 600), format: format).image { renderer in
			UIColor.white.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 1200, height: 600))
		}
		page.imageData = image.pngData()
		try ScanTestFixture(context: context).setLines([("Normal", CGRect(x: 0.7, y: 0.65, width: 0.2, height: 0.08)), ("1234567890123456", CGRect(x: 0.1, y: 0.15, width: 0.6, height: 0.08))], on: page)
		let revision = Int64(page.contentRevision)
		let reference = ScanPageReference(scanID: scan.id!, pageID: page.id!)
		let clippedMask = CGRect(x: -0.1, y: 0.4, width: 0.25, height: 0.1)
		let expectedMasks = [
			CGRect(x: 0, y: 0.4, width: 0.15, height: 0.1),
			CGRect(x: 0.4, y: 0.85, width: 0.1, height: 0.15),
			CGRect(x: 0.85, y: 0.5, width: 0.15, height: 0.1),
			CGRect(x: 0.5, y: 0, width: 0.1, height: 0.15)
		]
		let expectedOCR = [
			CGRect(x: 0.7, y: 0.65, width: 0.2, height: 0.08),
			CGRect(x: 0.65, y: 0.1, width: 0.08, height: 0.2),
			CGRect(x: 0.1, y: 0.27, width: 0.2, height: 0.08),
			CGRect(x: 0.27, y: 0.7, width: 0.08, height: 0.2)
		]
		let service = ScanExportService(access: access)
		for turns in Int16(0)...3 {
			var request = ScanExportRequest(pages: [reference], kind: .jpeg, options: ScanExportOptions(watermark: "TEST PURPOSE", redactDigits: true), targetBytes: nil, redactions: [ScanRedactionPlan(pageID: page.id!, manualRects: [clippedMask], excludedAutomaticItemIDs: [])], displayName: "Rotation")
			request.identityLayout = .pages
			request.additionalQuarterTurns = [page.id!: turns]
			request.manualReviewRevisions = [page.id!: revision]
			let artifact = try await service.prepare(request, grant: grant, context: context) { _, _ in }
			defer { service.release(artifact) }
			let outputURL = try XCTUnwrap(artifact.urls.first)
			let output = try XCTUnwrap(UIImage(contentsOfFile: outputURL.path)?.cgImage)
			XCTAssertEqual(output.width, turns.isMultiple(of: 2) ? 1200 : 600)
			XCTAssertEqual(output.height, turns.isMultiple(of: 2) ? 600 : 1200)
			XCTAssertTrue(pixelIsDark(output, atVisionPoint: CGPoint(x: expectedMasks[Int(turns)].midX, y: expectedMasks[Int(turns)].midY)), "clipped mask must rotate with the image, turn=\(turns)")
			let copy = try service.saveIdentityCopy(from: artifact, title: "Rotation \(turns)", grant: grant, context: context)
			let normal = try XCTUnwrap(copy.capturesArray.first?.recognizedItemsArray.first)
			XCTAssertEqual(normal.transcript, "Normal")
			XCTAssertEqual(normal.boxX, expectedOCR[Int(turns)].minX, accuracy: 0.0001)
			XCTAssertEqual(normal.boxY, expectedOCR[Int(turns)].minY, accuracy: 0.0001)
			XCTAssertEqual(normal.boxWidth, expectedOCR[Int(turns)].width, accuracy: 0.0001)
			XCTAssertEqual(normal.boxHeight, expectedOCR[Int(turns)].height, accuracy: 0.0001)
		}
	}

	func testIdentityOriginalPDFJPEGTXTOutputsAreAttached() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		let page = scan.capturesArray[0]
		try ScanTestFixture(context: context).setLines([("Safe receipt", CGRect(x: 0.2, y: 0.4, width: 0.5, height: 0.1)), ("1234567890123456", CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.1))], on: page)
		let service = ScanExportService(access: access)
		for (kind, paper) in [(ScanExportKind.pdf, ScanExportPaper.original), (.jpeg, .original), (.text, .original), (.text, .a4)] {
			var request = makeIdentityRequest(scan, kind: kind, layout: .pages)
			request.options.paper = paper
			request.pages = [ScanPageReference(scanID: scan.id!, pageID: page.id!)]
			request.manualReviewRevisions = [page.id!: Int64(page.contentRevision)]
			let artifact = try await service.prepare(request, grant: grant, context: context) { _, _ in }
			defer { service.release(artifact) }
			let url = try XCTUnwrap(artifact.urls.first)
			if kind == .text {
				let text = try String(contentsOf: url, encoding: .utf8)
				XCTAssertFalse(text.contains("1234567890123456")); XCTAssertTrue(text.contains("Safe receipt"))
			}
			let attachment = XCTAttachment(contentsOfFile: url)
			attachment.name = "task6-synthetic-\(paper.rawValue)-\(kind.rawValue)"; attachment.lifetime = .keepAlways; add(attachment)
			let safeImageAttachment = XCTAttachment(contentsOfFile: try service.identityPreviewURLs(for: artifact, grant: grant, context: context)[0])
			safeImageAttachment.name = "task6-synthetic-\(paper.rawValue)-safe-image-\(kind.rawValue).jpg"; safeImageAttachment.lifetime = .keepAlways; add(safeImageAttachment)
		}
	}

	func testCorruptSelectedPageFailsWholePDFExport() async throws {
		let (scan, context, access, grant) = try await makeSource()
		let before = exportDirectories()
		scan.capturesArray[1].imageData = Data("not an image".utf8)
		try context.save()
		let service = ScanExportService(access: access)
		do {
			_ = try await service.prepare(makeRequest(scan, kind: .pdf), grant: grant, context: context) { _, _ in }
			XCTFail("damaged page must fail the complete export")
		} catch { XCTAssertTrue(true) }
		XCTAssertEqual(exportDirectories(), before, "a failed task must leave no publishable URL")
		XCTAssertNil(scan.pdfData(options: ScanExportOptions()), "legacy PDF export must fail instead of skipping a damaged page")
	}

	func testSuppressedSensitiveCorrectionStillMasksPixelsAndOverlappingText() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		scan.scanCategory = .identity
		let page = scan.capturesArray[0]
		let number = String(repeating: "1", count: 16)
		let format = UIGraphicsImageRendererFormat()
		format.scale = 1
		page.imageData = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 800), format: format).image { renderer in
			UIColor.white.setFill()
			renderer.fill(CGRect(x: 0, y: 0, width: 600, height: 800))
			for y in [CGFloat(140), CGFloat(540)] {
				(number as NSString).draw(at: CGPoint(x: 86, y: y), withAttributes: [.font: UIFont.systemFont(ofSize: 32), .foregroundColor: UIColor.black])
			}
		}.pngData()
		let hidden = CGRect(x: 0.1, y: 0.75, width: 0.7, height: 0.1)
		let visible = CGRect(x: 0.1, y: 0.25, width: 0.7, height: 0.1)
		try ScanTestFixture(context: context).setLines([
			("Unclear", hidden), ("Unclear", visible), ("FRAGMENT", hidden),
			("PUBLIC", CGRect(x: 0.1, y: 0.5, width: 0.3, height: 0.05))
		], on: page)
		let items = page.currentOCRItems
		try ScanPageEdits(access: access).correct([(items[0], number, true), (items[1], number, false)], on: page, expectedContentRevision: page.contentRevision, grant: grant)
		XCTAssertNil(items[0].effectiveText)
		XCTAssertTrue(items[0].requiresNumberMask)
		XCTAssertTrue(scan.canRedactSensitiveNumbers)
		let service = ScanExportService(access: access)
		for kind in [ScanExportKind.jpeg, .pdf, .text] {
			var request = makeIdentityRequest(scan, kind: kind, layout: .pages)
			request.options.paper = .original
			let result = try await service.prepare(request, grant: grant, context: context) { _, _ in }
			defer { service.release(result) }
			let url = try XCTUnwrap(result.urls.first)
			let preview = try XCTUnwrap(service.identityPreviewURLs(for: result, grant: grant, context: context).first)
			let image: CGImage
			let text: String
			switch kind {
			case .jpeg:
				image = try XCTUnwrap(UIImage(contentsOfFile: url.path)?.cgImage)
				let copy = try service.saveIdentityCopy(from: result, title: "Masked", grant: grant, context: context)
				text = copy.capturesArray.flatMap(\.currentOCRItems).compactMap(\.effectiveText).joined()
			case .pdf:
				let pdf = try XCTUnwrap(PDFDocument(url: url))
				image = try XCTUnwrap(pdf.page(at: 0)?.thumbnail(of: CGSize(width: 600, height: 800), for: .mediaBox).cgImage)
				text = pdf.string ?? ""
			case .text:
				image = try XCTUnwrap(UIImage(contentsOfFile: preview.path)?.cgImage)
				text = try String(contentsOf: url, encoding: .utf8)
			}
			XCTAssertTrue(text.contains("PUBLIC"))
			XCTAssertFalse(text.contains("FRAGMENT"))
			XCTAssertFalse(text.contains(number))
			for box in [hidden, visible] {
				XCTAssertTrue(pixelIsDark(image, atVisionPoint: CGPoint(x: 0.7, y: box.midY)))
			}
		}
	}

	func testOnlyUniqueOCRRowsCanRemoveAnAutomaticMask() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		let page = scan.capturesArray[0]
		let boxes = [CGFloat(0.1), 0.3, 0.5, 0.7].map { CGRect(x: 0.1, y: $0, width: 0.7, height: 0.12) }
		try ScanTestFixture(context: context).setLines(boxes.map { (String(repeating: "1", count: 16), $0) }, on: page)
		let items = page.currentOCRItems
		let shared = try XCTUnwrap(items[0].id)
		let unique = try XCTUnwrap(items[3].id)
		items[1].id = shared
		items[2].id = nil
		try context.save()
		XCTAssertEqual(ScanRedactionPlan.uniqueItemIDs(items.compactMap(\.id)), [unique])
		let candidates = zip(items, boxes).map { ($0.0.id, $0.1) }
		XCTAssertEqual(ScanIdentityMaskGeometry.visibleAutomaticBoxes(candidates, excluding: [shared, unique]), Array(boxes.prefix(3)))
		let service = ScanExportService(access: access)
		var request = makeIdentityRequest(scan, kind: .jpeg, layout: .pages)
		request.redactions = [ScanRedactionPlan(pageID: request.pages[0].pageID, manualRects: [], excludedAutomaticItemIDs: [shared])]
		let before = exportDirectories()
		try await assertInvalidIdentityRequest(request, service: service, grant: grant, context: context)
		XCTAssertEqual(exportDirectories(), before)
		request.redactions[0].excludedAutomaticItemIDs = [unique]
		let artifact = try await service.prepare(request, grant: grant, context: context) { _, _ in }
		defer { service.release(artifact) }
		let previews = try service.identityPreviewURLs(for: artifact, grant: grant, context: context)
		for url in previews + artifact.urls {
			let image = try XCTUnwrap(UIImage(contentsOfFile: url.path)?.cgImage)
			for (index, box) in boxes.enumerated() {
				XCTAssertEqual(pixelIsDark(image, atVisionPoint: CGPoint(x: box.midX, y: box.midY)), index != 3)
			}
		}
	}

	func testInvalidHiddenNumberBoxRejectsAllImageExports() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		scan.scanCategory = .identity
		let page = scan.capturesArray[0]
		try ScanTestFixture(context: context).setLines([("Unclear", CGRect(x: 1.01, y: 0.1, width: 0.6, height: 0.2))], on: page)
		try ScanPageEdits(access: access).correct(XCTUnwrap(page.currentOCRItems.first), text: String(repeating: "1", count: 16), suppressed: true, grant: grant)
		let request = makeIdentityRequest(scan, kind: .jpeg, layout: .pages)
		XCTAssertNil(scan.pdfData(options: request.options))
		XCTAssertTrue(scan.exportImages(options: request.options).isEmpty)
		XCTAssertThrowsError(try scan.jpegFiles(options: request.options))
		let service = ScanExportService(access: access)
		do {
			let artifact = try await service.prepare(request, grant: grant, context: context) { _, _ in }
			service.release(artifact)
			XCTFail("Invalid automatic mask must stop the export")
		} catch let error as ScanExportError {
			XCTAssertEqual(error.failureReason, .invalidMask)
		}
	}

	func testTextExportOmitsOriginalNumberAfterOCRCorrection() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		let page = scan.capturesArray[0]
		try ScanTestFixture(context: context).setLines([("1234567890123456", CGRect(x: 0.15, y: 0.2, width: 0.65, height: 0.08)), ("Keep this", CGRect(x: 0.1, y: 0.7, width: 0.3, height: 0.1)), ("9876543210987654", CGRect(x: 0.15, y: 0.42, width: 0.65, height: 0.08))], on: page)
		page.recognizedItemsArray[0].correctedText = "Reference"
		page.recognizedItemsArray[2].isSuppressed = true
		page.contentRevision += 1
		try context.save()
		let (freshGrant, freshAccess) = try await grantFor(scan)
		let service = ScanExportService(access: freshAccess)
		var request = makeRequest(scan, kind: .text)
		request.options.redactDigits = true
		request.manualReviewRevisions = [try XCTUnwrap(page.id): Int64(page.contentRevision)]
		let artifact = try await service.prepare(request, grant: freshGrant, context: context) { _, _ in }
		defer { service.release(artifact) }
		let text = try String(contentsOf: try XCTUnwrap(artifact.urls.first), encoding: .utf8)
		XCTAssertFalse(text.contains("1234567890123456"))
		XCTAssertFalse(text.contains("Reference"))
		XCTAssertFalse(text.contains("9876543210987654"))
		XCTAssertTrue(text.contains("Keep this"))
	}

	func testIdentityTextExportIncludesPurposeLabelAndOmitsRedactedNumber() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		let page = try XCTUnwrap(scan.capturesArray.first)
		let originalImage = try XCTUnwrap(page.imageData)
		let originalRevision = page.contentRevision
		try ScanTestFixture(context: context).setLines([
			("1234567890123456", CGRect(x: 0.12, y: 0.3, width: 0.68, height: 0.08)),
			("Safe purpose receipt", CGRect(x: 0.1, y: 0.72, width: 0.65, height: 0.08))
		], on: page)
		let sourceRevision = page.contentRevision
		var request = makeIdentityRequest(scan, kind: .text, layout: .pages)
		request.pages = [ScanPageReference(scanID: try XCTUnwrap(scan.id), pageID: try XCTUnwrap(page.id))]
		request.manualReviewRevisions = [try XCTUnwrap(page.id): Int64(page.contentRevision)]
		request.options.watermark = "  本次办理 · 云鑫租车 · 2026-10-02  \n"
		let service = ScanExportService(access: access)
		let artifact = try await service.prepare(request, grant: grant, context: context) { _, _ in }
		defer { service.release(artifact) }

		let text = try String(contentsOf: try XCTUnwrap(artifact.urls.first), encoding: .utf8)
		XCTAssertTrue(text.contains("用途标记（文本用途，不是视觉水印）：本次办理 · 云鑫租车 · 2026-10-02"))
		XCTAssertTrue(text.contains("Safe purpose receipt"))
		XCTAssertFalse(text.contains("1234567890123456"), "An identity TXT artifact must retain redaction of sensitive OCR.")
		XCTAssertEqual(page.imageData, originalImage)
		XCTAssertEqual(page.contentRevision, sourceRevision)
		XCTAssertEqual(page.contentRevision, originalRevision, "Export preparation must not mutate the source page.")
	}

	func testIdentityCategoryCannotPrepareAnUnreviewedDirectExport() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		scan.scanCategory = .identity
		let page = try XCTUnwrap(scan.capturesArray.first)
		let originalImage = try XCTUnwrap(page.imageData)
		try ScanTestFixture(context: context).setLines([
			("1234567890123456", CGRect(x: 0.12, y: 0.3, width: 0.68, height: 0.08)),
			("Ordinary OCR row", CGRect(x: 0.1, y: 0.72, width: 0.65, height: 0.08))
		], on: page)
		let service = ScanExportService(access: access)
		let before = exportDirectories()
		do {
			let artifact = try await service.prepare(makeRequest(scan, kind: .pdf), grant: grant, context: context) { _, _ in }
			service.release(artifact)
			XCTFail("identity-category output must enter the identity review/mask editor first")
		} catch let error as ScanExportError {
			guard case .pageFailed(let reference, .ocrReviewRequired) = error,
			      reference.pageID == page.id else { XCTFail("expected the page-specific OCR review gate, got \(error)"); return }
		}
		XCTAssertEqual(exportDirectories(), before, "an unreviewed identity request must not publish or leave an artifact")
		XCTAssertEqual(page.imageData, originalImage, "review routing does not mutate the original")
	}

	func testPDFAndTextOmitOverlappingManualRedactions() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		let page = scan.capturesArray[0]
		try ScanTestFixture(context: context).setLines([("PRIVATE", CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.1)), ("PART", CGRect(x: 0.21, y: 0.21, width: 0.14, height: 0.04)), ("IAL", CGRect(x: 0.3, y: 0.22, width: 0.15, height: 0.04)), ("Visible", CGRect(x: 0.1, y: 0.7, width: 0.3, height: 0.1))], on: page)
		let ref = ScanPageReference(scanID: scan.id!, pageID: page.id!)
		let plan = ScanRedactionPlan(pageID: page.id!, manualRects: [CGRect(x: 0.18, y: 0.18, width: 0.36, height: 0.14)], excludedAutomaticItemIDs: [])
		let service = ScanExportService(access: access)
		for (kind, paper): (ScanExportKind, ScanExportPaper) in [(.text, .original), (.pdf, .original), (.pdf, .a4)] {
			var request = makeRequest(scan, kind: kind)
			request.pages = [ref]
			request.redactions = [plan]
			request.options.paper = paper
			let artifact = try await service.prepare(request, grant: grant, context: context) { _, _ in }
			defer { service.release(artifact) }
			if kind == .text {
				let value = try String(contentsOf: try XCTUnwrap(artifact.urls.first), encoding: .utf8)
				XCTAssertFalse(value.contains("PRIVATE")); XCTAssertTrue(value.contains("Visible"))
			} else {
				let pdf = try XCTUnwrap(PDFDocument(url: try XCTUnwrap(artifact.urls.first)))
				XCTAssertFalse((pdf.string ?? "").contains("PRIVATE")); XCTAssertTrue((pdf.string ?? "").contains("Visible"))
				XCTAssertTrue(pdf.findString("PART", withOptions: []).isEmpty); XCTAssertTrue(pdf.findString("IAL", withOptions: []).isEmpty)
				XCTAssertTrue(pdf.findString("PRIVATE", withOptions: []).isEmpty); XCTAssertFalse(pdf.findString("Visible", withOptions: []).isEmpty)
				XCTAssertEqual(try XCTUnwrap(pdf.page(at: 0)?.bounds(for: .mediaBox).width), paper == .a4 ? ScanA4.size.width : 32, accuracy: 1)
			}
		}
	}

	func testAutomaticAndManualRedactionMatrixAcrossPDFTextAndRotations() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		let page = scan.capturesArray[0]
		let originalNumberBox = CGRect(x: 0.08, y: 0.12, width: 0.52, height: 0.08)
		let revisedNumberBox = CGRect(x: 0.08, y: 0.3, width: 0.52, height: 0.08)
		let suppressedNumberBox = CGRect(x: 0.08, y: 0.48, width: 0.52, height: 0.08)
		let rotationSensitiveNumberBox = CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.08)
		let safeNeighborBox = CGRect(x: 0.617, y: 0.22, width: 0.04, height: 0.04)
		let safeNeighborText = "SAFE NEARBY TOKEN"
		let privateBox = CGRect(x: 0.08, y: 0.64, width: 0.32, height: 0.08)
		let leftFragmentBox = CGRect(x: 0.1, y: 0.65, width: 0.14, height: 0.035)
		let rightFragmentBox = CGRect(x: 0.22, y: 0.67, width: 0.15, height: 0.035)
		let visibleBox = CGRect(x: 0.08, y: 0.84, width: 0.55, height: 0.08)
		let format = UIGraphicsImageRendererFormat(); format.scale = 1
		let source = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 800), format: format).image { renderer in
			UIColor.white.setFill(); renderer.fill(CGRect(x: 0, y: 0, width: 600, height: 800))
		}
		page.imageData = source.pngData()
		let lines: [(String, CGRect)] = [
			("1234567890123456", originalNumberBox),
			("Reservation", revisedNumberBox),
			("5555444433332222", suppressedNumberBox),
			("1111222233334444", rotationSensitiveNumberBox),
			(safeNeighborText, safeNeighborBox),
			("PRIVATE", privateBox),
			("PAR", leftFragmentBox),
			("TIAL", rightFragmentBox),
			("Visible text", visibleBox)
		]
		try ScanTestFixture(context: context).setLines(lines, on: page)
		page.recognizedItemsArray[0].correctedText = "Reference code"
		page.recognizedItemsArray[1].correctedText = "9999888877776666"
		page.recognizedItemsArray[2].isSuppressed = true
		page.contentRevision += 1
		try context.save()
		let reference = ScanPageReference(scanID: scan.id!, pageID: page.id!)
		let plan = ScanRedactionPlan(pageID: page.id!, manualRects: [CGRect(x: 0.06, y: 0.62, width: 0.38, height: 0.12)], excludedAutomaticItemIDs: [])
		let protectedBoxes = [originalNumberBox, revisedNumberBox, suppressedNumberBox, rotationSensitiveNumberBox, privateBox]
		let forbiddenText = ["1234567890123456", "Reference code", "Reservation", "9999888877776666", "5555444433332222", "1111222233334444", "PRIVATE", "PAR", "TIAL"]
		let service = ScanExportService(access: access)

		for turns in Int16(0)...3 {
			page.rotationQuarterTurns = turns
			page.contentRevision += 1
			try context.save()
			for (kind, paper): (ScanExportKind, ScanExportPaper) in [(.text, .original), (.pdf, .original), (.pdf, .a4)] {
				var request = makeRequest(scan, kind: kind)
				request.pages = [reference]
				request.options.redactDigits = true
				request.options.paper = paper
				request.redactions = [plan]
				request.manualReviewRevisions = [try XCTUnwrap(page.id): Int64(page.contentRevision)]
				let artifact = try await service.prepare(request, grant: grant, context: context) { _, _ in }
				if kind == .text {
					defer { service.release(artifact) }
					let text = try String(contentsOf: try XCTUnwrap(artifact.urls.first), encoding: .utf8)
					for secret in forbiddenText { XCTAssertFalse(text.contains(secret), "TXT leaked \(secret), quarter-turns=\(turns)") }
					XCTAssertTrue(text.contains("Visible text"))
					XCTAssertTrue(text.contains(safeNeighborText), "TXT discarded safe neighboring OCR, quarter-turns=\(turns)")
					continue
				}
				defer { service.release(artifact) }
				let pdf = try XCTUnwrap(PDFDocument(url: try XCTUnwrap(artifact.urls.first)))
				if turns == 1 && paper == .a4 {
					let attachment = XCTAttachment(data: try Data(contentsOf: try XCTUnwrap(artifact.urls.first)), uniformTypeIdentifier: "com.adobe.pdf")
					attachment.name = "task4-fix-turn1-a4-service-pdf"
					attachment.lifetime = .keepAlways
					add(attachment)
				}
				let content = pdf.string ?? ""
				for secret in forbiddenText {
					XCTAssertFalse(content.contains(secret), "PDF string leaked \(secret), quarter-turns=\(turns), paper=\(paper)")
					XCTAssertTrue(pdf.findString(secret, withOptions: []).isEmpty, "PDF search found \(secret), quarter-turns=\(turns), paper=\(paper)")
				}
				XCTAssertTrue(content.contains("Visible text"))
				XCTAssertTrue(content.contains(safeNeighborText), "PDF discarded safe neighboring OCR, quarter-turns=\(turns), paper=\(paper)")
				XCTAssertFalse(pdf.findString(safeNeighborText, withOptions: []).isEmpty, "PDF search must retain safe neighboring OCR, quarter-turns=\(turns), paper=\(paper)")
				let visibleSelections = pdf.findString("Visible", withOptions: [.caseInsensitive])
				XCTAssertTrue(visibleSelections.first?.string?.localizedCaseInsensitiveContains("Visible") == true)
				let pdfPage = try XCTUnwrap(pdf.page(at: 0))
				let pageSelection = pdfPage.selection(for: pdfPage.bounds(for: .mediaBox))?.string ?? ""
				XCTAssertTrue(pageSelection.contains("Visible text"))
				for secret in forbiddenText { XCTAssertFalse(pageSelection.contains(secret)) }
				let thumbnail = try XCTUnwrap(pdfPage.thumbnail(of: CGSize(width: 512, height: 512), for: .mediaBox).cgImage)
				for (maskIndex, box) in protectedBoxes.enumerated() {
					let point = thumbnailPoint(for: box, quarterTurns: turns, paper: paper, imageSize: CGSize(width: 600, height: 800), pageSize: pdfPage.bounds(for: .mediaBox).size)
					XCTAssertTrue(pixelIsDark(thumbnail, atVisionPoint: point), "PDF mask \(maskIndex) misplaced, quarter-turns=\(turns), paper=\(paper)")
				}
				let safeNeighborPoint = thumbnailPoint(for: safeNeighborBox, quarterTurns: turns, paper: paper, imageSize: CGSize(width: 600, height: 800), pageSize: pdfPage.bounds(for: .mediaBox).size)
				XCTAssertTrue(pixelIsLight(thumbnail, atVisionPoint: safeNeighborPoint), "PDF over-masked safe neighboring text, quarter-turns=\(turns), paper=\(paper)")
			}

			var jpegRequest = makeRequest(scan, kind: .jpeg)
			jpegRequest.pages = [reference]
			jpegRequest.options.redactDigits = true
			jpegRequest.redactions = [plan]
			jpegRequest.manualReviewRevisions = [try XCTUnwrap(page.id): Int64(page.contentRevision)]
			let jpegArtifact = try await service.prepare(jpegRequest, grant: grant, context: context) { _, _ in }
			let jpegURL = try XCTUnwrap(jpegArtifact.urls.first)
			if turns == 1 {
				let attachment = XCTAttachment(data: try Data(contentsOf: jpegURL), uniformTypeIdentifier: "public.jpeg")
				attachment.name = "task4-fix-turn1-service-jpeg"
				attachment.lifetime = .keepAlways
				add(attachment)
			}
			let jpeg = try XCTUnwrap(UIImage(contentsOfFile: jpegURL.path)?.cgImage)
			for (maskIndex, box) in protectedBoxes.enumerated() {
				let rotated = ScanPageGeometry.rotated(box, clockwiseQuarterTurns: turns)
				XCTAssertTrue(pixelIsDark(jpeg, atVisionPoint: CGPoint(x: rotated.midX, y: rotated.midY)), "JPEG mask \(maskIndex) misplaced, quarter-turns=\(turns)")
			}
			let safeNeighbor = ScanPageGeometry.rotated(safeNeighborBox, clockwiseQuarterTurns: turns)
			XCTAssertTrue(pixelIsLight(jpeg, atVisionPoint: CGPoint(x: safeNeighbor.midX, y: safeNeighbor.midY)), "JPEG over-masked safe neighboring text, quarter-turns=\(turns)")
			let rotatedVisible = ScanPageGeometry.rotated(visibleBox, clockwiseQuarterTurns: turns)
			XCTAssertTrue(pixelIsLight(jpeg, atVisionPoint: CGPoint(x: rotatedVisible.midX, y: rotatedVisible.midY)))
			service.release(jpegArtifact)
		}
	}

	func testTextRequiresVisibleContentFromTheSelectedPages() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 3)
		let pages = scan.capturesArray
		let box = CGRect(x: 0.1, y: 0.3, width: 0.4, height: 0.1)
		let fixture = ScanTestFixture(context: context)
		try fixture.setLines([("word", box)], on: pages[0])
		let service = ScanExportService(access: access)
		let before = exportDirectories()
		func assertEmptyRejected(_ request: ScanExportRequest) async throws {
			do {
				let artifact = try await service.prepare(request, grant: grant, context: context) { _, _ in }
				service.release(artifact)
				XCTFail("An empty TXT must not be published")
			} catch ScanExportError.noExportableText { }
			XCTAssertEqual(exportDirectories(), before)
		}
		var request = makeRequest(scan, kind: .text)
		request.pages.removeFirst()
		try await assertEmptyRejected(request)
		try fixture.setLines([("hidden", box), (" \n\t ", box)], on: pages[1])
		try ScanPageEdits(access: access).correct(XCTUnwrap(pages[1].currentOCRItems.first), text: nil, suppressed: true, grant: grant)
		try await assertEmptyRejected(request)
		var identity = makeIdentityRequest(scan, kind: .text, layout: .pages)
		identity.redactions = [ScanRedactionPlan(pageID: identity.pages[0].pageID, manualRects: [box], excludedAutomaticItemIDs: [])]
		try await assertEmptyRejected(identity)
		let mixed = try await service.prepare(makeRequest(scan, kind: .text), grant: grant, context: context) { _, _ in }
		defer { service.release(mixed) }
		XCTAssertEqual(try String(contentsOf: mixed.urls[0], encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), "word")
	}

	func testStaleOCRRequiresMatchingEphemeralManualReviewRevision() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 2)
		let page = scan.capturesArray[0]
		let fresh = scan.capturesArray[1]
		let box = CGRect(x: 0.1, y: 0.3, width: 0.4, height: 0.1)
		try ScanTestFixture(context: context).setLines([("obsolete", box)], on: page)
		try ScanTestFixture(context: context).setLines([("current", box)], on: fresh)
		page.imageRevision += 1
		try context.save()
		var request = makeRequest(scan, kind: .text)
		request.options.redactDigits = true
		request.manualReviewRevisions[try XCTUnwrap(fresh.id)] = Int64(fresh.contentRevision)
		let service = ScanExportService(access: access)
		await XCTAssertThrowsErrorAsync { try await service.prepare(request, grant: grant, context: context) { _, _ in } }
		request.manualReviewRevisions[page.id!] = Int64(page.contentRevision)
		let reviewed = try await service.prepare(request, grant: grant, context: context) { _, _ in }
		defer { service.release(reviewed) }
		XCTAssertEqual(try String(contentsOf: reviewed.urls[0], encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), "current")
		page.contentRevision += 1
		try context.save()
		request.manualReviewRevisions[page.id!] = Int64(page.contentRevision - 1)
		await XCTAssertThrowsErrorAsync { try await service.prepare(request, grant: grant, context: context) { _, _ in } }
	}

	func testFolderJPEGValidationChecksEachCurrentSourceAndGrantWithoutRescanningEveryPage() async throws {
		let (scan, context, _, _) = try await makeSource(pageCount: 12)
		var checks = 0
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { checks += 1; return true })
		let grant = try await access.authorize(scans: [scan], reason: "export")
		let service = ScanExportService(access: access)
		var metadataValid = true
		let artifact = try await service.prepare(makeRequest(scan, kind: .jpeg), grant: grant, context: context, validateMetadata: {
			guard metadataValid else { throw ScanExportError.stale }
		}) { _, _ in }
		defer { service.release(artifact) }
		func check(_ index: Int) throws {
			try service.validateForFolderSave(artifact, fileIndex: index, grant: grant, context: context)
		}
		try service.validate(artifact, grant: grant, context: context)
		checks = 0
		for index in artifact.urls.indices { try check(index) }
		XCTAssertLessThanOrEqual(checks, 3 * artifact.urls.count)
		XCTAssertThrowsError(try check(-1))
		XCTAssertThrowsError(try check(artifact.urls.count))
		metadataValid = false
		XCTAssertThrowsError(try check(0))
		metadataValid = true
		scan.capturesArray[1].contentRevision += 1
		try context.save()
		XCTAssertThrowsError(try check(1))
		XCTAssertThrowsError(try service.validate(artifact, grant: grant, context: context))
		try FileManager.default.removeItem(at: artifact.urls[2])
		XCTAssertThrowsError(try check(2))
		access.invalidate()
		XCTAssertThrowsError(try check(0))
	}

	func testFolderMergedJPEGValidationCoversBothSides() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 2)
		let service = ScanExportService(access: access)
		let artifact = try await service.prepare(makeIdentityRequest(scan, kind: .jpeg, layout: .frontBack), grant: grant, context: context) { _, _ in }
		defer { service.release(artifact) }
		XCTAssertEqual(artifact.urls.count, 1)
		try service.validateForFolderSave(artifact, fileIndex: 0, grant: grant, context: context)
		scan.capturesArray[1].contentRevision += 1
		try context.save()
		XCTAssertThrowsError(try service.validateForFolderSave(artifact, fileIndex: 0, grant: grant, context: context))
	}

	func testSourceEditInvalidatesArtifactAndReleaseRemovesOnlyOwnDirectory() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		let service = ScanExportService(access: access)
		let artifact = try await service.prepare(makeRequest(scan, kind: .jpeg), grant: grant, context: context) { _, _ in }
		let url = try XCTUnwrap(artifact.urls.first)
		scan.capturesArray[0].contentRevision += 1
		try context.save()
		XCTAssertThrowsError(try service.validate(artifact, grant: grant, context: context))
		service.release(artifact)
		XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
	}

	func testCancelledPreparationPublishesNothing() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		let before = exportDirectories()
		let service = ScanExportService(access: access)
		var task: Task<ScanExportArtifact, Error>!
		task = Task { try await service.prepare(makeRequest(scan, kind: .jpeg), grant: grant, context: context) { _, _ in task.cancel() } }
		do { _ = try await task.value; XCTFail("cancelled task must not publish an artifact") }
		catch { XCTAssertEqual(exportDirectories(), before) }
	}

	func testSourceRevisionChangeDuringRenderingAbortsPublication() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		let before = exportDirectories()
		let page = scan.capturesArray[0]
		let service = ScanExportService(access: access)
		do {
			_ = try await service.prepare(makeRequest(scan, kind: .jpeg), grant: grant, context: context) { _, _ in
				page.contentRevision += 1
				try? context.save()
			}
			XCTFail("an edit during background rendering must invalidate the output")
		} catch { XCTAssertEqual(exportDirectories(), before) }
	}

	func testCancellationDuringFinalPDFAssemblyDoesNotPublishArtifact() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 2)
		let before = exportDirectories()
		let service = ScanExportService(access: access)
		let barrier = PDFAssemblyBarrier()
		ScanExportService.pdfAssemblyHookForTesting = { _, _ in barrier.pauseOnce() }
		defer { ScanExportService.pdfAssemblyHookForTesting = nil; barrier.release() }
		let exportTask = Task { try await service.prepare(makeRequest(scan, kind: .pdf), grant: grant, context: context) { _, _ in } }
		let canceller = Task.detached(priority: .userInitiated) {
			barrier.waitUntilPaused()
			exportTask.cancel()
			barrier.release()
		}
		let result = await exportTask.result
		await canceller.value
		switch result {
		case .success(let artifact):
			service.release(artifact)
			XCTFail("cancellation during final PDF assembly must not return an artifact")
		case .failure(let error):
			XCTAssertTrue((error as? ScanExportError)?.isCancellation == true)
		}
		XCTAssertEqual(exportDirectories(), before)
	}

	func testCancellationDuringIdentityA4FinalizationPublishesNothingAndCleansTaskDirectory() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		var request = makeIdentityRequest(scan, kind: .jpeg, layout: .pages)
		request.options.paper = .a4
		let before = exportDirectories()
		let service = ScanExportService(access: access)
		let barrier = PDFAssemblyBarrier()
		ScanExportService.identityFinalizeHookForTesting = { _, _ in barrier.pauseOnce() }
		defer { ScanExportService.identityFinalizeHookForTesting = nil; barrier.release() }
		let task = Task { try await service.prepare(request, grant: grant, context: context) { _, _ in } }
		let canceller = Task.detached(priority: .userInitiated) {
			barrier.waitUntilPaused()
			task.cancel()
			barrier.release()
		}
		let result = await task.result
		await canceller.value
		switch result {
		case .success(let artifact): service.release(artifact); XCTFail("identity finalization cancellation must not publish an artifact")
		case .failure(let error): XCTAssertTrue((error as? ScanExportError)?.isCancellation == true)
		}
		XCTAssertEqual(exportDirectories(), before)
	}

	func testRevokedGrantDuringIdentityA4FinalizationPublishesNothingAndCleansTaskDirectory() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		var request = makeIdentityRequest(scan, kind: .jpeg, layout: .pages)
		request.options.paper = .a4
		let before = exportDirectories()
		let service = ScanExportService(access: access)
		let barrier = PDFAssemblyBarrier()
		ScanExportService.identityFinalizeHookForTesting = { _, _ in barrier.pauseOnce() }
		defer { ScanExportService.identityFinalizeHookForTesting = nil; barrier.release() }
		let task = Task { try await service.prepare(request, grant: grant, context: context) { _, _ in } }
		let revoker = Task.detached(priority: .userInitiated) {
			barrier.waitUntilPaused()
			await MainActor.run { access.invalidate() }
			barrier.release()
		}
		let result = await task.result
		await revoker.value
		switch result {
		case .success(let artifact): service.release(artifact); XCTFail("revoked identity export must not publish an artifact")
		case .failure(let error): XCTAssertTrue((error as? ScanExportError)?.failureReason == .accessRevoked)
		}
		XCTAssertEqual(exportDirectories(), before)
	}

	func testSourceRevisionChangeDuringIdentityA4FinalizationPublishesNothingAndCleansTaskDirectory() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		let page = scan.capturesArray[0]
		try ScanTestFixture(context: context).setLines([("Current", CGRect(x: 0.1, y: 0.2, width: 0.4, height: 0.1))], on: page)
		var request = makeIdentityRequest(scan, kind: .text, layout: .pages)
		request.options.paper = .a4
		let before = exportDirectories()
		let service = ScanExportService(access: access)
		let barrier = PDFAssemblyBarrier()
		ScanExportService.identityFinalizeHookForTesting = { _, _ in barrier.pauseOnce() }
		defer { ScanExportService.identityFinalizeHookForTesting = nil; barrier.release() }
		let task = Task { try await service.prepare(request, grant: grant, context: context) { _, _ in } }
		let editor = Task.detached(priority: .userInitiated) {
			barrier.waitUntilPaused()
			await MainActor.run { page.contentRevision += 1; try? context.save() }
			barrier.release()
		}
		let result = await task.result
		await editor.value
		switch result {
		case .success(let artifact): service.release(artifact); XCTFail("changed identity source must not publish an artifact")
		case .failure(let error): XCTAssertTrue((error as? ScanExportError)?.failureReason == .staleRevision)
		}
		XCTAssertEqual(exportDirectories(), before)
	}

	func testSourceRevisionChangeDuringPDFAssemblyInvalidatesOutput() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 2)
		let firstPage = scan.capturesArray[0]
		let reference = ScanPageReference(scanID: scan.id!, pageID: firstPage.id!)
		let before = exportDirectories()
		let service = ScanExportService(access: access)
		let barrier = PDFAssemblyBarrier()
		ScanExportService.pdfAssemblyHookForTesting = { _, _ in barrier.pauseOnce() }
		defer { ScanExportService.pdfAssemblyHookForTesting = nil; barrier.release() }
		let exportTask = Task { try await service.prepare(makeRequest(scan, kind: .pdf), grant: grant, context: context) { _, _ in } }
		let editor = Task.detached(priority: .userInitiated) {
			barrier.waitUntilPaused()
			await MainActor.run { firstPage.contentRevision += 1; try? context.save() }
			barrier.release()
		}
		let result = await exportTask.result
		await editor.value
		switch result {
		case .success(let artifact): service.release(artifact); XCTFail("a source edit during final PDF assembly must invalidate the artifact")
		case .failure(let error):
			let exportError = try XCTUnwrap(error as? ScanExportError)
			XCTAssertEqual(exportError.pageReference, reference)
			XCTAssertEqual(exportError.failureReason, .staleRevision)
		}
		XCTAssertEqual(exportDirectories(), before)
	}

	func testAccessRevocationDuringPDFAssemblyPreventsPublication() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 2)
		let reference = ScanPageReference(scanID: scan.id!, pageID: scan.capturesArray[0].id!)
		let before = exportDirectories()
		let service = ScanExportService(access: access)
		let barrier = PDFAssemblyBarrier()
		ScanExportService.pdfAssemblyHookForTesting = { _, _ in barrier.pauseOnce() }
		defer { ScanExportService.pdfAssemblyHookForTesting = nil; barrier.release() }
		let exportTask = Task { try await service.prepare(makeRequest(scan, kind: .pdf), grant: grant, context: context) { _, _ in } }
		let revoker = Task.detached(priority: .userInitiated) {
			barrier.waitUntilPaused()
			await MainActor.run { access.invalidate() }
			barrier.release()
		}
		let result = await exportTask.result
		await revoker.value
		switch result {
		case .success(let artifact): service.release(artifact); XCTFail("a revoked grant must not publish a final PDF")
		case .failure(let error):
			let exportError = try XCTUnwrap(error as? ScanExportError)
			XCTAssertEqual(exportError.pageReference, reference)
			XCTAssertEqual(exportError.failureReason, .accessRevoked)
		}
		XCTAssertEqual(exportDirectories(), before)
	}

	func testSecondPageImageFailureCarriesExactPageReference() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 2)
		let second = scan.capturesArray[1]
		let reference = ScanPageReference(scanID: scan.id!, pageID: second.id!)
		second.imageData = Data("broken second page".utf8)
		try context.save()
		let service = ScanExportService(access: access)
		do {
			let artifact = try await service.prepare(makeRequest(scan, kind: .pdf), grant: grant, context: context) { _, _ in }
			service.release(artifact)
			XCTFail("a corrupt second page must fail the whole export")
		} catch let error as ScanExportError {
			XCTAssertEqual(error.pageReference, reference)
			XCTAssertEqual(error.failureReason, .corruptImage)
		} catch { XCTFail("unexpected export error: \(error)") }
	}

	func testSecondPagePDFDecodeFailureIdentifiesThatPage() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 2)
		let pages = scan.capturesArray
		let secondPage = try XCTUnwrap(pages.last)
		let expectedReference = ScanPageReference(scanID: scan.id!, pageID: secondPage.id!)
		let before = exportDirectories()
		let service = ScanExportService(access: access)
		ScanExportService.pdfAssemblyHookForTesting = { reference, url in
			guard reference == expectedReference else { return }
			try? Data("bad assembled page".utf8).write(to: url, options: .atomic)
		}
		defer { ScanExportService.pdfAssemblyHookForTesting = nil }
		do {
			let artifact = try await service.prepare(makeRequest(scan, kind: .pdf), grant: grant, context: context) { _, _ in }
			service.release(artifact)
			XCTFail("a page failing PDF assembly must fail the entire export")
		} catch let error as ScanExportError {
			XCTAssertEqual(error.pageReference, expectedReference)
		} catch { XCTFail("unexpected export error: \(error)") }
		XCTAssertEqual(exportDirectories(), before)
	}

	func testArtifactBytesMatchDiskAndTargetNeverClaimsMetOnOverflow() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 2)
		let service = ScanExportService(access: access)
		var request = makeRequest(scan, kind: .jpeg)
		request.targetBytes = 1
		let artifact = try await service.prepare(request, grant: grant, context: context) { _, _ in }
		defer { service.release(artifact) }
		let file = try XCTUnwrap(artifact.urls.first)
		let actual = try artifact.urls.reduce(Int64(0)) { sum, url in sum + Int64(try Data(contentsOf: url).count) }
		XCTAssertEqual(artifact.byteCount, actual)
		XCTAssertFalse(artifact.targetMet)
		let image = try XCTUnwrap(UIImage(contentsOfFile: file.path)?.cgImage)
		XCTAssertLessThanOrEqual(image.width, Int(ScanExportQuality.standard.maxWidth))
	}

	func testZipContainsEveryNamedFileAndRejectsTraversal() throws {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		let alpha = folder.appendingPathComponent("alpha.txt")
		let beta = folder.appendingPathComponent("beta.txt")
		let archive = folder.appendingPathComponent("fixture.zip")
		let alphaBytes = Data("fixture-alpha-009".utf8)
		let betaBytes = Data("fixture-beta-731".utf8)
		try alphaBytes.write(to: alpha); try betaBytes.write(to: beta)
		_ = try ScanExportArchive.zip(files: [alpha, beta], names: ["alpha.txt", "nested/beta.txt"], destination: archive)
		let attachment = XCTAttachment(data: try Data(contentsOf: archive), uniformTypeIdentifier: "com.pkware.zip-archive")
		attachment.name = "task4-real-zip-fixture"
		attachment.lifetime = .keepAlways
		add(attachment)
		XCTAssertGreaterThan((try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0, 0)
		XCTAssertThrowsError(try ScanExportArchive.zip(files: [alpha], names: ["../escape.txt"], destination: archive))
		let unsupportedNameArchive = folder.appendingPathComponent("unsupported-name.zip")
		XCTAssertThrowsError(try ScanExportArchive.zip(files: [alpha], names: ["票据.pdf"], destination: unsupportedNameArchive), "native ZIP member names must be ASCII so readers agree with the manifest")
	}

	func testFolderReplacementPreservesOldFileAfterPartialStagingWrite() throws {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		let source = folder.appendingPathComponent("new.pdf")
		let destination = folder.appendingPathComponent("scan.pdf")
		try Data("new".utf8).write(to: source); try Data("old".utf8).write(to: destination)
		XCTAssertThrowsError(try ScanFolderStore.replaceCopy(source, at: destination, copy: { _, staging in
			try Data("partial".utf8).write(to: staging)
			throw CocoaError(.fileWriteOutOfSpace)
		}))
		XCTAssertEqual(try Data(contentsOf: destination), Data("old".utf8))
		XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["new.pdf", "scan.pdf"])
	}

	func testManualRedactionMovesOnceWithPageRotation() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		let page = scan.capturesArray[0]
		let sourceBox = CGRect(x: 0.15, y: 0.2, width: 0.2, height: 0.1)
		try ScanTestFixture(context: context).setLines([("1234567890123456", sourceBox)], on: page)
		let service = ScanExportService(access: access)
		for turns in Int16(0)...3 {
			page.rotationQuarterTurns = turns
			page.contentRevision += 1
			try context.save()
			let grant = try await access.authorize(scans: [scan], reason: "rotation export test")
			var request = makeRequest(scan, kind: .jpeg)
			request.redactions = [ScanRedactionPlan(pageID: page.id!, manualRects: [sourceBox], excludedAutomaticItemIDs: [])]
			let artifact = try await service.prepare(request, grant: grant, context: context) { _, _ in }
			defer { service.release(artifact) }
			let imageURL = try XCTUnwrap(artifact.urls.first)
			let image = try XCTUnwrap(UIImage(contentsOfFile: imageURL.path)?.cgImage)
			let expected = ScanPageGeometry.rotated(CGRect(x: 0.15, y: 0.2, width: 0.2, height: 0.1), clockwiseQuarterTurns: turns)
			let x = min(image.width - 1, max(0, Int(expected.midX * CGFloat(image.width))))
			let y = min(image.height - 1, max(0, Int((1 - expected.midY) * CGFloat(image.height))))
			var rgba = [UInt8](repeating: 0, count: image.width * image.height * 4)
			rgba.withUnsafeMutableBytes { raw in
				guard let base = raw.baseAddress,
					let context = CGContext(data: base, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
				context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
			}
			var darkPixels: [(Int, Int)] = []
			for pixelY in 0..<image.height {
				for pixelX in 0..<image.width {
					let offset = (pixelY * image.width + pixelX) * 4
					if rgba[offset..<(offset + 3)].min() ?? 255 < 70 { darkPixels.append((pixelX, pixelY)) }
				}
			}
			XCTAssertFalse(darkPixels.isEmpty, "number redaction should draw opaque black pixels")
			let foundX = darkPixels.map(\.0).reduce(0, +) / max(darkPixels.count, 1)
			let foundY = darkPixels.map(\.1).reduce(0, +) / max(darkPixels.count, 1)
			XCTAssertLessThanOrEqual(abs(foundX - x), 3, "redaction x must use the one-time rotated box")
			XCTAssertLessThanOrEqual(abs(foundY - y), 3, "redaction y must use the one-time rotated box \(turns)")
		}
	}

	func testByteTargetRejectsNonFiniteNonPositiveAndInt64Overflow() throws {
		XCTAssertEqual(try ScanExportRequest.byteTarget(megabytes: 2), 2_000_000)
		XCTAssertThrowsError(try ScanExportRequest.byteTarget(megabytes: .nan))
		XCTAssertThrowsError(try ScanExportRequest.byteTarget(megabytes: 0))
		XCTAssertThrowsError(try ScanExportRequest.byteTarget(megabytes: Double.greatestFiniteMagnitude))
	}

	func testLongWatermarkPreservesPurposeAndEndOfRecipient() throws {
		let format = UIGraphicsImageRendererFormat()
		format.scale = 1
		let source = UIGraphicsImageRenderer(size: CGSize(width: 1000, height: 1000), format: format).image { renderer in
			UIColor.white.setFill()
			renderer.fill(CGRect(x: 0, y: 0, width: 1000, height: 1000))
		}
		func render(_ watermark: String) throws -> Data {
			let image = try XCTUnwrap(ScanImageFX.applyExport(source, filter: .color, maxWidth: 1000, quality: 0.95, watermark: watermark, redactionRects: []))
			return try XCTUnwrap(image.pngData())
		}
		let recipient = " · " + String(repeating: "测试机构", count: 10) + " · 2026-12-27"
		let first = try render("仅限租车" + recipient)
		XCTAssertFalse(try first == render("仅限买房" + recipient))
		XCTAssertFalse(try first == render("仅限租车" + recipient.dropLast() + "8"))
	}

	func testUnrenderableWatermarkRejectsSeparateAndMergedIdentityPages() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 2)
		let service = ScanExportService(access: access)
		let before = exportDirectories()
		for layout in [ScanIdentityLayout.pages, .frontBack] {
			var request = makeIdentityRequest(scan, kind: .pdf, layout: layout)
			request.options.watermark = String(repeating: "字", count: 5_000)
			do {
				let artifact = try await service.prepare(request, grant: grant, context: context) { _, _ in }
				service.release(artifact)
				XCTFail("Watermark must be fully visible")
			} catch ScanExportError.watermarkTooLong { }
			XCTAssertEqual(exportDirectories(), before)
		}
	}

	func testSmallerQualityThatCannotFitTheWatermarkKeepsTheLastReadableOversizePreview() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		let format = UIGraphicsImageRendererFormat()
		format.scale = 1
		let bounds = CGRect(x: 0, y: 0, width: 2400, height: 200)
		let image = UIGraphicsImageRenderer(size: bounds.size, format: format).image { renderer in
			UIColor.white.setFill()
			renderer.fill(bounds)
		}
		scan.capturesArray[0].imageData = image.pngData()
		try context.save()
		let service = ScanExportService(access: access)
		var request = makeRequest(scan, kind: .jpeg)
		request.targetBytes = 1
		request.options.quality = .standard
		request.options.watermark = String(repeating: "字", count: 32)
		let compact = ScanExportQuality.compact
		XCTAssertNil(ScanImageFX.applyExport(image, filter: .color, maxWidth: compact.maxWidth, quality: compact.jpegQuality, watermark: request.options.watermark, redactionRects: []))
		let before = exportDirectories()
		let artifact = try await service.prepare(request, grant: grant, context: context) { _, _ in }
		XCTAssertFalse(artifact.targetMet)
		XCTAssertEqual(UIImage(contentsOfFile: artifact.urls[0].path)?.cgImage?.width, 2400)
		try service.validate(artifact, grant: grant, context: context)
		service.release(artifact)
		XCTAssertEqual(exportDirectories(), before)
		var rendered = false
		var retryStarted = false
		do {
			let unexpected = try await service.prepare(request, grant: grant, context: context, validateMetadata: {
				guard rendered else { return }
				if retryStarted { access.invalidate() }
				retryStarted = true
			}) { _, _ in rendered = true }
			service.release(unexpected)
			XCTFail("The original preview must still require authorization")
		} catch let error as ScanExportError {
			XCTAssertEqual(error.failureReason, .accessRevoked)
		}
		XCTAssertTrue(retryStarted)
		XCTAssertEqual(exportDirectories(), before)
	}

	func testWatermarkAndMaskDoNotScalePastPixelWidthLimit() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		let page = scan.capturesArray[0]
		let format = UIGraphicsImageRendererFormat(); format.scale = 1
		let source = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 600), format: format).image { ctx in
			UIColor.white.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 1200, height: 600))
		}
		page.imageData = source.pngData()
		try ScanTestFixture(context: context).setLines([("1234567890123456", CGRect(x: 0.2, y: 0.3, width: 0.5, height: 0.1))], on: page)
		let service = ScanExportService(access: access)
		var request = makeRequest(scan, kind: .jpeg)
		request.options.redactDigits = true
		request.options.watermark = "TEST WATERMARK"
		request.manualReviewRevisions = [try XCTUnwrap(page.id): Int64(page.contentRevision)]
		let artifact = try await service.prepare(request, grant: grant, context: context) { _, _ in }
		defer { service.release(artifact) }
		let image = try XCTUnwrap(UIImage(contentsOfFile: try XCTUnwrap(artifact.urls.first).path)?.cgImage)
		XCTAssertLessThanOrEqual(image.width, Int(ScanExportQuality.standard.maxWidth))
	}

	func testReceiptAmountPairsSplitLabelsAndSkipsCurrencyCodes() throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let fixture = ScanTestFixture(context: persistence.container.viewContext)
		let box = CGRect(x: 0.1, y: 0.80, width: 0.4, height: 0.03)
		let stacked: [([String], String?)] = [
			(["Coffee", "3.50", "Tea", "8.00", "Total", "11.50"], "11.50"),
			(["拿铁", "¥18.00", "合计", "¥58.00"], "58.00"),
			(["合计", "56.00", "实收 100.00"], "56.00"),
			(["应收", "3.50", "合计 58.00"], "58.00"),
			(["TOTAL RMB 12.50"], "12.50"),
			(["TOTAL CNY 12.50"], "12.50"),
			(["Total: USD 12.50"], "12.50"),
			(["合计 RMB12.50"], "12.50"),
			(["TOTAL", "RMB 12.50"], "12.50"),
			(["价税合计（大写）壹佰圆整 （小写）¥100.00"], "100.00"),
			(["合计 -12.50"], "-12.50"),
			(["合计", "123456789012"], nil),
			(["Total USDT 5.00"], nil)
		]
		for (lines, expected) in stacked {
			let suggestion = try receiptSuggestions(lines.map { ($0, box) }, fixture: fixture)
			XCTAssertEqual(suggestion.amountText, expected, lines.joined(separator: " / "))
		}
		let columns = try receiptSuggestions([
			("Coffee", CGRect(x: 0.1, y: 0.80, width: 0.2, height: 0.03)),
			("Tea", CGRect(x: 0.1, y: 0.75, width: 0.2, height: 0.03)),
			("Total", CGRect(x: 0.1, y: 0.70, width: 0.2, height: 0.03)),
			("3.50", CGRect(x: 0.7, y: 0.80, width: 0.2, height: 0.03)),
			("8.00", CGRect(x: 0.7, y: 0.75, width: 0.2, height: 0.03)),
			("11.50", CGRect(x: 0.7, y: 0.70, width: 0.2, height: 0.03))
		], fixture: fixture)
		XCTAssertEqual(columns.amountText, "11.50", "a total printed in the price column must be paired by row")
		let orderNumberRow = try receiptSuggestions([
			("合计", CGRect(x: 0.1, y: 0.70, width: 0.2, height: 0.03)),
			("123456789012", CGRect(x: 0.6, y: 0.70, width: 0.3, height: 0.03))
		], fixture: fixture)
		XCTAssertNil(orderNumberRow.amountText, "an order number next to a label must never become the amount")
	}

	func testReceiptCurrencyFollowsTheCodeOrSymbolPrintedWithTheTotal() throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let fixture = ScanTestFixture(context: persistence.container.viewContext)
		let box = CGRect(x: 0.1, y: 0.80, width: 0.4, height: 0.03)
		let china = Locale(identifier: "zh_CN")
		let cases: [([String], Locale, String?)] = [
			(["Total: USD 12.50"], china, "USD"),
			(["TOTAL RMB 12.50"], Locale(identifier: "en_US"), "CNY"),
			(["TOTAL", "HKD 88.00"], china, "HKD"),
			(["合计 人民币 30.00"], Locale(identifier: "en_US"), "CNY"),
			(["合计", "€30.00"], china, "EUR"),
			(["Total £9.99"], china, "GBP"),
			(["合计 58.00元"], Locale(identifier: "en_US"), "CNY"),
			(["Total $12.50"], china, "USD"),
			(["Total $12.50"], Locale(identifier: "en_HK"), "HKD"),
			(["合计 ¥58.00"], china, "CNY"),
			(["合计 ¥58.00"], Locale(identifier: "ja_JP"), "JPY"),
			(["合计 58.00"], china, nil)
		]
		for (lines, locale, expected) in cases {
			let suggestion = try receiptSuggestions(lines.map { ($0, box) }, fixture: fixture, locale: locale)
			XCTAssertNotNil(suggestion.amountText, lines.joined(separator: " / "))
			XCTAssertEqual(suggestion.currency, expected, lines.joined(separator: " / ") + " " + locale.identifier)
		}
		XCTAssertEqual(ScanReceipts.draftCurrency(nil, detected: "USD", locale: china), "USD")
		XCTAssertEqual(ScanReceipts.draftCurrency("EUR", detected: "USD", locale: china), "EUR")
		XCTAssertEqual(ScanReceipts.draftCurrency(nil, detected: nil, locale: china), "CNY")
	}

	func testReceiptDateRejectsImpossibleValuesAndBareTimes() throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let fixture = ScanTestFixture(context: persistence.container.viewContext)
		let box = CGRect(x: 0.1, y: 0.80, width: 0.4, height: 0.03)
		for line in ["card 6222-02-02", "No.1234-5-6789", "price 1299.00-1.5", "2026.13.45", "2026-02-30", "12:30", "下午 2:30", "Mon lunch special"] {
			XCTAssertNil(try receiptSuggestions([(line, box)], fixture: fixture).date, line)
		}
		let later = try receiptSuggestions([("card 6222-02-02", box), ("2025.13.45", box), ("2025/08/15 12:30", box)], fixture: fixture)
		let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: try XCTUnwrap(later.date))
		XCTAssertEqual([parts.year, parts.month, parts.day], [2025, 8, 15])
		for (line, expected) in [("18-Dec-24", [2024, 12, 18]), ("3 Mar 24 14:32", [2024, 3, 3]), ("Dec 18, 2024", [2024, 12, 18]), ("２０２５年８月１５日", [2025, 8, 15])] {
			let found = try XCTUnwrap(try receiptSuggestions([(line, box)], fixture: fixture).date, line)
			let day = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: found)
			XCTAssertEqual([day.year, day.month, day.day], expected, line)
		}
	}

	func testReceiptCSVKeepsNegativeAmountNumericAndStillGuardsTextCells() async throws {
		let persistence = PersistenceController(inMemory: true, cloudKitEnabled: false)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 0)
		scan.scanCategory = .receipt
		scan.merchant = "=SUM(A1)"
		scan.amountText = "-12.50"
		scan.receiptCurrency = "CNY"
		scan.receiptConfirmedAt = Date()
		var calendar = Calendar(identifier: .gregorian)
		calendar.timeZone = TimeZone(secondsFromGMT: 0)!
		let date = calendar.date(from: DateComponents(year: 2025, month: 4, day: 2))!
		scan.receiptDate = date
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "receipt refund csv test")
		let csv = try ScanReceipts(access: access).csv(scans: [scan], month: date, calendar: calendar, grant: grant)
		let csvText = try XCTUnwrap(String(data: csv, encoding: .utf8))
		XCTAssertTrue(csvText.contains("'=SUM(A1),2025-04-02,-12.5,CNY,待报销,"), csvText)
		XCTAssertEqual(ScanReceipts.missingCurrencyCount(in: [scan]), 0)
		scan.receiptCurrency = " "
		XCTAssertEqual(ScanReceipts.missingCurrencyCount(in: [scan]), 1)
	}

	func testReceiptEditorInputAcceptsDecimalCommaAndDefaultsCurrency() {
		XCTAssertEqual(ScanReceipts.decimal(fromInput: " 12,50 ", decimalSeparator: ","), Decimal(string: "12.50"))
		XCTAssertEqual(ScanReceipts.decimal(fromInput: "1,234", decimalSeparator: "."), Decimal(1234))
		XCTAssertEqual(ScanReceipts.decimal(fromInput: "12.50", decimalSeparator: ","), Decimal(string: "12.50"))
		XCTAssertNil(ScanReceipts.decimal(fromInput: "1.234,50", decimalSeparator: ","))
		XCTAssertNil(ScanReceipts.decimal(fromInput: "1,2,3", decimalSeparator: ","))
		XCTAssertEqual(ScanReceipts.draftCurrency(nil, locale: Locale(identifier: "en_US")), "USD")
		XCTAssertEqual(ScanReceipts.draftCurrency("  ", locale: Locale(identifier: "zh_CN")), "CNY")
		XCTAssertEqual(ScanReceipts.draftCurrency("EUR", locale: Locale(identifier: "zh_CN")), "EUR")
	}

	func testReceiptDraftSurvivesOCRCompletionAndKeepsTypedFieldsAfterRealChange() async throws {
		let database = try ScanTestDatabase.makeTemporarySQLite()
		defer { database.close() }
		let context = database.persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: 1)
		scan.scanCategory = .receipt
		XCTAssertTrue(ScanSave.context(context))
		let page = try XCTUnwrap(scan.capturesArray.first)
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		let grant = try await access.authorize(scans: [scan], reason: "receipt draft test")
		let service = ScanReceipts(access: access)

		let draft = try XCTUnwrap(ScanReceiptEditorDraft(scan: scan))
		draft.merchant = "手填商户"
		page.contentRevision += 1
		page.ocrRevision = page.imageRevision
		scan.merchant = "识别商户"
		scan.amountText = "3.50"
		XCTAssertTrue(ScanSave.context(context))
		XCTAssertTrue(draft.matchesOriginalReceipt(scan), "finished text recognition must not invalidate an open draft")
		try service.confirm(ScanReceiptDraft(merchant: draft.merchant, date: nil, amount: Decimal(string: "11.50"), currency: "CNY", reimbursed: draft.reimbursed, openedState: draft.confirmationBaseline), for: scan, grant: grant)
		XCTAssertEqual(scan.merchant, "手填商户")
		XCTAssertEqual(scan.amountText, "11.5")

		let reopened = try XCTUnwrap(ScanReceiptEditorDraft(scan: scan))
		reopened.merchant = "改后的商户"
		page.imageRevision += 1
		page.contentRevision += 1
		XCTAssertTrue(ScanSave.context(context))
		try service.setReimbursed(true, for: scan, grant: grant)
		XCTAssertFalse(reopened.matchesOriginalReceipt(scan))
		XCTAssertThrowsError(try service.confirm(ScanReceiptDraft(merchant: reopened.merchant, date: nil, amount: Decimal(string: "11.50"), currency: reopened.currency, reimbursed: reopened.reimbursed, openedState: reopened.confirmationBaseline), for: scan, grant: grant)) { error in
			guard case .stale? = error as? ScanExportError else { return XCTFail("Expected a stale draft, got \(error)") }
		}
		XCTAssertTrue(reopened.rebase(onto: scan))
		XCTAssertEqual(reopened.merchant, "改后的商户", "typed fields must survive a real change")
		XCTAssertEqual(reopened.amount, "11.5")
		XCTAssertTrue(reopened.reimbursed, "untouched fields must follow the newer stored value")
		XCTAssertNotNil(reopened.notice)
		XCTAssertTrue(reopened.matchesOriginalReceipt(scan))
		try service.confirm(ScanReceiptDraft(merchant: reopened.merchant, date: nil, amount: Decimal(string: "11.50"), currency: reopened.currency, reimbursed: reopened.reimbursed, openedState: reopened.confirmationBaseline), for: scan, grant: grant)
		XCTAssertEqual(scan.merchant, "改后的商户")
		XCTAssertEqual(scan.reimbursementRaw, "reimbursed")
	}

	func testSensitiveRowCrossingThePageEdgeIsMaskedInsteadOfFailingTheExport() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		let page = scan.capturesArray[0]
		let pageID = try XCTUnwrap(page.id)
		try ScanTestFixture(context: context).setLines([
			("卡号：6222 0212 3456 7890", CGRect(x: -0.004, y: 0.4, width: 0.7, height: 0.2)),
			("Keep this", CGRect(x: 0.1, y: 0.8, width: 0.3, height: 0.1))
		], on: page)
		let service = ScanExportService(access: access)
		var imageRequest = makeRequest(scan, kind: .jpeg)
		imageRequest.options.redactDigits = true
		imageRequest.manualReviewRevisions = [pageID: Int64(page.contentRevision)]
		let imageArtifact = try await service.prepare(imageRequest, grant: grant, context: context) { _, _ in }
		defer { service.release(imageArtifact) }
		let image = try XCTUnwrap(UIImage(contentsOfFile: try XCTUnwrap(imageArtifact.urls.first).path)?.cgImage)
		XCTAssertTrue(pixelIsDark(image, atVisionPoint: CGPoint(x: 0.3, y: 0.5)), "a number row cut by the page edge must still be masked")
		XCTAssertTrue(pixelIsLight(image, atVisionPoint: CGPoint(x: 0.3, y: 0.9)))
		var textRequest = makeRequest(scan, kind: .text)
		textRequest.options.redactDigits = true
		textRequest.manualReviewRevisions = [pageID: Int64(page.contentRevision)]
		let textArtifact = try await service.prepare(textRequest, grant: grant, context: context) { _, _ in }
		defer { service.release(textArtifact) }
		let text = try String(contentsOf: try XCTUnwrap(textArtifact.urls.first), encoding: .utf8)
		XCTAssertFalse(text.contains("6222"))
		XCTAssertTrue(text.contains("Keep this"))
	}

	func testExportFileNameFallsBackWhenTitleIsEmptyOrHidden() async throws {
		let (scan, context, access, grant) = try await makeSource(pageCount: 1)
		let service = ScanExportService(access: access)
		for title in ["", "  ", "/:*?", ".hidden"] {
			var request = makeRequest(scan, kind: .pdf)
			request.displayName = title
			let artifact = try await service.prepare(request, grant: grant, context: context) { _, _ in }
			let name = try XCTUnwrap(artifact.urls.first).lastPathComponent
			service.release(artifact)
			XCTAssertFalse(name.hasPrefix("."), title)
			XCTAssertTrue(name.hasSuffix(".pdf"), title)
			XCTAssertGreaterThan(name.count, ".pdf".count, title)
		}
	}

	func testArchiveLabelsAreASCIIAndFallBackWhenEmpty() throws {
		XCTAssertEqual(ScanExportArchive.asciiLabel("Passport scan", fallback: "document"), "Passport-scan")
		XCTAssertEqual(ScanExportArchive.asciiLabel("…/", fallback: "document"), "document")
		let label = ScanExportArchive.asciiLabel("毕业证书/学位证", fallback: "document")
		XCTAssertNotEqual(label, "document")
		XCTAssertTrue(label.unicodeScalars.allSatisfy(\.isASCII), label)
		let member = "001-\(label).pdf"
		XCTAssertEqual(try ScanExportArchive.normalizeMemberName(member), member)
	}

	func testStalePreviewSweepRemovesOnlyPreviewFiles() throws {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		let stale = folder.appendingPathComponent("scan-preview-\(UUID().uuidString).jpg")
		let other = folder.appendingPathComponent("keep.jpg")
		try Data("page".utf8).write(to: stale)
		try Data("keep".utf8).write(to: other)
		ScanExportTemporaryStorage.removeStalePreviews(in: folder)
		XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
		XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
	}

	func testExportThumbnailIsDownsampledAndMissingFilesReturnNil() throws {
		let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: folder) }
		let format = UIGraphicsImageRendererFormat()
		format.scale = 1
		let page = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 1600), format: format).image { renderer in
			UIColor.white.setFill()
			renderer.fill(CGRect(x: 0, y: 0, width: 1200, height: 1600))
		}
		let url = folder.appendingPathComponent("page.jpg")
		try XCTUnwrap(page.jpegData(compressionQuality: 0.8)).write(to: url)
		let thumbnail = try XCTUnwrap(ScanExportThumbnail.image(at: url, maxPixelSize: 400)?.cgImage)
		XCTAssertEqual(thumbnail.width, 300)
		XCTAssertEqual(thumbnail.height, 400)
		XCTAssertNil(ScanExportThumbnail.image(at: folder.appendingPathComponent("missing.jpg"), maxPixelSize: 400))
	}

	func testIdentityEditsAreKeptOnlyForPagesWhoseRevisionIsUnchanged() {
		let kept = UUID()
		let changed = UUID()
		let removed = UUID()
		let mask = [CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.1)]
		let edits = [kept: mask, changed: mask, removed: mask]
		let previous: [UUID: Int32] = [kept: 3, changed: 3, removed: 1]
		let current: [UUID: Int32] = [kept: 3, changed: 4]
		let result = ScanIdentityReviewState.retaining(edits, previous: previous, current: current)
		XCTAssertEqual(Array(result.keys), [kept])
		XCTAssertEqual(result[kept], mask)
	}

	func testExportErrorsDescribeTheFailureInPlainWords() {
		let reference = ScanPageReference(scanID: UUID(), pageID: UUID())
		let errors: [ScanExportError] = [
			.invalidRequest, .stale, .unavailablePage, .corruptPage, .ocrReviewRequired, .cancelled, .artifactReleased,
			.invalidPageIdentity, .noExportableText, .watermarkTooLong,
			.pageFailed(reference: reference, reason: .invalidMask),
			.pageFailed(reference: reference, reason: .corruptImage),
			.pageFailed(reference: reference, reason: .renderFailed),
			.pageFailed(reference: reference, reason: .pdfDecodeFailed)
		]
		for error in errors {
			let text = (error as Error).localizedDescription
			XCTAssertFalse(text.isEmpty)
			XCTAssertFalse(text.contains("ScanExportError"), text)
		}
		XCTAssertTrue(ScanExportError.corruptPage.isContentFailure)
		XCTAssertTrue(ScanExportError.pageFailed(reference: reference, reason: .renderFailed).isContentFailure)
		XCTAssertFalse(ScanExportError.pageFailed(reference: reference, reason: .staleRevision).isContentFailure)
		XCTAssertFalse(ScanExportError.stale.isContentFailure)
	}

	private func receiptSuggestions(_ lines: [(String, CGRect)], fixture: ScanTestFixture, locale: Locale = .current) throws -> ReceiptParser.Suggestions {
		let scan = try fixture.makeScan(pageCount: 1)
		scan.scanCategory = .receipt
		try fixture.setLines(lines, on: try XCTUnwrap(scan.capturesArray.first))
		return ReceiptParser.suggestions(for: scan, locale: locale)
	}

	private func makeSource(pageCount: Int = 2) async throws -> (Scan, NSManagedObjectContext, ScanAccessSession, ScanAccessGrant) {
		let persistence = try ScanTestDatabase.makePersistentController(for: self)
		let context = persistence.container.viewContext
		let scan = try ScanTestFixture(context: context).makeScan(pageCount: pageCount)
		let (grant, access) = try await grantFor(scan)
		return (scan, context, access, grant)
	}

	private func grantFor(_ scan: Scan) async throws -> (ScanAccessGrant, ScanAccessSession) {
		let access = ScanAccessSession(authenticate: { _ in true }, isLibraryUnlocked: { true })
		return (try await access.authorize(scans: [scan], reason: "export test"), access)
	}

	private func makeRequest(_ scan: Scan, kind: ScanExportKind) -> ScanExportRequest {
		ScanExportRequest(pages: scan.capturesArray.map { ScanPageReference(scanID: scan.id!, pageID: $0.id!) }, kind: kind, options: ScanExportOptions(), targetBytes: nil, redactions: [], displayName: "同名文档")
	}

	private func makeIdentityRequest(_ scan: Scan, kind: ScanExportKind, layout: ScanIdentityLayout) -> ScanExportRequest {
		var request = makeRequest(scan, kind: kind)
		request.identityLayout = layout
		request.options.redactDigits = true
		request.options.watermark = "仅用于测试"
		request.manualReviewRevisions = Dictionary(uniqueKeysWithValues: scan.capturesArray.compactMap { page in page.id.map { ($0, Int64(page.contentRevision)) } })
		return request
	}

	private func firstPDFView(in view: UIView) -> PDFView? {
		if let pdfView = view as? PDFView { return pdfView }
		for child in view.subviews {
			if let pdfView = firstPDFView(in: child) { return pdfView }
		}
		return nil
	}

	private func assertInvalidIdentityRequest(_ request: ScanExportRequest, service: ScanExportService, grant: ScanAccessGrant, context: NSManagedObjectContext) async throws {
		do {
			_ = try await service.prepare(request, grant: grant, context: context) { _, _ in }
			XCTFail("invalid identity request unexpectedly prepared")
		} catch let error as ScanExportError {
			guard case .invalidRequest = error else { XCTFail("expected invalidRequest, got \(error)"); return }
		}
	}

	private func exportDirectories() -> Set<URL> {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("YunxinScanner-Exports", isDirectory: true)
		return Set((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
	}

	private func thumbnailPoint(for rect: CGRect, quarterTurns: Int16, paper: ScanExportPaper, imageSize: CGSize, pageSize: CGSize) -> CGPoint {
		let rotated = ScanPageGeometry.rotated(rect, clockwiseQuarterTurns: quarterTurns)
		let turns = ((Int(quarterTurns) % 4) + 4) % 4
		let displayedImageSize = turns.isMultiple(of: 2) ? imageSize : CGSize(width: imageSize.height, height: imageSize.width)
		let content = paper == .a4 ? ScanA4.contentRect(for: displayedImageSize) : CGRect(origin: .zero, size: displayedImageSize)
		return CGPoint(
			x: (content.minX + rotated.midX * content.width) / pageSize.width,
			y: (content.minY + rotated.midY * content.height) / pageSize.height
		)
	}

	private func finalA4Box(sourceRect: CGRect, quarterTurns: Int16, layout: ScanIdentityLayout, side: Int) -> CGRect {
		let turns = ((Int(quarterTurns) % 4) + 4) % 4
		let orientedSize = turns.isMultiple(of: 2) ? CGSize(width: 1200, height: 800) : CGSize(width: 800, height: 1200)
		let rotated = ScanPageGeometry.rotated(sourceRect, clockwiseQuarterTurns: quarterTurns)
		let preA4Box: CGRect
		let preA4Size: CGSize
		if layout == .frontBack {
			let placement = ScanImageFX.identityLayout(front: orientedSize, back: orientedSize)
			let frame = side == 0 ? placement.frontRect : placement.backRect
			preA4Size = placement.size
			preA4Box = CGRect(x: (frame.minX + rotated.minX * frame.width) / placement.size.width,
			                  y: (placement.size.height - frame.maxY + rotated.minY * frame.height) / placement.size.height,
			                  width: rotated.width * frame.width / placement.size.width,
			                  height: rotated.height * frame.height / placement.size.height)
		} else {
			preA4Size = orientedSize
			preA4Box = rotated
		}
		let content = ScanA4.contentRect(for: preA4Size)
		return CGRect(x: (content.minX + preA4Box.minX * content.width) / ScanA4.size.width,
		              y: (content.minY + preA4Box.minY * content.height) / ScanA4.size.height,
		              width: preA4Box.width * content.width / ScanA4.size.width,
		              height: preA4Box.height * content.height / ScanA4.size.height)
	}

	private func rectJSON(_ rect: CGRect) -> [String: Double] {
		["x": Double(rect.minX), "y": Double(rect.minY), "width": Double(rect.width), "height": Double(rect.height)]
	}

	private func assertPDFSelection(_ selection: PDFSelection, page: PDFPage, expected: CGRect, label: String, file: StaticString = #filePath, line: UInt = #line) {
		let actual = selection.bounds(for: page)
		XCTAssertLessThanOrEqual(abs(actual.minX - expected.minX), 2, "selection x: \(label)", file: file, line: line)
		XCTAssertLessThanOrEqual(abs(actual.minY - expected.minY), 8, "selection y: \(label)", file: file, line: line)
		XCTAssertLessThanOrEqual(abs(actual.width - expected.width), 2, "selection width: \(label)", file: file, line: line)
		XCTAssertLessThanOrEqual(abs(actual.height - expected.height), 8, "selection height: \(label), actual=\(NSCoder.string(for: actual)), expected=\(NSCoder.string(for: expected))", file: file, line: line)
	}

	private func pdfSelectionGeometryMetadata(_ selection: PDFSelection, page: PDFPage) -> [String: Any] {
		let rangeCount = selection.numberOfTextRanges(on: page)
		let ranges = (0..<rangeCount).map { selection.range(at: $0, on: page) }
		let rangeValues: [[String: Any]] = ranges.map { range in
			let bounds = (Int(range.location)..<Int(NSMaxRange(range))).map { rectJSON(page.characterBounds(at: $0)) }
			return ["location": range.location, "length": range.length, "characterBounds": bounds]
		}
		return ["text": selection.string ?? "", "ranges": rangeValues, "selectionBounds": rectJSON(selection.bounds(for: page))]
	}

	private func pixelIsDark(_ image: CGImage, atVisionPoint point: CGPoint) -> Bool {
		pixelChannelMinimum(in: image, atVisionPoint: point) < 70
	}

	private func pixelIsLight(_ image: CGImage, atVisionPoint point: CGPoint) -> Bool {
		pixelChannelMinimum(in: image, atVisionPoint: point) > 200
	}

	private func regionHasDarkPixels(_ image: CGImage, normalizedVisionRect rect: CGRect) -> Bool {
		var rgba = [UInt8](repeating: 0, count: image.width * image.height * 4)
		rgba.withUnsafeMutableBytes { raw in
			guard let base = raw.baseAddress,
				let context = CGContext(data: base, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
			context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
		}
		let minX = max(0, Int(rect.minX * CGFloat(image.width)))
		let maxX = min(image.width - 1, Int(rect.maxX * CGFloat(image.width)))
		let minY = max(0, Int((1 - rect.maxY) * CGFloat(image.height)))
		let maxY = min(image.height - 1, Int((1 - rect.minY) * CGFloat(image.height)))
		guard minX <= maxX, minY <= maxY else { return false }
		for y in minY...maxY {
			for x in minX...maxX {
				let offset = (y * image.width + x) * 4
				if rgba[offset..<(offset + 3)].min() ?? 255 < 100 { return true }
			}
		}
		return false
	}

	private func pixelChannelMinimum(in image: CGImage, atVisionPoint point: CGPoint) -> UInt8 {
		let x = min(image.width - 1, max(0, Int(point.x * CGFloat(image.width))))
		let y = min(image.height - 1, max(0, Int((1 - point.y) * CGFloat(image.height))))
		var rgba = [UInt8](repeating: 0, count: image.width * image.height * 4)
		rgba.withUnsafeMutableBytes { raw in
			guard let base = raw.baseAddress,
				let context = CGContext(data: base, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
			context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
		}
		let offset = (y * image.width + x) * 4
		return rgba[offset..<(offset + 3)].min() ?? 255
	}
}

private final class PDFAssemblyBarrier: @unchecked Sendable {
	private let lock = NSLock()
	private var hasPaused = false
	private let paused = DispatchSemaphore(value: 0)
	private let resume = DispatchSemaphore(value: 0)

	func pauseOnce() {
		lock.lock()
		let shouldPause = !hasPaused
		hasPaused = true
		lock.unlock()
		guard shouldPause else { return }
		paused.signal()
		resume.wait()
	}

	func waitUntilPaused() { paused.wait() }
	func release() { resume.signal() }
}

private extension XCTestCase {
	func XCTAssertThrowsErrorAsync<T>(_ expression: () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async {
		do { _ = try await expression(); XCTFail("Expected an error", file: file, line: line) }
		catch { }
	}
}
