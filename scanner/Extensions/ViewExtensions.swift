//
//  ViewExtensions.swift
//  云鑫全能扫描
//
//  Created by Slaven Radic on 2024-09-01.
//

import Foundation
import SwiftUI
import LinkPresentation
import UIKit
import ImageIO

enum ScanTheme {
	static let canvas = adaptive(light: (0.941, 0.957, 0.961), dark: (0.078, 0.110, 0.122))
	static let card = adaptive(light: (1.000, 1.000, 1.000), dark: (0.129, 0.176, 0.192))
	static let ink = adaptive(light: (0.090, 0.212, 0.247), dark: (0.890, 0.933, 0.941))
	static let muted = adaptive(light: (0.290, 0.400, 0.430), dark: (0.640, 0.720, 0.740))
	static let line = adaptive(light: (0.820, 0.870, 0.880), dark: (0.220, 0.280, 0.300))
	static let cta = adaptive(light: (0.090, 0.212, 0.247), dark: (0.950, 0.760, 0.280))
	static let onCta = adaptive(light: (1.000, 1.000, 1.000), dark: (0.090, 0.180, 0.200))
	static let gold = adaptive(light: (0.520, 0.340, 0.020), dark: (0.950, 0.760, 0.280))
	static let well = adaptive(light: (0.890, 0.933, 0.941), dark: (0.160, 0.220, 0.240))
	static let selected = adaptive(light: (0.925, 0.953, 0.957), dark: (0.160, 0.230, 0.250))
	
	static func adaptive(light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) -> Color {
		Color(uiColor: UIColor { traits in
			let rgb = traits.userInterfaceStyle == .dark ? dark : light
			return UIColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
		})
	}
}

public extension Color {
	
	static let background = Color("background")
	static let foreground = Color("foreground")
	static let accent = Color("brandAccent")
	
	
	init(hex: UInt, alpha: Double = 1) {
		self.init(
			.sRGB,
			red: Double((hex >> 16) & 0xff) / 255,
			green: Double((hex >> 08) & 0xff) / 255,
			blue: Double((hex >> 00) & 0xff) / 255,
			opacity: alpha
		)
	}
}

var DefaultBackgroundGradient: LinearGradient {
	LinearGradient(
		colors: [
			ScanTheme.canvas,
			ScanTheme.canvas],
		startPoint: .topLeading,
		endPoint: .bottomTrailing)
}

func getDocumentsDirectory() -> URL {
	let paths = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
	return paths[0]
}

func getTemporaryDirectory() -> URL {
	let previewURL = FileManager.default.temporaryDirectory.appendingPathComponent("Document")
	return previewURL
}

enum SharePresenter {
	@discardableResult
	static func present(_ controller: UIViewController, animated: Bool = true, completion: (() -> Void)? = nil) -> Bool {
		#if WIDGET
		return false
		#else
		guard let presenter = topViewController() else {
			completion?()
			return false
		}
		// iPad 上 UIActivityViewController / UIAlertController 必须有 popover 锚点，否则直接崩。
		if let popover = controller.popoverPresentationController, popover.sourceView == nil, popover.barButtonItem == nil {
			let host = presenter.view!
			popover.sourceView = host
			popover.sourceRect = CGRect(x: host.bounds.midX, y: host.bounds.midY, width: 0, height: 0)
			popover.permittedArrowDirections = []
		}
		presenter.present(controller, animated: animated, completion: completion)
		return true
		#endif
	}
	
	/// 切后台或上锁前，关掉直接挂在 window 上的分享 / 预览 / 相机层，避免锁屏门禁被绕过。
	static func dismissModals() {
		#if !WIDGET
		let roots = UIApplication.shared.connectedScenes
			.compactMap({ $0 as? UIWindowScene })
			.sorted {
				(dismissalPriority(for: $0.activationState) ?? .max)
					< (dismissalPriority(for: $1.activationState) ?? .max)
			}
			.compactMap { scene -> UIViewController? in
				guard dismissalPriority(for: scene.activationState) != nil else { return nil }
				return scene.keyWindow?.rootViewController ?? scene.windows.first?.rootViewController
			}
		for root in roots {
			root.presentedViewController?.dismiss(animated: false)
		}
		#endif
	}

