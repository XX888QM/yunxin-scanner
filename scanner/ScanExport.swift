import CoreData
import CoreText
import Foundation
import PDFKit
import UIKit

enum ScanExportTemporaryStorage {
	private static let lock = NSRecursiveLock()
	private static var cleanedRoots: Set<String> = []

	static var root: URL { FileManager.default.temporaryDirectory.appendingPathComponent("YunxinScanner-Exports", isDirectory: true) }

	static func prepare(root: URL = root) throws {
		lock.lock()
		defer { lock.unlock() }
		let key = root.standardizedFileURL.path
		guard !cleanedRoots.contains(key) else { return }
		let manager = FileManager.default
		if !manager.fileExists(atPath: root.path) {
			try manager.createDirectory(at: root, withIntermediateDirectories: true)
		}
		let rootValues = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
		guard rootValues.isDirectory == true, rootValues.isSymbolicLink != true else { throw CocoaError(.fileReadNoPermission) }
		let children = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
		for child in children {
			let values = try child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
			guard values.isDirectory == true, values.isSymbolicLink != true,
			      let childID = UUID(uuidString: child.lastPathComponent), childID.uuidString == child.lastPathComponent.uppercased() else { continue }
			try manager.removeItem(at: child)
		}
		if key == Self.root.standardizedFileURL.path { removeStalePreviews() }
		cleanedRoots.insert(key)
	}

	static func removeStalePreviews(in directory: URL = FileManager.default.temporaryDirectory) {
		let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
		for name in names where name.hasPrefix("scan-preview-") && name.hasSuffix(".jpg") {
			try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
		}
	}
}

enum ScanExportKind: String, Codable, Sendable { case pdf, jpeg, text }
enum ScanExportArtifactKind: Equatable, Sendable { case pdf, jpeg, text, csv, zip }

struct ScanExportBatch {
	let id = UUID()
	let artifacts: [ScanExportArtifact]
	let constituentPDFs: [ScanExportArtifact]
	let manifest: [String]
	let summary: String
}

struct ScanExportBatchState {
	private(set) var generation = UUID()
	private(set) var currentBatch: ScanExportBatch?
	private(set) var activeBatch: ScanExportBatch?

	var isConsuming: Bool { activeBatch != nil }

	mutating func beginGeneration() -> (token: UUID, released: ScanExportBatch?) {
		let released = invalidate()
		return (generation, released)
	}

	func accepts(_ token: UUID) -> Bool { generation == token }

	mutating func publish(_ batch: ScanExportBatch, token: UUID) -> ScanExportBatch? {
		guard accepts(token) else { return batch }
		let replaced = currentBatch
		currentBatch = batch
		return replaced?.id == activeBatch?.id ? nil : replaced
	}

	mutating func beginConsumer(_ batchID: UUID) -> Bool {
		guard activeBatch == nil, let batch = currentBatch, batch.id == batchID else { return false }
		activeBatch = batch
		return true
	}

	mutating func finishConsumer(_ batchID: UUID) -> ScanExportBatch? {
		guard let activeBatch, activeBatch.id == batchID else { return nil }
		self.activeBatch = nil
		if currentBatch?.id == batchID { currentBatch = nil }
		return activeBatch
	}

	mutating func cancelConsumer(_ batchID: UUID) -> ScanExportBatch? {
		guard let activeBatch, activeBatch.id == batchID else { return nil }
		self.activeBatch = nil
		return currentBatch?.id == batchID ? nil : activeBatch
	}

	mutating func invalidate() -> ScanExportBatch? {
		generation = UUID()
		let previous = currentBatch
		currentBatch = nil
		return previous?.id == activeBatch?.id ? nil : previous
	}

	mutating func dismiss(_ batchID: UUID) -> ScanExportBatch? {
		guard currentBatch?.id == batchID else { return nil }
		return invalidate()
	}
}

struct ScanExportPreset: Codable, Identifiable, Equatable {
	var id = UUID()
	var name: String
	var kind: ScanExportKind
	var quality: ScanExportQuality
	var filter: ScanExportFilter
	var paper: ScanExportPaper
	var targetBytes: Int64?

	func makeRequest(pages: [ScanPageReference], displayName: String) -> ScanExportRequest {
		var options = ScanExportOptions()
		options.quality = quality
		options.filter = filter
		options.paper = paper
		return ScanExportRequest(pages: pages, kind: kind, options: options, targetBytes: targetBytes, redactions: [], displayName: displayName)
	}
}

struct ScanRedactionPlan: Codable, Equatable {
	var pageID: UUID
	var manualRects: [CGRect]
	var excludedAutomaticItemIDs: Set<UUID>

	static func uniqueItemIDs(_ ids: [UUID]) -> Set<UUID> {
		var seen = Set<UUID>()
		var duplicates = Set<UUID>()
		for id in ids where !seen.insert(id).inserted { duplicates.insert(id) }
		return seen.subtracting(duplicates)
	}
}

struct ScanExportRequest {
	var pages: [ScanPageReference]
	var kind: ScanExportKind
	var options: ScanExportOptions
	var targetBytes: Int64?
	var redactions: [ScanRedactionPlan]
	var displayName: String
	var manualReviewRevisions: [UUID: Int64] = [:]
	var identityLayout: ScanIdentityLayout? = nil
	var additionalQuarterTurns: [UUID: Int16] = [:]

	static func validatedReferences(for scan: Scan, selection: [ScanPageReference]? = nil) throws -> [ScanPageReference] {
		guard let active = try? ScanPageIdentityValidation.activeReferences(for: scan), !active.isEmpty else { throw ScanExportError.invalidPageIdentity }
		if let selection {
			let requested = Set(selection)
			guard !requested.isEmpty, requested.count == selection.count, requested.isSubset(of: Set(active)) else { throw ScanExportError.invalidPageIdentity }
		}
		return active
	}

	static func byteTarget(megabytes: Double?) throws -> Int64? {
		guard let megabytes else { return nil }
		let bytes = megabytes * 1_000_000
		guard megabytes.isFinite, megabytes > 0, bytes.isFinite, bytes < Double(Int64.max) else { throw ScanExportError.invalidRequest }
		let result = Int64(bytes.rounded(.down))
		guard result > 0 else { throw ScanExportError.invalidRequest }
		return result
	}
}

struct ScanIdentityConfirmedRequest {
	let request: ScanExportRequest
	let pageRevisions: [UUID: Int64]
}

enum ScanIdentityLayout: Hashable, Sendable { case pages, frontBack }

struct ScanExportArtifact {
	let id: UUID
	let kind: ScanExportArtifactKind
	let urls: [URL]
	let pageCount: Int
	let byteCount: Int64
	let targetMet: Bool
	let sourceRevisions: [UUID: Int64]
	let sourcePages: [ScanPageReference]
}

enum ScanExportError: Error {
	case invalidRequest, stale, unavailablePage, corruptPage, ocrReviewRequired, cancelled, artifactReleased
	case invalidPageIdentity, noExportableText, watermarkTooLong
	case pageFailed(reference: ScanPageReference, reason: ScanExportFailureReason)

	var pageReference: ScanPageReference? {
		guard case let .pageFailed(reference, _) = self else { return nil }
		return reference
	}
	var failureReason: ScanExportFailureReason? {
		guard case let .pageFailed(_, reason) = self else { return nil }
		return reason
	}
	var isCancellation: Bool { if case .cancelled = self { return true }; return false }
	var isContentFailure: Bool {
		switch self {
		case .corruptPage: return true
		case .pageFailed(_, let reason): return reason == .corruptImage || reason == .invalidMask || reason == .renderFailed || reason == .pdfDecodeFailed
		default: return false
		}
	}
}

