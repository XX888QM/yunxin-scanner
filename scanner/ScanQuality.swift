import UIKit
import CoreImage

enum ScanQualityIssue: Equatable, Sendable {
	case possibleBlur, possibleGlare, possibleCrop, insufficientEvidence
}

enum ScanQuality {
	private enum Threshold {
		static let maxLongEdge = 1_024
		static let minimumGlobalDeviation = 4.0
		static let blurLaplacianVariance = 2_700.0
		static let cropMargin = 0.015
		static let roiMarginX = 0.012
		static let roiMarginY = 0.018
		static let minimumTextRegionPixels = 8.0
		static let glareBrightness = 242.0
		static let glareBrightFraction = 0.72
		static let glareMaximumVariance = 18.0
		static let glareNeighborVariance = 36.0
		static let glareMinimumPageFraction = 0.025
		static let glareMaximumPageFraction = 0.2
		static let glareGridDimension = 16
		static let glareMinimumCellPixels = 8
	}

	// ponytail: fixed local heuristics can miss non-text blur and uneven glare; per-device calibration and labeled samples are the upgrade path.
	static func assess(image: UIImage, textRects: [CGRect]) -> [ScanQualityIssue] {
		guard let source = image.cgImage, source.width > 32, source.height > 32 else { return [.insufficientEvidence] }
		let scale = min(1, Double(Threshold.maxLongEdge) / Double(max(source.width, source.height)))
		let width = max(1, Int((Double(source.width) * scale).rounded()))
		let height = max(1, Int((Double(source.height) * scale).rounded()))
		var pixels = [UInt8](repeating: 255, count: width * height)
		let colorSpace = CGColorSpaceCreateDeviceGray()
		let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
			guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: colorSpace, bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
			context.interpolationQuality = .high
			context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
			return true
		}
		guard rendered else { return [.insufficientEvidence] }
		let deviation = standardDeviation(pixels)
		guard deviation >= Threshold.minimumGlobalDeviation else { return [.insufficientEvidence] }
		let boxes = textRects.filter { rect in
			rect.minX.isFinite && rect.minY.isFinite && rect.maxX.isFinite && rect.maxY.isFinite &&
				rect.width.isFinite && rect.height.isFinite && rect.width > 0 && rect.height > 0 &&
				abs(rect.minX) <= 2 && abs(rect.minY) <= 2 && abs(rect.maxX) <= 2 && abs(rect.maxY) <= 2
		}
		guard !boxes.isEmpty else { return [.insufficientEvidence] }
		var issues: [ScanQualityIssue] = []
		if boxes.contains(where: { $0.minX <= Threshold.cropMargin || $0.minY <= Threshold.cropMargin || $0.maxX >= 1 - Threshold.cropMargin || $0.maxY >= 1 - Threshold.cropMargin || $0.minX < 0 || $0.minY < 0 || $0.maxX > 1 || $0.maxY > 1 }) {
			issues.append(.possibleCrop)
		}
		let laplacian = laplacianVariances(pixels, width: width, height: height, boxes: boxes)
		let sharpness = median(laplacian)
		if let sharpness {
			if sharpness < Threshold.blurLaplacianVariance { issues.append(.possibleBlur) }
		} else {
			issues.append(.insufficientEvidence)
		}
		if hasGlare(pixels, width: width, height: height, boxes: boxes) { issues.append(.possibleGlare) }
		return issues.isEmpty ? [] : issues
	}

	private static func standardDeviation(_ pixels: [UInt8]) -> Double {
		let mean = Double(pixels.reduce(0) { $0 + Int($1) }) / Double(pixels.count)
		let variance = pixels.reduce(0.0) { $0 + pow(Double($1) - mean, 2) } / Double(pixels.count)
		return sqrt(variance)
	}

	private static func laplacianVariances(_ pixels: [UInt8], width: Int, height: Int, boxes: [CGRect]) -> [Double] {
		boxes.compactMap { box in
			guard Double(box.width) * Double(width) >= Threshold.minimumTextRegionPixels,
			      Double(box.height) * Double(height) >= Threshold.minimumTextRegionPixels else { return nil }
			let minX = max(0, min(1, Double(box.minX) - Threshold.roiMarginX))
			let maxX = max(0, min(1, Double(box.maxX) + Threshold.roiMarginX))
			let minY = max(0, min(1, Double(box.minY) - Threshold.roiMarginY))
			let maxY = max(0, min(1, Double(box.maxY) + Threshold.roiMarginY))
			let left = max(1, Int((minX * Double(width)).rounded(.down)))
			let right = min(width - 1, Int((maxX * Double(width)).rounded(.up)))
			let top = max(1, Int(((1 - maxY) * Double(height)).rounded(.down)))
			let bottom = min(height - 1, Int(((1 - minY) * Double(height)).rounded(.up)))
			guard right - left >= 12, bottom - top >= 12 else { return nil }
			var sum = 0.0, squared = 0.0, count = 0.0
			for y in top..<bottom {
				if Task.isCancelled { return nil }
				for x in left..<right {
					let index = y * width + x
					let value = Double(4 * Int(pixels[index]) - Int(pixels[index - 1]) - Int(pixels[index + 1]) - Int(pixels[index - width]) - Int(pixels[index + width]))
					sum += value; squared += value * value; count += 1
				}
			}
			let mean = sum / count
			return squared / count - mean * mean
		}
	}

	private static func hasGlare(_ pixels: [UInt8], width: Int, height: Int, boxes: [CGRect]) -> Bool {
		let columns = Threshold.glareGridDimension, rows = Threshold.glareGridDimension
		let cellWidth = max(1, width / columns), cellHeight = max(1, height / rows)
		var saturated = Set<Int>()
		for row in 0..<rows {
			for column in 0..<columns {
				if Task.isCancelled { return false }
				let x0 = column * cellWidth, y0 = row * cellHeight
				let x1 = min(width, x0 + cellWidth), y1 = min(height, y0 + cellHeight)
				guard x1 - x0 >= Threshold.glareMinimumCellPixels, y1 - y0 >= Threshold.glareMinimumCellPixels else { continue }
				let cellRect = CGRect(x: Double(x0) / Double(width), y: 1 - Double(y1) / Double(height), width: Double(x1 - x0) / Double(width), height: Double(y1 - y0) / Double(height))
				guard boxes.contains(where: { $0.intersects(cellRect) }) else { continue }
				var values: [UInt8] = []
				for y in y0..<y1 { values.append(contentsOf: pixels[(y * width + x0)..<(y * width + x1)]) }
				let bright = Double(values.filter { Double($0) >= Threshold.glareBrightness }.count) / Double(values.count)
				guard bright >= Threshold.glareBrightFraction, variance(values) <= Threshold.glareMaximumVariance else { continue }
				saturated.insert(row * columns + column)
			}
		}
		var visited = Set<Int>()
		for start in saturated where !visited.contains(start) {
			var stack = [start], component = [start]
			visited.insert(start)
			while let current = stack.popLast() {
				let row = current / columns, column = current % columns
				for y in max(0, row - 1)...min(rows - 1, row + 1) {
					for x in max(0, column - 1)...min(columns - 1, column + 1) {
						let next = y * columns + x
						if saturated.contains(next), visited.insert(next).inserted { stack.append(next); component.append(next) }
					}
				}
			}
			let fraction = Double(component.count) / Double(rows * columns)
			guard fraction >= Threshold.glareMinimumPageFraction, fraction <= Threshold.glareMaximumPageFraction else { continue }
			let minColumn = component.map { $0 % columns }.min()!, maxColumn = component.map { $0 % columns }.max()!
			let minRow = component.map { $0 / columns }.min()!, maxRow = component.map { $0 / columns }.max()!
			var surroundings: [UInt8] = []
			for y in max(0, minRow - 1)...min(rows - 1, maxRow + 1) {
				for x in max(0, minColumn - 1)...min(columns - 1, maxColumn + 1) where !component.contains(y * columns + x) {
					let x0 = x * cellWidth, y0 = y * cellHeight
					for py in y0..<min(height, y0 + cellHeight) { surroundings.append(contentsOf: pixels[(py * width + x0)..<(py * width + min(width, x0 + cellWidth))]) }
				}
			}
			let surroundingVariance = variance(surroundings)
			if surroundingVariance >= Threshold.glareNeighborVariance { return true }
		}
		return false
	}

	private static func variance(_ values: [UInt8]) -> Double {
		guard !values.isEmpty else { return 0 }
		let mean = Double(values.reduce(0) { $0 + Int($1) }) / Double(values.count)
		return values.reduce(0.0) { $0 + pow(Double($1) - mean, 2) } / Double(values.count)
	}

	private static func median(_ values: [Double]) -> Double? {
		guard !values.isEmpty else { return nil }
		let sorted = values.sorted()
		return sorted[sorted.count / 2]
	}
}

enum ScanTextCopy {
	struct DraftLine {
		let order: Int32
		let text: String
		let isSuppressed: Bool
	}

	static func drafts(from items: [ScanRecognizedItem], textOverrides: [UUID: String], suppressedIDs: Set<UUID>) -> [DraftLine] {
		items.compactMap { item in
			guard let id = item.id else { return nil }
			return DraftLine(order: item.order, text: textOverrides[id] ?? item.effectiveText ?? "", isSuppressed: suppressedIDs.contains(id))
		}
	}

	static func text(from drafts: [DraftLine], preserveLineBreaks: Bool) -> String {
		let separator = preserveLineBreaks ? "\n" : " "
		return drafts.sorted { $0.order < $1.order }.filter { !$0.isSuppressed }
			.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: separator)
	}

	static func text(from items: [ScanRecognizedItem], preserveLineBreaks: Bool) -> String {
		text(from: drafts(from: items, textOverrides: [:], suppressedIDs: Set(items.filter(\.isSuppressed).compactMap(\.id))), preserveLineBreaks: preserveLineBreaks)
	}
}