	static func dismissalPriority(for phase: UIScene.ActivationState) -> Int? {
		switch phase {
		case .foregroundActive: return 0
		case .foregroundInactive: return 1
		case .background: return 2
		default: return nil
		}
	}
	
	#if !WIDGET
	static func topViewController() -> UIViewController? {
		let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
		let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
		let window = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first
		var top = window?.rootViewController
		while let presented = top?.presentedViewController, !presented.isBeingDismissed {
			top = presented
		}
		return top
	}
	#endif
}

class ShareImage: UIActivityItemProvider, @unchecked Sendable {
	var image: UIImage
	
	override var item: Any {
		get {
			return self.image
		}
	}
	
	override init(placeholderItem: Any) {
		guard let image = placeholderItem as? UIImage else {
			fatalError("Couldn't create image from provided item")
		}
		
		self.image = image
		super.init(placeholderItem: placeholderItem)
	}
	
	@available(iOS 13.0, *)
	override func activityViewControllerLinkMetadata(_ activityViewController: UIActivityViewController) -> LPLinkMetadata? {
		
		let metadata = LPLinkMetadata()
		metadata.title = "Result Image"
		
		var thumbnail: NSSecureCoding = NSNull()
		if let imageData = self.image.pngData() {
			thumbnail = NSData(data: imageData)
		}
		
		metadata.imageProvider = NSItemProvider(item: thumbnail, typeIdentifier: "public.png")
		
		return metadata
	}
	
}

extension Animation {
	func `repeat`(while expression: Bool, autoreverses: Bool = true) -> Animation {
		if expression {
			return self.repeatForever(autoreverses: autoreverses)
		} else {
			return self
		}
	}
}

enum ScanA4 {
	static let size = CGSize(width: 595.2, height: 841.8)
	
	static func drawRect(for imageSize: CGSize) -> CGRect {
		let width = max(imageSize.width, 1)
		let height = max(imageSize.height, 1)
		let ratio = min(size.width / width, size.height / height)
		let fitted = CGSize(width: width * ratio, height: height * ratio)
		return CGRect(
			x: (size.width - fitted.width) / 2,
			y: (size.height - fitted.height) / 2,
			width: fitted.width,
			height: fitted.height
		)
	}
	
	/// 识别框映射到 A4 画布时用的内容区（Vision / PDF 的左下原点）。
	static func contentRect(for imageSize: CGSize) -> CGRect {
		let drawn = drawRect(for: imageSize)
		return CGRect(
			x: drawn.minX,
			y: size.height - drawn.maxY,
			width: drawn.width,
			height: drawn.height
		)
	}
}

extension UIImage {
	
	var aspectRatio: CGFloat {
		size.width / size.height
	}
	
	func fittedOnA4() -> UIImage {
		let page = ScanA4.size
		let format = UIGraphicsImageRendererFormat()
		format.scale = 1
		let renderer = UIGraphicsImageRenderer(size: page, format: format)
		return renderer.image { _ in
			UIColor.white.setFill()
			UIRectFill(CGRect(origin: .zero, size: page))
			self.draw(in: ScanA4.drawRect(for: size))
		}
	}

	func fittedOnA4(pixelWidth: Int) -> UIImage? {
		guard pixelWidth > 0, cgImage != nil else { return nil }
		let page = ScanA4.size
		let pixelHeight = Int((CGFloat(pixelWidth) * page.height / page.width).rounded())
		guard pixelHeight > 0 else { return nil }
		let format = UIGraphicsImageRendererFormat(); format.scale = 1
		let renderer = UIGraphicsImageRenderer(size: CGSize(width: pixelWidth, height: pixelHeight), format: format)
		return renderer.image { context in
			context.cgContext.scaleBy(x: CGFloat(pixelWidth) / page.width, y: CGFloat(pixelHeight) / page.height)
			UIColor.white.setFill(); UIRectFill(CGRect(origin: .zero, size: page))
			draw(in: ScanA4.drawRect(for: size))
		}
	}
	