enum ScanExportFailureReason: Equatable, Sendable {
	case unavailablePage, accessRevoked, staleRevision, corruptImage, invalidMask, ocrReviewRequired, renderFailed, pdfDecodeFailed
}

extension ScanExportError: LocalizedError {
	var errorDescription: String? {
		switch self {
		case .invalidRequest: return L10n.t("导出设置无效，请调整后重试。", "The export settings are not valid. Adjust them and try again.")
		case .invalidPageIdentity: return L10n.t("页面缺失或标识重复，请返回扫描件检查页面后重试。", "A page is missing or has a duplicate ID. Check the pages in the scan and try again.")
		case .noExportableText: return L10n.t("所选页面没有可导出的文字，请检查文字识别和遮挡，或改用 PDF 或图片。", "There’s no text to export from the selected pages. Check recognition and masks, or choose PDF or images.")
		case .watermarkTooLong: return L10n.t("水印无法完整显示，请缩短用途或水印文字后重试。", "The watermark won’t fit. Shorten the purpose or watermark text and try again.")
		case .stale: return L10n.t("内容已变化，请重新生成。", "The content changed. Prepare the export again.")
		case .unavailablePage: return L10n.t("扫描页已不存在或无法访问。", "A page no longer exists or cannot be opened.")
		case .corruptPage: return L10n.t("页面图片已损坏，无法导出。", "A page image is damaged and cannot be exported.")
		case .ocrReviewRequired: return L10n.t("需要先逐页核对，才能导出。", "Review every page before exporting.")
		case .cancelled: return L10n.t("导出已取消。", "The export was cancelled.")
		case .artifactReleased: return L10n.t("导出文件已失效，请重新生成。", "The exported file is no longer available. Prepare it again.")
		case .pageFailed(_, let reason):
			switch reason {
			case .unavailablePage: return L10n.t("扫描页已不存在或无法访问。", "A page no longer exists or cannot be opened.")
			case .accessRevoked: return L10n.t("访问授权已失效，请重新验证。", "Access expired. Authenticate again.")
			case .staleRevision: return L10n.t("页面内容已变化，请重新生成。", "The page changed. Prepare the export again.")
			case .corruptImage: return L10n.t("页面图片已损坏，无法导出。", "The page image is damaged and cannot be exported.")
			case .invalidMask: return L10n.t("无法定位号码遮挡区域，请核对这一页的识别结果或重新识别。", "The number mask could not be positioned. Check the recognized text on this page or run recognition again.")
			case .ocrReviewRequired: return L10n.t("需要先核对这一页，才能导出。", "Review this page before exporting.")
			case .renderFailed: return L10n.t("页面处理失败，请重试。", "The page could not be processed. Try again.")
			case .pdfDecodeFailed: return L10n.t("页面无法写入 PDF，请重试。", "The page could not be added to the PDF. Try again.")
			}
		}
	}
}

@MainActor
final class ScanExportService {
	private let access: ScanAccessSession
	private struct SafePage { let imageURL: URL; let rows: [ScanOCRValue] }
	private struct SourceSnapshot: Equatable {
		struct Document: Equatable {
			let objectID: NSManagedObjectID
			let locked: Bool
			let category: String?
			let watermark: String?
		}
		struct Page: Equatable {
			let objectID: NSManagedObjectID
			let content: Int32
			let image: Int32
			let ocr: Int32
			let rotation: Int16
			let order: Int32
		}
		var documents: [UUID: Document] = [:]
		var pages: [ScanPageReference: Page] = [:]
	}
	private struct ActiveExport {
		let directory: URL
		let artifact: ScanExportArtifact
		let safePages: [SafePage]?
		let sources: SourceSnapshot
		var sourceLocked: Bool { sources.documents.values.contains(where: \.locked) }
		var sourceScanIDs: [UUID] { Array(sources.documents.keys) }
		let metadataValidator: (@MainActor () throws -> Void)?
		let dependencies: [UUID]
	}
	private var activeExports: [UUID: ActiveExport] = [:]
	#if DEBUG
	static var pdfAssemblyHookForTesting: (@Sendable (ScanPageReference, URL) -> Void)?
	static var combinedPDFHookForTesting: (@Sendable (Int) -> Void)?
	static var identityFinalizeHookForTesting: (@Sendable (ScanPageReference, URL) -> Void)?
	#endif

	init(access: ScanAccessSession = .shared) { self.access = access }

	static func verificationContext(for context: NSManagedObjectContext) throws -> NSManagedObjectContext {
		guard let coordinator = context.persistentStoreCoordinator else { throw ScanExportError.stale }
		let verification = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
		verification.persistentStoreCoordinator = coordinator
		verification.stalenessInterval = 0
		return verification
	}

	private static func sourceSnapshot(scanIDs: [UUID], references: [ScanPageReference], in context: NSManagedObjectContext) throws -> SourceSnapshot {
		var snapshot = SourceSnapshot()
		let documents = Scan.fetchRequest()
		documents.predicate = NSPredicate(format: "id IN %@", scanIDs as NSArray)
		let scans = try context.fetch(documents)
		guard scans.count == scanIDs.count else { throw ScanExportError.stale }
		for scan in scans {
			guard !scan.isDeleted, scan.deletedAt == nil, !scan.objectID.isTemporaryID,
			      let id = scan.id, snapshot.documents[id] == nil else { throw ScanExportError.stale }
			snapshot.documents[id] = .init(objectID: scan.objectID, locked: scan.locked, category: scan.categoryRaw, watermark: scan.watermarkText)
		}
		guard !references.isEmpty else { return snapshot }
		let selected = Set(references)
		let pages = ScanCapture.fetchRequest()
		pages.predicate = NSPredicate(format: "deletedAt == nil AND parent IN %@ AND id IN %@", scans as NSArray, selected.map(\.pageID) as NSArray)
		pages.propertiesToFetch = ["id", "parent", "deletedAt", "contentRevision", "imageRevision", "ocrRevision", "rotationQuarterTurns", "order"]
		for page in try context.fetch(pages) {
			guard !page.isDeleted, page.deletedAt == nil, !page.objectID.isTemporaryID, let pageID = page.id,
			      let scanID = page.parent?.id, page.parent?.objectID == snapshot.documents[scanID]?.objectID else { throw ScanExportError.stale }
			let reference = ScanPageReference(scanID: scanID, pageID: pageID)
			guard selected.contains(reference) else { continue }
			guard snapshot.pages[reference] == nil else { throw ScanExportError.stale }
			snapshot.pages[reference] = .init(objectID: page.objectID, content: page.contentRevision, image: page.imageRevision, ocr: page.ocrRevision, rotation: page.rotationQuarterTurns, order: page.order)
		}
		guard snapshot.pages.count == selected.count else { throw ScanExportError.stale }
		return snapshot
	}

	private static func verifySources(_ expected: SourceSnapshot, in context: NSManagedObjectContext) throws {
		let scanIDs = Array(expected.documents.keys)
		let references = Array(expected.pages.keys)
		guard try sourceSnapshot(scanIDs: scanIDs, references: references, in: context) == expected,
		      try sourceSnapshot(scanIDs: scanIDs, references: references, in: verificationContext(for: context)) == expected else { throw ScanExportError.stale }
	}

