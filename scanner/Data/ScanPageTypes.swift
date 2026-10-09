import Foundation

#if !WIDGET
import CoreData
#endif

#if !WIDGET
struct ScanPageReference: Hashable, Codable {
	let scanID: UUID
	let pageID: UUID
}

enum ScanPageIdentityError: Error { case invalid }

enum ScanPageIdentityValidation {
	static func uniqueScan(with id: UUID, in context: NSManagedObjectContext, expectedObjectID: NSManagedObjectID? = nil) throws -> Scan {
		let request = NSFetchRequest<Scan>(entityName: "Scan")
		request.predicate = NSPredicate(format: "id == %@", id as NSUUID)
		request.fetchLimit = 2
		let matches = try context.fetch(request)
		guard matches.count == 1, let scan = matches.first,
			!scan.isDeleted, !scan.objectID.isTemporaryID, scan.id == id,
			expectedObjectID.map({ scan.objectID == $0 }) ?? true else {
			throw ScanPageIdentityError.invalid
		}
		return scan
	}

	static func activeReferences(for scan: Scan) throws -> [ScanPageReference] {
		guard !scan.isDeleted, scan.deletedAt == nil, !scan.objectID.isTemporaryID,
			let scanID = scan.id, let context = scan.managedObjectContext else { throw ScanPageIdentityError.invalid }
		_ = try uniqueScan(with: scanID, in: context, expectedObjectID: scan.objectID)
		let pages = scan.activeCaptures
		let pageIDs = pages.compactMap(\.id)
		guard pageIDs.count == pages.count,
			Set(pageIDs).count == pageIDs.count,
			pages.allSatisfy({ !$0.isDeleted && !$0.objectID.isTemporaryID }) else {
			throw ScanPageIdentityError.invalid
		}
		return pageIDs.map { ScanPageReference(scanID: scanID, pageID: $0) }
	}
}

struct ScanOCRValue: Sendable {
	let id: UUID
	let order: Int32
	let text: String
	let originalText: String
	let box: CGRect

	init(id: UUID = UUID(), order: Int32, text: String, originalText: String? = nil, box: CGRect) {
		self.id = id
		self.order = order
		self.text = text
		self.originalText = originalText ?? text
		self.box = box
	}
}
#endif

enum ScanPageGeometry {
	static func rotated(_ rect: CGRect, clockwiseQuarterTurns: Int16) -> CGRect {
		let turns = ((Int(clockwiseQuarterTurns) % 4) + 4) % 4
		var result = rect
		for _ in 0..<turns {
			result = CGRect(x: result.minY, y: 1 - result.maxX, width: result.height, height: result.width)
		}
		return result
	}

	static func aspectFillRect(_ normalizedRect: CGRect, sourceSize: CGSize, clockwiseQuarterTurns: Int16, containerSize: CGSize) -> CGRect {
		guard sourceSize.width.isFinite, sourceSize.height.isFinite, containerSize.width.isFinite, containerSize.height.isFinite,
			normalizedRect.minX.isFinite, normalizedRect.minY.isFinite, normalizedRect.width.isFinite, normalizedRect.height.isFinite,
			sourceSize.width > 0, sourceSize.height > 0, containerSize.width > 0, containerSize.height > 0,
			normalizedRect.width > 0, normalizedRect.height > 0 else { return .zero }
		let turns = ((Int(clockwiseQuarterTurns) % 4) + 4) % 4
		let displaySize = turns.isMultiple(of: 2) ? sourceSize : CGSize(width: sourceSize.height, height: sourceSize.width)
		let scale = max(containerSize.width / displaySize.width, containerSize.height / displaySize.height)
		let renderedWidth = displaySize.width * scale
		let renderedHeight = displaySize.height * scale
		let cropX = (renderedWidth - containerSize.width) / 2
		let cropY = (renderedHeight - containerSize.height) / 2
		return CGRect(
			x: normalizedRect.minX * renderedWidth - cropX,
			y: (1 - normalizedRect.maxY) * renderedHeight - cropY,
			width: normalizedRect.width * renderedWidth,
			height: normalizedRect.height * renderedHeight
		)
	}
}
