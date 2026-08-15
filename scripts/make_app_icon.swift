import AppKit
import Foundation

let size: CGFloat = 1024
let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()

let bounds = NSRect(x: 0, y: 0, width: size, height: size)
NSColor(calibratedRed: 0.09, green: 0.22, blue: 0.28, alpha: 1).setFill()
bounds.fill()

let paper = NSRect(x: 196, y: 176, width: 632, height: 692)
let paperPath = NSBezierPath(roundedRect: paper, xRadius: 36, yRadius: 36)
NSColor.white.setFill()
paperPath.fill()

NSColor(calibratedRed: 0.78, green: 0.84, blue: 0.86, alpha: 1).setFill()
NSRect(x: 248, y: 720, width: 220, height: 18).fill()
NSRect(x: 248, y: 680, width: 360, height: 14).fill()
NSRect(x: 248, y: 648, width: 300, height: 14).fill()
NSRect(x: 248, y: 260, width: 528, height: 12).fill()
NSRect(x: 248, y: 228, width: 460, height: 12).fill()

let accent = NSColor(calibratedRed: 0.95, green: 0.72, blue: 0.18, alpha: 1)
accent.setStroke()
func corner(_ origin: NSPoint, dx: CGFloat, dy: CGFloat) {
    let path = NSBezierPath()
    path.lineWidth = 28
    path.lineCapStyle = .round
    path.move(to: NSPoint(x: origin.x + dx * 92, y: origin.y))
    path.line(to: origin)
    path.line(to: NSPoint(x: origin.x, y: origin.y + dy * 92))
    path.stroke()
}
corner(NSPoint(x: 248, y: 776), dx: 1, dy: -1)
corner(NSPoint(x: 776, y: 776), dx: -1, dy: -1)
corner(NSPoint(x: 248, y: 268), dx: 1, dy: 1)
corner(NSPoint(x: 776, y: 268), dx: -1, dy: 1)

let text = "扫" as NSString
let attrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 280, weight: .semibold),
    .foregroundColor: NSColor(calibratedRed: 0.11, green: 0.27, blue: 0.33, alpha: 1)
]
let textSize = text.size(withAttributes: attrs)
text.draw(at: NSPoint(x: (size - textSize.width) / 2, y: (size - textSize.height) / 2 - 12), withAttributes: attrs)

image.unlockFocus()

guard let tiff = image.tiffRepresentation,
      let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:]) else {
    fatalError("failed to encode icon")
}

let url = URL(fileURLWithPath: CommandLine.arguments[1])
try png.write(to: url)
print("wrote \(url.path)")