	func saveIdentityCopy(from artifact: ScanExportArtifact, title: String, grant: ScanAccessGrant, context: NSManagedObjectContext) throws -> Scan {
		try validate(artifact, grant: grant, context: context)
		guard let record = activeExports[artifact.id], let safePages = record.safePages,
		      Self.sameArtifact(artifact, record.artifact), !safePages.isEmpty,
		      safePages.count == artifact.pageCount, artifact.sourcePages.count > 0,
		      let coordinator = context.persistentStoreCoordinator else { throw ScanExportError.artifactReleased }
		let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !cleanTitle.isEmpty, let first = try? Self.fetchPage(artifact.sourcePages[0], in: context) else { throw ScanExportError.invalidRequest }
		let sources = try artifact.sourcePages.map { reference -> (NSManagedObjectID, Int64, UUID, Bool) in
			let page = try Self.fetchPage(reference, in: context)
			guard Int64(page.capture.contentRevision) == artifact.sourceRevisions[reference.pageID],
			      page.scan.id == first.scan.id, page.scan.locked == record.sourceLocked else { throw ScanExportError.stale }
			return (page.capture.objectID, Int64(page.capture.contentRevision), reference.scanID, page.scan.locked)
		}
		let sourceCaptures = try artifact.sourcePages.map { try Self.fetchPage($0, in: context).capture }
		try ScanPageTransaction.validateNoPendingPageEdits(sourceCaptures)
		let finalPages: [(Data, Data, [ScanOCRValue])] = try safePages.map { page in
			let bytes = try Data(contentsOf: page.imageURL)
			guard let image = UIImage(data: bytes), image.cgImage != nil,
			      let thumbnail = image.resizeToWidth(min(360, image.size.width)).jpegData(compressionQuality: 0.75) else { throw ScanExportError.corruptPage }
			return (bytes, thumbnail, page.rows)
		}
		try validate(artifact, grant: grant, context: context)
		let coordinatorObjectID = try ScanPageTransaction.perform(coordinator: coordinator, mergingInto: [context]) { privateContext -> NSManagedObjectID in
			for (objectID, revision, scanID, locked) in sources {
				guard let page = try? privateContext.existingObject(with: objectID) as? ScanCapture,
				      page.deletedAt == nil, Int64(page.contentRevision) == revision,
				      let source = page.parent, source.id == scanID, source.deletedAt == nil, source.locked == locked else { throw ScanExportError.stale }
			}
			let copy: Scan = try ScanPageTransaction.insert(Scan.self, into: privateContext)
			copy.id = UUID(); copy.title = cleanTitle; copy.timestamp = Date(); copy.lastUpdate = Date()
			copy.categoryRaw = ScanCategory.identity.rawValue; copy.locked = record.sourceLocked
			for (index, value) in finalPages.enumerated() {
				let capture: ScanCapture = try ScanPageTransaction.insert(ScanCapture.self, into: privateContext)
				capture.id = UUID(); capture.timestamp = Date(); capture.order = Int32(index)
				capture.imageData = value.0; capture.thumbnailData = value.1
				capture.rotationQuarterTurns = 0; capture.imageRevision = 0; capture.contentRevision = 0; capture.ocrRevision = 0
				copy.addToCaptures(capture)
				for (rowIndex, row) in value.2.enumerated() {
					let item: ScanRecognizedItem = try ScanPageTransaction.insert(ScanRecognizedItem.self, into: privateContext)
					item.id = UUID(); item.timestamp = Date(); item.order = Int32(rowIndex)
					item.transcript = row.text; item.correctedText = nil; item.isSuppressed = false
					item.boxX = row.box.minX; item.boxY = row.box.minY; item.boxWidth = row.box.width; item.boxHeight = row.box.height
					capture.addToRecognizedItems(item)
				}
			}
			try copy.managedObjectContext?.obtainPermanentIDs(for: [copy] + copy.capturesArray + copy.capturesArray.flatMap(\.recognizedItemsArray))
			return copy.objectID
		}
		guard let copy = try? context.existingObject(with: coordinatorObjectID) as? Scan else { throw ScanExportError.invalidRequest }
		return copy
	}

	func identityPreviewURLs(for artifact: ScanExportArtifact, grant: ScanAccessGrant, context: NSManagedObjectContext) throws -> [URL] {
		try validate(artifact, grant: grant, context: context)
		guard let pages = activeExports[artifact.id]?.safePages, pages.count == artifact.pageCount,
		      pages.allSatisfy({ FileManager.default.fileExists(atPath: $0.imageURL.path) }) else { throw ScanExportError.artifactReleased }
		return pages.map(\.imageURL)
	}