	func resizeToWidth(_ width: CGFloat) -> UIImage {
		
		// Determine the scale factor that preserves aspect ratio
		let ratio = size.width / size.height
		let height = width / ratio
		
		// Compute the new image size that preserves aspect ratio
		let scaledImageSize = CGSize(
			width: width,
			height: height
		)
		
		// Draw and return the resized UIImage
		
		let format = UIGraphicsImageRendererFormat()
		format.scale = 1
		
		let renderer = UIGraphicsImageRenderer(size: scaledImageSize, format: format)
		
		let scaledImage = renderer.image { _ in
			self.draw(in: CGRect(
				origin: .zero,
				size: scaledImageSize
			))
		}
		
		return scaledImage
	}
	
	func resize(newSize: CGSize) -> UIImage? {
		let renderer = UIGraphicsImageRenderer(size: newSize)
		return renderer.image { (context) in
			self.draw(in: CGRect(origin: .zero, size: newSize))
		}
	}
	
}

struct FlippedUpsideDown: ViewModifier {
	func body(content: Content) -> some View {
		content
			.rotationEffect(.radians(CGFloat.pi))
			.scaleEffect(x: -1, y: 1, anchor: .center)
	}
}
extension View {
	func flippedUpsideDown() -> some View{
		self.modifier(FlippedUpsideDown())
	}
}

extension String {
	func truncate(to limit: Int) -> String {
		if count > limit {
			let truncated = String(prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines)
			return truncated + "\u{2026}"
		} else {
			return self
		}
	}
	
	func sanitized() -> String {
		// see for ressoning on charachrer sets https://superuser.com/a/358861
		let invalidCharacters = CharacterSet(charactersIn: "\\/:*?\"<>|")
			.union(.newlines)
			.union(.illegalCharacters)
			.union(.controlCharacters)
		
		return String(
			self
				.components(separatedBy: invalidCharacters)
				.joined(separator: "")
				.prefix(50)
		)
	}
	
	mutating func sanitize() -> Void {
		self = self.sanitized()
	}
	
	func whitespaceCondensed() -> String {
		return self.components(separatedBy: .whitespacesAndNewlines)
			.filter { !$0.isEmpty }
			.joined(separator: " ")
	}
	
	mutating func condenseWhitespace() -> Void {
		self = self.whitespaceCondensed()
	}
}

extension View {
	/// Applies the given transform if the given condition evaluates to `true`.
	/// - Parameters:
	///   - condition: The condition to evaluate.
	///   - transform: The transform to apply to the source `View`.
	/// - Returns: Either the original `View` or the modified `View` if the condition is `true`.
	@ViewBuilder func `if`<Content: View>(_ condition: @autoclosure () -> Bool, transform: (Self) -> Content) -> some View {
		if condition() {
			transform(self)
		} else {
			self
		}
	}
}

struct ToolbarBackgroundModifier: ViewModifier {
	var color: Color
	
	func body(content: Content) -> some View {
		content
			.toolbarBackground(color, for: .navigationBar)
	}
}

struct ScrollContentBackgroundHiddenModifier: ViewModifier {
	
	func body(content: Content) -> some View {
		content
			.scrollContentBackground(.hidden)
	}
}

struct ScrollDismissesKeyboardInteractivelyModifier: ViewModifier {
	
	func body(content: Content) -> some View {
		content
#if !os(xrOS)
			.scrollDismissesKeyboard(.interactively)
#endif
	}
}

extension View {
	
	@ViewBuilder
	func ios16toolbarBackground(_ color: Color) -> some View {
		self
			.modifier(ToolbarBackgroundModifier(color: color))
	}
	
	@ViewBuilder
	func ios16scrollContentBackground() -> some View {
		self
			.modifier(ScrollContentBackgroundHiddenModifier())
	}
	
	@ViewBuilder
	func iOSScrollDismissesKeyboard() -> some View {
		self
			.modifier(ScrollDismissesKeyboardInteractivelyModifier())
	}
	
	@ViewBuilder
	func dataTagModifier() -> some View {
		self
			.modifier(DataTagModifier())
	}
}

struct DataTagModifier: ViewModifier {
	
	func body(content: Content) -> some View {
		content
			.padding(.vertical, 4)
			.padding(.horizontal, 8)
			.font(.system(size: 13))
			.lineLimit(1)
			.background(Capsule().fill(Color.white))
		
	}
}