	func prepare(_ request: ScanExportRequest, grant: ScanAccessGrant, context: NSManagedObjectContext, validateMetadata: (@MainActor () throws -> Void)? = nil, progress: @escaping (Int, Int) -> Void) async throws -> ScanExportArtifact {
		let pageIDs = Set(request.pages.map(\.pageID))
		guard !request.pages.isEmpty, request.pages.count <= Int(Int32.max),
			pageIDs.count == request.pages.count,
			Set(request.redactions.map(\.pageID)).count == request.redactions.count,
			Set(request.redactions.map(\.pageID)).isSubset(of: pageIDs),
			request.targetBytes.map({ $0 > 0 }) ?? true,
			request.redactions.allSatisfy({ $0.manualRects.allSatisfy(request.identityLayout == nil ? Self.validRect : Self.validInputRect) }),
			request.additionalQuarterTurns.allSatisfy({ pageIDs.contains($0.key) && (0...3).contains($0.value) }) else { throw ScanExportError.invalidRequest }
		try validateMetadata?()
		if let layout = request.identityLayout {
			guard Set(request.pages.map(\.scanID)).count == 1,
			      layout != .frontBack || request.pages.count == 2,
			      request.pages.allSatisfy({ request.manualReviewRevisions[$0.pageID] != nil }),
			      !(request.options.watermark ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ScanExportError.invalidRequest }
		}
		try validatePages(request.pages, revisions: nil, grant: grant, context: context)
		let sources = try Self.sourceSnapshot(scanIDs: Array(Set(request.pages.map(\.scanID))), references: request.pages, in: context)
		let taskID = UUID()
		let root = ScanExportTemporaryStorage.root
		try ScanExportTemporaryStorage.prepare(root: root)
		let directory = root.appendingPathComponent(taskID.uuidString, isDirectory: true)
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: directory.path)
		var published: [URL] = []
		var revisions: [UUID: Int64] = [:]
		var totalBytes: Int64 = 0
		let quality = request.options.quality
		var textPages: [String] = []
		let names = Self.outputNames(request: request, count: request.identityLayout == .frontBack ? 1 : request.pages.count)
		let plans = Dictionary(uniqueKeysWithValues: request.redactions.map { ($0.pageID, $0) })
		var renderedPages: [(ScanPageReference, URL, [ScanOCRValue])] = []
		var identityPages: [(ScanPageReference, URL, [ScanOCRValue])] = []
		do {
			for (index, ref) in request.pages.enumerated() {
				try Task.checkCancellation()
				let page = try Self.validatePage(ref, revision: nil, grant: grant, context: context, access: access)
				guard let imageData = page.capture.imageData else { throw ScanExportError.pageFailed(reference: ref, reason: .corruptImage) }
				let revision = Int64(page.capture.contentRevision)
				revisions[ref.pageID] = revision
				let needsPrivacyReview = request.identityLayout != nil || request.options.redactDigits || page.scan.scanCategory == .identity
				if needsPrivacyReview, request.manualReviewRevisions[ref.pageID] != revision {
					throw ScanExportError.pageFailed(reference: ref, reason: .ocrReviewRequired)
				}
				let plan = plans[ref.pageID]
				let items = page.capture.currentOCRItems
				let excluded = plan?.excludedAutomaticItemIDs ?? []
				guard excluded.isEmpty || (needsPrivacyReview && excluded.isSubset(of: ScanRedactionPlan.uniqueItemIDs(items.compactMap(\.id)))) else {
					throw ScanExportError.invalidRequest
				}
				let turns = Self.totalTurns(page.capture.rotationQuarterTurns, request.additionalQuarterTurns[ref.pageID] ?? 0)
				var rows: [ScanOCRValue] = []
				var automaticRects: [CGRect] = []
				for item in items {
					let box = CGRect(x: item.boxX, y: item.boxY, width: item.boxWidth, height: item.boxHeight)
					if needsPrivacyReview && item.requiresNumberMask {
						if let id = item.id, excluded.contains(id) { continue }
						guard let padded = ScanImageFX.numberMaskRect(for: box) else { throw ScanExportError.pageFailed(reference: ref, reason: .invalidMask) }
						automaticRects.append(ScanPageGeometry.rotated(padded, clockwiseQuarterTurns: turns))
						continue
					}
					guard let text = item.effectiveText, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
					rows.append(ScanOCRValue(id: item.id ?? UUID(), order: item.order, text: text, box: ScanPageGeometry.rotated(box, clockwiseQuarterTurns: turns)))
				}
				let manualRects = try (plan?.manualRects ?? []).map { rect -> CGRect in
					guard let clipped = Self.clippedRect(rect) else { throw ScanExportError.invalidRequest }
					return ScanPageGeometry.rotated(clipped, clockwiseQuarterTurns: turns)
				}
				let rects = automaticRects + manualRects
				let searchableRows = rows.filter { row in !rects.contains(where: { $0.intersects(row.box) }) }
				let filter = request.options.filter
				let watermark = request.identityLayout == .frontBack ? nil : (request.options.watermark ?? page.scan.watermarkText)
				let renderedData: Data
				do {
					renderedData = try await Self.render(imageData: imageData, rotationQuarterTurns: turns, filter: filter, quality: quality, watermark: watermark, rects: rects, kind: request.identityLayout == nil ? request.kind : .jpeg, rows: searchableRows)
				} catch let error as ScanExportError {
					if error.isCancellation { throw error }
					if case .watermarkTooLong = error { throw error }
					if case .corruptPage = error { throw ScanExportError.pageFailed(reference: ref, reason: .corruptImage) }
					throw ScanExportError.pageFailed(reference: ref, reason: .renderFailed)
				} catch {
					throw ScanExportError.pageFailed(reference: ref, reason: .renderFailed)
				}
				try Task.checkCancellation()
				try validateMetadata?()
				_ = try Self.validatePage(ref, revision: revision, grant: grant, context: context, access: access)
				let data = renderedData
				if request.identityLayout != nil {
					let safeRows = searchableRows.enumerated().map { index, row in ScanOCRValue(id: UUID(), order: Int32(index), text: row.text, originalText: row.text, box: row.box) }
					let intermediate = directory.appendingPathComponent(".safe-\(index).jpg")
					try data.write(to: intermediate, options: .atomic)
					identityPages.append((ref, intermediate, safeRows))
				} else if request.kind == .pdf {
					let intermediate = directory.appendingPathComponent(".page-\(index).jpg")
					try data.write(to: intermediate, options: .atomic)
					renderedPages.append((ref, intermediate, searchableRows))
				} else if request.kind == .text {
					textPages.append(String(decoding: data, as: UTF8.self))
				} else {
					let url = directory.appendingPathComponent(names[index])
					try data.write(to: url, options: .atomic)
					published.append(url)
					let (updatedBytes, overflow) = totalBytes.addingReportingOverflow(Int64(data.count))
					guard !overflow else { throw ScanExportError.invalidRequest }
					totalBytes = updatedBytes
				}
			progress(index + 1, request.pages.count)
			#if DEBUG && targetEnvironment(simulator) && !WIDGET
			if index == 0 { try await ScannerUITestHold.untilCancelled(.exportCancellation) }
			#endif
			}
			try Task.checkCancellation()
			// Revalidate source revisions and access immediately before files become visible to callers.
			for ref in request.pages {
				_ = try Self.validatePage(ref, revision: revisions[ref.pageID], grant: grant, context: context, access: access)
			}
			if let layout = request.identityLayout {
				identityPages = try await Self.finalizeIdentityPages(identityPages, layout: layout, paper: request.options.paper, quality: quality, watermark: request.options.watermark)
				try validateMetadata?()
				if request.kind == .jpeg {
					for (index, page) in identityPages.enumerated() {
						let url = directory.appendingPathComponent(names[index])
						try FileManager.default.copyItem(at: page.1, to: url); published.append(url)
						totalBytes += Int64((try Data(contentsOf: url)).count)
					}
				} else if request.kind == .text {
					guard identityPages.contains(where: { !$0.2.isEmpty }) else { throw ScanExportError.noExportableText }
					let purpose = (request.options.watermark ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
					let heading = L10n.t("用途标记（文本用途，不是视觉水印）：\(purpose)", "Purpose marker (text only, not a visual watermark): \(purpose)")
					let text = ([heading] + identityPages.flatMap { $0.2 }.map(\.text)).joined(separator: "\n")
					let data = text.data(using: .utf8) ?? Data()
					let url = directory.appendingPathComponent(names[0]); try data.write(to: url, options: .atomic)
					published = [url]; totalBytes = Int64(data.count)
				} else {
					renderedPages = identityPages
					let pdf = try await Self.pdfData(renderedPages, searchable: request.options.searchable, paper: request.options.paper, pagesAlreadyLaidOut: request.options.paper == .a4)
					try Task.checkCancellation()
					try validateMetadata?()
					for ref in request.pages { _ = try Self.validatePage(ref, revision: revisions[ref.pageID], grant: grant, context: context, access: access) }
					let url = directory.appendingPathComponent(names[0])
					try pdf.write(to: url, options: .atomic); published = [url]; totalBytes = Int64(pdf.count)
				}
			} else if request.kind == .text {
				guard textPages.contains(where: { !$0.isEmpty }) else { throw ScanExportError.noExportableText }
				let data = textPages.joined(separator: "\n\n").data(using: .utf8) ?? Data()
				let url = directory.appendingPathComponent(names[0])
				try data.write(to: url, options: .atomic)
				published = [url]
				totalBytes = Int64(data.count)
			} else if request.kind == .pdf {
				let pdf = try await Self.pdfData(renderedPages, searchable: request.options.searchable, paper: request.options.paper, pagesAlreadyLaidOut: request.identityLayout != nil && request.options.paper == .a4)
				try Task.checkCancellation()
				try validateMetadata?()
				for ref in request.pages {
					_ = try Self.validatePage(ref, revision: revisions[ref.pageID], grant: grant, context: context, access: access)
				}
				let url = directory.appendingPathComponent(names[0])
				try pdf.write(to: url, options: .atomic)
				published = [url]
				totalBytes = Int64(pdf.count)
			}
			let artifact = ScanExportArtifact(id: taskID, kind: Self.artifactKind(for: request.kind), urls: published, pageCount: request.identityLayout == .frontBack ? 1 : request.pages.count, byteCount: totalBytes, targetMet: request.targetBytes.map { totalBytes <= $0 } ?? true, sourceRevisions: revisions, sourcePages: request.pages)
			if request.kind != .text, !artifact.targetMet, let lower = Self.lowerQuality(quality) {
				var retry = request
				retry.options.quality = lower
				let smaller: ScanExportArtifact?
				do {
					smaller = try await prepare(retry, grant: grant, context: context, validateMetadata: validateMetadata, progress: progress)
				} catch ScanExportError.watermarkTooLong { smaller = nil }
				if let smaller {
					do {
						try Task.checkCancellation()
						guard activeExports[smaller.id]?.sources == sources else { throw ScanExportError.stale }
						try validate(smaller, grant: grant, context: context)
					} catch {
						release(smaller)
						throw error
					}
					try? FileManager.default.removeItem(at: directory)
					return smaller
				}
			}
			try Task.checkCancellation()
			try validateMetadata?()
			try validatePages(request.pages, revisions: revisions, grant: grant, context: context)
			try Self.verifySources(sources, in: context)
			activeExports[taskID] = ActiveExport(directory: directory, artifact: artifact, safePages: request.identityLayout == nil ? nil : identityPages.map { SafePage(imageURL: $0.1, rows: $0.2) }, sources: sources, metadataValidator: validateMetadata, dependencies: [])
			return artifact
		} catch {
			try? FileManager.default.removeItem(at: directory)
			if Task.isCancelled { throw ScanExportError.cancelled }
			throw error
		}
	}

	func validate(_ artifact: ScanExportArtifact, grant: ScanAccessGrant, context: NSManagedObjectContext) throws {
		try validate(artifact, jpegIndex: nil, grant: grant, context: context)
	}

	func validateForFolderSave(_ artifact: ScanExportArtifact, fileIndex: Int, grant: ScanAccessGrant, context: NSManagedObjectContext) throws {
		guard artifact.urls.indices.contains(fileIndex) else { throw ScanExportError.invalidRequest }
		let singlePageFiles = artifact.kind == .jpeg && artifact.urls.count == artifact.sourcePages.count
		try validate(artifact, jpegIndex: singlePageFiles ? fileIndex : nil, grant: grant, context: context)
	}

	private func validate(_ artifact: ScanExportArtifact, jpegIndex: Int?, grant: ScanAccessGrant, context: NSManagedObjectContext) throws {
		let urls = jpegIndex.map { [artifact.urls[$0]] } ?? artifact.urls
		guard let record = activeExports[artifact.id], Self.sameArtifact(artifact, record.artifact),
		      urls.allSatisfy({ $0.deletingLastPathComponent() == record.directory && FileManager.default.fileExists(atPath: $0.path) }) else { throw ScanExportError.artifactReleased }
		try validateSources(record.sourceScanIDs, grant: grant, context: context)
		let expected: SourceSnapshot
		if let jpegIndex {
			let reference = artifact.sourcePages[jpegIndex]
			guard let revision = artifact.sourceRevisions[reference.pageID],
			      let document = record.sources.documents[reference.scanID], let page = record.sources.pages[reference] else { throw ScanExportError.stale }
			_ = try Self.validatePage(reference, revision: revision, grant: grant, context: context, access: access)
			expected = SourceSnapshot(documents: [reference.scanID: document], pages: [reference: page])
		} else {
			try validatePages(artifact.sourcePages, revisions: artifact.sourceRevisions, grant: grant, context: context)
			expected = record.sources
		}
		try record.metadataValidator?()
		guard record.dependencies.allSatisfy({ activeExports[$0] != nil }) else { throw ScanExportError.artifactReleased }
		try Self.verifySources(expected, in: context)
	}

	func release(_ artifact: ScanExportArtifact) {
		guard let record = activeExports.removeValue(forKey: artifact.id), record.directory.lastPathComponent == artifact.id.uuidString else { return }
		try? FileManager.default.removeItem(at: record.directory)
	}

	func releaseGroup(_ artifacts: [ScanExportArtifact]) {
		var ids = Set<UUID>()
		var pending = artifacts.map(\.id)
		while let id = pending.popLast(), ids.insert(id).inserted {
			pending.append(contentsOf: activeExports[id]?.dependencies ?? [])
		}
		for id in ids {
			if let artifact = activeExports[id]?.artifact { release(artifact) }
		}
	}

	func prepareCSV(data: Data, displayName: String, scanIDs: [UUID], pages: [ScanPageReference], grant: ScanAccessGrant, context: NSManagedObjectContext, validateMetadata: @escaping @MainActor () throws -> Void) throws -> ScanExportArtifact {
		guard !scanIDs.isEmpty, Set(scanIDs).count == scanIDs.count,
			Set(pages.map(\.pageID)).count == pages.count,
			pages.allSatisfy({ scanIDs.contains($0.scanID) }) else { throw ScanExportError.invalidRequest }
		try validateSources(scanIDs, grant: grant, context: context)
		try validateMetadata()
		var revisions: [UUID: Int64] = [:]
		for page in pages {
			let source = try Self.validatePage(page, revision: nil, grant: grant, context: context, access: access)
			revisions[page.pageID] = Int64(source.capture.contentRevision)
		}
		let id = UUID()
		let directory = Self.exportDirectory(id)
		try Self.createExportDirectory(directory)
		do {
			let url = directory.appendingPathComponent(Self.safeDisplayName(displayName) + ".csv")
			try data.write(to: url, options: .atomic)
			try validateSources(scanIDs, grant: grant, context: context)
			for page in pages { _ = try Self.validatePage(page, revision: revisions[page.pageID], grant: grant, context: context, access: access) }
			try validateMetadata()
			let artifact = ScanExportArtifact(id: id, kind: .csv, urls: [url], pageCount: pages.count, byteCount: Int64(data.count), targetMet: true, sourceRevisions: revisions, sourcePages: pages)
			let sources = try Self.sourceSnapshot(scanIDs: scanIDs, references: pages, in: context)
			try Self.verifySources(sources, in: context)
			activeExports[id] = ActiveExport(directory: directory, artifact: artifact, safePages: nil, sources: sources, metadataValidator: validateMetadata, dependencies: [])
			return artifact
		} catch {
			try? FileManager.default.removeItem(at: directory)
			throw error
		}
	}

	func prepareCombinedPDF(parts: [ScanExportArtifact], displayName: String, grant: ScanAccessGrant, context: NSManagedObjectContext, validateMetadata: @escaping @MainActor () throws -> Void = {}) async throws -> ScanExportArtifact {
		guard !parts.isEmpty else { throw ScanExportError.invalidRequest }
		var scanIDs: [UUID] = []
		var pages: [ScanPageReference] = []
		var revisions: [UUID: Int64] = [:]
		var dependencies: [UUID] = []
		var pageCount = 0
		for artifact in parts {
			try validate(artifact, grant: grant, context: context)
			guard artifact.kind == .pdf, artifact.urls.count == 1,
				let source = activeExports[artifact.id], artifact.pageCount > 0 else { throw ScanExportError.invalidRequest }
			for scanID in source.sourceScanIDs where !scanIDs.contains(scanID) { scanIDs.append(scanID) }
			pages.append(contentsOf: artifact.sourcePages)
			for (pageID, revision) in artifact.sourceRevisions {
				if let existing = revisions[pageID], existing != revision { throw ScanExportError.stale }
				revisions[pageID] = revision
			}
			dependencies.append(artifact.id)
			dependencies.append(contentsOf: source.dependencies)
			let (nextPageCount, overflow) = pageCount.addingReportingOverflow(artifact.pageCount)
			guard !overflow else { throw ScanExportError.invalidRequest }
			pageCount = nextPageCount
		}
		guard !scanIDs.isEmpty, !pages.isEmpty, pageCount > 0 else { throw ScanExportError.invalidRequest }
		try validateSources(scanIDs, grant: grant, context: context)
		try validateMetadata()
		for artifact in parts { try validate(artifact, grant: grant, context: context) }
		let id = UUID()
		let directory = Self.exportDirectory(id)
		try Self.createExportDirectory(directory)
		let url = directory.appendingPathComponent(Self.safeDisplayName(displayName) + ".pdf")
		let sourceURLs = parts.map { $0.urls[0] }
		let expectedPageCounts = parts.map(\.pageCount)
		#if DEBUG
		let assemblyHook = Self.combinedPDFHookForTesting
		#else
		let assemblyHook: (@Sendable (Int) -> Void)? = nil
		#endif
		do {
			let assembly = Task.detached(priority: .userInitiated) { () throws -> Void in
				let combined = PDFDocument()
				var assembledPageCount = 0
				for (sourceIndex, sourceURL) in sourceURLs.enumerated() {
					guard !Task.isCancelled, let source = PDFDocument(url: sourceURL), source.pageCount == expectedPageCounts[sourceIndex] else {
						if Task.isCancelled { throw ScanExportError.cancelled }
						throw ScanExportError.corruptPage
					}
					for index in 0..<source.pageCount {
						if Task.isCancelled { throw ScanExportError.cancelled }
						assemblyHook?(assembledPageCount)
						if Task.isCancelled { throw ScanExportError.cancelled }
						guard let page = source.page(at: index)?.copy() as? PDFPage else { throw ScanExportError.corruptPage }
						combined.insert(page, at: combined.pageCount)
						assembledPageCount += 1
					}
				}
				guard !Task.isCancelled else { throw ScanExportError.cancelled }
				guard assembledPageCount == pageCount, combined.pageCount == pageCount,
					combined.write(to: url), let reopened = PDFDocument(url: url), reopened.pageCount == pageCount else { throw ScanExportError.corruptPage }
			}
			try await withTaskCancellationHandler(operation: { try await assembly.value }, onCancel: { assembly.cancel() })
			guard !Task.isCancelled else { throw ScanExportError.cancelled }
			try validateSources(scanIDs, grant: grant, context: context)
			try validateMetadata()
			for artifact in parts { try validate(artifact, grant: grant, context: context) }
			let byteCount = Int64((try url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
			let artifact = ScanExportArtifact(id: id, kind: .pdf, urls: [url], pageCount: pageCount, byteCount: byteCount, targetMet: parts.allSatisfy(\.targetMet), sourceRevisions: revisions, sourcePages: pages)
			let sources = try Self.sourceSnapshot(scanIDs: scanIDs, references: pages, in: context)
			activeExports[id] = ActiveExport(directory: directory, artifact: artifact, safePages: nil, sources: sources, metadataValidator: validateMetadata, dependencies: Array(Set(dependencies)))
			return artifact
		} catch {
			try? FileManager.default.removeItem(at: directory)
			throw error
		}
	}

	func prepareArchive(parts: [(artifact: ScanExportArtifact, names: [String])], displayName: String, grant: ScanAccessGrant, context: NSManagedObjectContext, validateMetadata: @escaping @MainActor () throws -> Void) async throws -> ScanExportArtifact {
		guard !parts.isEmpty else { throw ScanExportError.invalidRequest }
		var names: [String] = []
		var files: [URL] = []
		var scanIDs: [UUID] = []
		var pages: [ScanPageReference] = []
		var revisions: [UUID: Int64] = [:]
		var dependencies: [UUID] = []
		var pageCount = 0
		for part in parts {
			try validate(part.artifact, grant: grant, context: context)
			guard part.names.count == part.artifact.urls.count else { throw ScanExportError.invalidRequest }
			for name in part.names {
				guard try ScanExportArchive.normalizeMemberName(name) == name else { throw ScanExportError.invalidRequest }
			}
			names.append(contentsOf: part.names); files.append(contentsOf: part.artifact.urls)
			pageCount += part.artifact.pageCount
			for scanID in activeExports[part.artifact.id]?.sourceScanIDs ?? [] where !scanIDs.contains(scanID) { scanIDs.append(scanID) }
			for reference in part.artifact.sourcePages where !pages.contains(reference) { pages.append(reference) }
			for (pageID, revision) in part.artifact.sourceRevisions {
				if let existing = revisions[pageID], existing != revision { throw ScanExportError.stale }
				revisions[pageID] = revision
			}
			dependencies.append(part.artifact.id)
			dependencies.append(contentsOf: activeExports[part.artifact.id]?.dependencies ?? [])
		}
		guard Set(names).count == names.count, !files.isEmpty else { throw ScanExportError.invalidRequest }
		try validateSources(scanIDs, grant: grant, context: context)
		try validateMetadata()
		let id = UUID()
		let directory = Self.exportDirectory(id)
		try Self.createExportDirectory(directory)
		let destination = directory.appendingPathComponent(Self.safeDisplayName(displayName) + ".zip")
		do {
			let archive = Task.detached(priority: .userInitiated) {
				try ScanExportArchive.zip(files: files, names: names, destination: destination)
			}
			try await withTaskCancellationHandler(operation: { _ = try await archive.value }, onCancel: { archive.cancel() })
			guard !Task.isCancelled else { throw ScanExportError.cancelled }
			for part in parts { try validate(part.artifact, grant: grant, context: context) }
			try validateSources(scanIDs, grant: grant, context: context)
			try validateMetadata()
			let byteCount = try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init) ?? 0
			let artifact = ScanExportArtifact(id: id, kind: .zip, urls: [destination], pageCount: pageCount, byteCount: byteCount, targetMet: parts.allSatisfy { $0.artifact.targetMet }, sourceRevisions: revisions, sourcePages: pages)
			let sources = try Self.sourceSnapshot(scanIDs: scanIDs, references: pages, in: context)
			activeExports[id] = ActiveExport(directory: directory, artifact: artifact, safePages: nil, sources: sources, metadataValidator: validateMetadata, dependencies: Array(Set(dependencies)))
			return artifact
		} catch {
			try? FileManager.default.removeItem(at: directory)
			throw error
		}
	}

	private func validateSources(_ ids: [UUID], grant: ScanAccessGrant, context: NSManagedObjectContext) throws {
		guard !ids.isEmpty, Set(ids).count == ids.count else { throw ScanExportError.invalidRequest }
		let scans = try ids.map { try Self.fetchScan($0, in: context) }
		try access.validate(grant, scans: scans)
	}

	private static func fetchScan(_ id: UUID, in context: NSManagedObjectContext) throws -> Scan {
		let scan: Scan
		do { scan = try ScanPageIdentityValidation.uniqueScan(with: id, in: context) }
		catch { throw ScanExportError.unavailablePage }
		guard scan.deletedAt == nil else { throw ScanExportError.unavailablePage }
		return scan
	}

	private static func artifactKind(for kind: ScanExportKind) -> ScanExportArtifactKind {
		switch kind { case .pdf: return .pdf; case .jpeg: return .jpeg; case .text: return .text }
	}

	private static func exportDirectory(_ id: UUID) -> URL {
		ScanExportTemporaryStorage.root.appendingPathComponent(id.uuidString, isDirectory: true)
	}

	private static func createExportDirectory(_ directory: URL) throws {
		try ScanExportTemporaryStorage.prepare(root: ScanExportTemporaryStorage.root)
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: directory.path)
	}

	private static func safeDisplayName(_ value: String) -> String {
		let name = value.sanitized().whitespaceCondensed()
		return name.isEmpty || name == "." || name == ".." ? L10n.t("收据导出", "Receipt export") : name
	}

	private struct SourcePage { let scan: Scan; let capture: ScanCapture }
	private static func render(imageData: Data, rotationQuarterTurns: Int16, filter: ScanExportFilter, quality: ScanExportQuality, watermark: String?, rects: [CGRect], kind: ScanExportKind, rows: [ScanOCRValue]) async throws -> Data {
		let renderTask = Task.detached(priority: .userInitiated) { () throws -> Data in
			try Task.checkCancellation()
			guard let source = UIImage(data: imageData), let cgImage = source.cgImage else { throw ScanExportError.corruptPage }
			let orientation: UIImage.Orientation
			switch ((Int(rotationQuarterTurns) % 4) + 4) % 4 {
			case 1: orientation = .right
			case 2: orientation = .down
			case 3: orientation = .left
			default: orientation = .up
			}
			let image = UIImage(cgImage: cgImage, scale: source.scale, orientation: orientation)
			try Task.checkCancellation()
			if kind == .text { return rows.map(\.text).joined(separator: "\n").data(using: .utf8) ?? Data() }
			guard let processed = ScanImageFX.applyExport(image, filter: filter, maxWidth: quality.maxWidth, quality: quality.jpegQuality, watermark: watermark, redactionRects: rects) else { throw ScanExportError.watermarkTooLong }
			try Task.checkCancellation()
			guard let data = processed.jpegData(compressionQuality: quality.jpegQuality) else { throw ScanExportError.corruptPage }
			return data
		}
		return try await withTaskCancellationHandler(operation: { try await renderTask.value }, onCancel: { renderTask.cancel() })
	}

	private static func finalizeIdentityPages(_ pages: [(ScanPageReference, URL, [ScanOCRValue])], layout: ScanIdentityLayout, paper: ScanExportPaper, quality: ScanExportQuality, watermark: String?) async throws -> [(ScanPageReference, URL, [ScanOCRValue])] {
		let hook: (@Sendable (ScanPageReference, URL) -> Void)?
		#if DEBUG
		hook = Self.identityFinalizeHookForTesting
		#else
		hook = nil
		#endif
		let task = Task.detached(priority: .userInitiated) { () throws -> [(ScanPageReference, URL, [ScanOCRValue])] in
			var values = pages
			try Task.checkCancellation()
			if layout == .frontBack {
				guard values.count == 2, let front = UIImage(contentsOfFile: values[0].1.path), let back = UIImage(contentsOfFile: values[1].1.path) else { throw ScanExportError.invalidRequest }
				try Task.checkCancellation()
				hook?(values[0].0, values[0].1)
				let (finalBytes, mappedRows) = try autoreleasepool { () throws -> (Data, [ScanOCRValue]) in
					let placement = ScanImageFX.identityLayout(front: front.size, back: back.size)
					let composed = ScanImageFX.composeIdentity(front: front, back: back)
					guard let processed = ScanImageFX.applyExport(composed, filter: .color, maxWidth: quality.maxWidth, quality: quality.jpegQuality, watermark: watermark, redactionRects: []) else { throw ScanExportError.watermarkTooLong }
					guard let bytes = processed.jpegData(compressionQuality: quality.jpegQuality) else { throw ScanExportError.corruptPage }
					let rows = values.enumerated().flatMap { side, page in
						page.2.map { row -> ScanOCRValue in
							let frame = side == 0 ? placement.frontRect : placement.backRect
							return ScanOCRValue(order: 0, text: row.text, originalText: row.text, box: CGRect(x: (frame.minX + row.box.minX * frame.width) / placement.size.width, y: (placement.size.height - frame.maxY + row.box.minY * frame.height) / placement.size.height, width: row.box.width * frame.width / placement.size.width, height: row.box.height * frame.height / placement.size.height))
						}
					}.enumerated().map { index, row in ScanOCRValue(order: Int32(index), text: row.text, originalText: row.text, box: row.box) }
					return (bytes, rows)
				}
				try Task.checkCancellation()
				let url = values[0].1.deletingLastPathComponent().appendingPathComponent(".safe-composed.jpg")
				try finalBytes.write(to: url, options: .atomic)
				values = [(values[0].0, url, mappedRows)]
			}
			if paper == .a4 {
				var laidOut: [(ScanPageReference, URL, [ScanOCRValue])] = []
				for (reference, sourceURL, rows) in values {
					try Task.checkCancellation()
					hook?(reference, sourceURL)
					let (bytes, mapped) = try autoreleasepool { () throws -> (Data, [ScanOCRValue]) in
						guard let source = UIImage(contentsOfFile: sourceURL.path), let output = source.fittedOnA4(pixelWidth: Int(quality.maxWidth)),
						      let bytes = output.jpegData(compressionQuality: quality.jpegQuality) else { throw ScanExportError.corruptPage }
						let content = ScanA4.contentRect(for: source.size)
						let mapped = rows.map { row in ScanOCRValue(order: row.order, text: row.text, originalText: row.originalText, box: CGRect(x: (content.minX + row.box.minX * content.width) / ScanA4.size.width, y: (content.minY + row.box.minY * content.height) / ScanA4.size.height, width: row.box.width * content.width / ScanA4.size.width, height: row.box.height * content.height / ScanA4.size.height)) }
						return (bytes, mapped)
					}
					try Task.checkCancellation()
					let url = sourceURL.deletingLastPathComponent().appendingPathComponent(".safe-a4-\(UUID().uuidString).jpg")
					try bytes.write(to: url, options: .atomic)
					try? FileManager.default.removeItem(at: sourceURL)
					laidOut.append((reference, url, mapped))
				}
				values = laidOut
			}
			return values
		}
		return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
	}
	private static func fetchPage(_ ref: ScanPageReference, in context: NSManagedObjectContext) throws -> SourcePage {
		let request = ScanCapture.fetchRequest()
		request.predicate = NSPredicate(format: "id == %@ AND deletedAt == nil AND parent.id == %@ AND parent.deletedAt == nil", ref.pageID as NSUUID, ref.scanID as NSUUID)
		request.fetchLimit = 2
		let matches = try context.fetch(request)
		guard matches.count == 1, let capture = matches.first, !capture.isDeleted, !capture.objectID.isTemporaryID,
			let scan = capture.parent, scan.id == ref.scanID, capture.deletedAt == nil else { throw ScanExportError.unavailablePage }
		return SourcePage(scan: scan, capture: capture)
	}

	private func validatePages(_ pages: [ScanPageReference], revisions: [UUID: Int64]?, grant: ScanAccessGrant, context: NSManagedObjectContext) throws {
		var checkedScans = Set<UUID>()
		for reference in pages {
			let revision = revisions?[reference.pageID]
			guard revisions == nil || revision != nil else { throw ScanExportError.stale }
			let page = try Self.validatePage(reference, revision: revision, grant: grant, context: context, access: access)
			if checkedScans.insert(reference.scanID).inserted {
				_ = try ScanExportRequest.validatedReferences(for: page.scan)
			}
		}
	}

	private static func validatePage(_ reference: ScanPageReference, revision: Int64?, grant: ScanAccessGrant, context: NSManagedObjectContext, access: ScanAccessSession) throws -> SourcePage {
		let page: SourcePage
		do { page = try fetchPage(reference, in: context) }
		catch { throw ScanExportError.pageFailed(reference: reference, reason: .unavailablePage) }
		if let revision, Int64(page.capture.contentRevision) != revision {
			throw ScanExportError.pageFailed(reference: reference, reason: .staleRevision)
		}
		do { try access.validate(grant, scans: [page.scan]) }
		catch { throw ScanExportError.pageFailed(reference: reference, reason: .accessRevoked) }
		return page
	}
	private static func validInputRect(_ rect: CGRect) -> Bool {
		rect.origin.x.isFinite && rect.origin.y.isFinite && rect.width.isFinite && rect.height.isFinite && rect.width > 0 && rect.height > 0
	}
	private static func validRect(_ rect: CGRect) -> Bool {
		rect.origin.x.isFinite && rect.origin.y.isFinite && rect.width.isFinite && rect.height.isFinite && rect.minX >= 0 && rect.minY >= 0 && rect.width >= 0 && rect.height >= 0 && rect.maxX <= 1 && rect.maxY <= 1
	}
	private static func clippedRect(_ rect: CGRect) -> CGRect? {
		guard validInputRect(rect), rect.maxX.isFinite, rect.maxY.isFinite else { return nil }
		let clipped = rect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
		return clipped.isNull || clipped.isEmpty ? nil : clipped
	}
	private static func totalTurns(_ stored: Int16, _ extra: Int16) -> Int16 {
		Int16(((Int(stored) + Int(extra)) % 4 + 4) % 4)
	}
	private static func sameArtifact(_ lhs: ScanExportArtifact, _ rhs: ScanExportArtifact) -> Bool {
		lhs.id == rhs.id && lhs.kind == rhs.kind && lhs.urls == rhs.urls && lhs.pageCount == rhs.pageCount && lhs.byteCount == rhs.byteCount && lhs.targetMet == rhs.targetMet && lhs.sourceRevisions == rhs.sourceRevisions && lhs.sourcePages == rhs.sourcePages
	}
	private static func lowerQuality(_ selected: ScanExportQuality) -> ScanExportQuality? {
		let all = ScanExportQuality.allCases
		guard let index = all.firstIndex(of: selected), index > 0 else { return nil }
		return all[index - 1]
	}
	private static func outputNames(request: ScanExportRequest, count: Int) -> [String] {
		let trimmed = String(request.displayName.sanitized().whitespaceCondensed().drop(while: { $0 == "." || $0 == " " }))
		let base = trimmed.isEmpty ? L10n.t("扫描件", "Scan") : trimmed
		switch request.kind {
		case .pdf: return ["\(base).pdf"]
		case .text: return ["\(base).txt"]
		case .jpeg: return (0..<count).map { "\(base)-\($0 + 1).jpg" }
		}
	}
	private static func data(_ image: UIImage, kind: ScanExportKind, searchable: Bool, paper: ScanExportPaper, rows: [ScanOCRValue], redactionRects: [CGRect]) -> Data? {
		switch kind {
		case .jpeg: return image.jpegData(compressionQuality: 0.92)
		case .text: return rows.map(\.text).joined(separator: "\n").data(using: .utf8)
		case .pdf: return nil
		}
	}
	private static func pdfData(_ pages: [(ScanPageReference, URL, [ScanOCRValue])], searchable: Bool, paper: ScanExportPaper, pagesAlreadyLaidOut: Bool = false) async throws -> Data {
		guard let firstPage = pages.first else { throw ScanExportError.invalidRequest }
		let testHook: (@Sendable (ScanPageReference, URL) -> Void)?
		#if DEBUG
		testHook = Self.pdfAssemblyHookForTesting
		#else
		testHook = nil
		#endif
		let assemblyTask = Task.detached(priority: .userInitiated) { () throws -> Data in
			guard let firstImage = UIImage(contentsOfFile: firstPage.1.path) else {
				throw ScanExportError.pageFailed(reference: firstPage.0, reason: .pdfDecodeFailed)
			}
			let firstSize = paper == .a4 ? ScanA4.size : firstImage.size
			var failedPage: ScanPageReference?
			var canceled = false
			let data = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: firstSize)).pdfData { context in
				for (reference, url, rows) in pages {
					if Task.isCancelled { canceled = true; break }
					testHook?(reference, url)
					if Task.isCancelled { canceled = true; break }
					autoreleasepool {
						guard let image = UIImage(contentsOfFile: url.path) else { failedPage = reference; return }
						let size = paper == .a4 ? ScanA4.size : image.size
						context.beginPage(withBounds: CGRect(origin: .zero, size: size), pageInfo: [:])
						let imageRect = paper == .a4 && !pagesAlreadyLaidOut ? ScanA4.drawRect(for: image.size) : CGRect(origin: .zero, size: size)
						image.draw(in: imageRect)
						if searchable {
							let bounds = paper == .a4 && !pagesAlreadyLaidOut ? ScanA4.contentRect(for: image.size) : CGRect(origin: .zero, size: size)
							let cg = context.cgContext
							cg.saveGState(); cg.translateBy(x: 0, y: size.height); cg.scaleBy(x: 1, y: -1)
							for row in rows where row.box.width > 0 && row.box.height > 0 {
								let rect = CGRect(x: bounds.minX + row.box.minX * bounds.width, y: bounds.minY + row.box.minY * bounds.height, width: row.box.width * bounds.width, height: row.box.height * bounds.height)
								ScanPDFInvisibleText.draw(row.text, in: rect, context: cg)
							}
							cg.restoreGState()
						}
					}
					if failedPage != nil || Task.isCancelled { canceled = Task.isCancelled; break }
				}
			}
			if Task.isCancelled || canceled { throw ScanExportError.cancelled }
			if let failedPage { throw ScanExportError.pageFailed(reference: failedPage, reason: .pdfDecodeFailed) }
			return data
		}
		return try await withTaskCancellationHandler(operation: { try await assemblyTask.value }, onCancel: { assemblyTask.cancel() })
	}
}

enum ScanExportArchive {
	#if DEBUG
	static var archiveHookForTesting: (@Sendable (Int) -> Void)?
	#endif

	static func zip(files: [URL], names: [String], destination: URL) throws -> URL {
		guard !files.isEmpty, files.count == names.count else { throw ScanExportError.invalidRequest }
		let normalized = try names.map(normalizeMemberName)
		guard Set(normalized).count == normalized.count else { throw ScanExportError.invalidRequest }
		let root = ScanExportTemporaryStorage.root
		try ScanExportTemporaryStorage.prepare(root: root)
		let stage = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
		try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: stage) }
		let contents = stage.appendingPathComponent(asciiLabel(destination.deletingPathExtension().lastPathComponent, fallback: "files"), isDirectory: true)
		try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
		for (index, pair) in Swift.zip(files, normalized).enumerated() {
			if Task.isCancelled { throw ScanExportError.cancelled }
			#if DEBUG
			archiveHookForTesting?(index)
			#endif
			if Task.isCancelled { throw ScanExportError.cancelled }
			let (source, name) = pair
			let target = contents.appendingPathComponent(name)
			try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
			try FileManager.default.copyItem(at: source, to: target)
		}
		try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
		if Task.isCancelled { throw ScanExportError.cancelled }
		var coordinationError: NSError?
		var copyError: Error?
		var called = false
		NSFileCoordinator().coordinate(readingItemAt: contents, options: .forUploading, error: &coordinationError) { uploadURL in
			called = true
			do { try FileManager.default.copyItem(at: uploadURL, to: destination) } catch { copyError = error }
		}
		if let coordinationError { throw coordinationError }
		if let copyError { throw copyError }
		if Task.isCancelled { throw ScanExportError.cancelled }
		let signature = (try? FileHandle(forReadingFrom: destination)).flatMap { handle -> Data? in
			defer { try? handle.close() }
			return try? handle.read(upToCount: 4)
		}
		guard called, signature == Data([0x50, 0x4b, 0x03, 0x04]) else { throw ScanExportError.corruptPage }
		return destination
	}

	static func asciiLabel(_ value: String, fallback: String) -> String {
		let latin = value.applyingTransform(StringTransform("Any-Latin; Latin-ASCII"), reverse: false) ?? ""
		let words = latin.split(whereSeparator: { !($0.isASCII && ($0.isLetter || $0.isNumber)) })
		let label = String(words.joined(separator: "-").prefix(48))
		return label.isEmpty ? fallback : label
	}

	static func normalizeMemberName(_ name: String) throws -> String {
		guard !name.contains(":"), name.unicodeScalars.allSatisfy({ $0.isASCII && !CharacterSet.controlCharacters.contains($0) }) else { throw ScanExportError.invalidRequest }
		let path = name.replacingOccurrences(of: "\\", with: "/")
		let parts = path.split(separator: "/", omittingEmptySubsequences: false)
		guard !path.hasPrefix("/"), !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw ScanExportError.invalidRequest }
		return parts.joined(separator: "/")
	}
}
