import AppKit
import Domain

/// The connection rail's images, made once and shared by every row (#153). Each row used to make its
/// own SF Symbol image and nine color-menu swatches, so 1,000 connections held over 11,000 images.
/// Owned by the rail: a symbol is cached per (name, point size, weight), a swatch per theme.
final class RailImageCache {
    private var symbols: [String: NSImage] = [:]
    private var swatches: [String: NSImage] = [:]

    /// An SF Symbol at `pointSize` and `weight`. Nil only if the system has no such symbol.
    func symbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight) -> NSImage? {
        let key = "\(name)|\(pointSize)|\(weight.rawValue)"
        if let image = symbols[key] { return image }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight))
        symbols[key] = image
        return image
    }

    /// The 12pt "Color" menu swatch for `color` in `theme`'s shade, or for None (nil): an empty ring
    /// with a slash.
    func swatch(_ color: ConnectionColor?, theme: Theme) -> NSImage {
        let key = "\(theme.key)|\(color?.rawValue ?? "none")"
        if let image = swatches[key] { return image }
        let image = Self.drawSwatch(color.map(theme.swatch))
        swatches[key] = image
        return image
    }

    /// A filled circle in `fill`, or — for nil — an empty ring with a slash.
    private static func drawSwatch(_ fill: NSColor?) -> NSImage {
        NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            let circle = NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1))
            if let fill {
                fill.setFill()
                circle.fill()
            } else {
                NSColor.secondaryLabelColor.setStroke()
                circle.lineWidth = 1
                circle.stroke()
                let slash = NSBezierPath()
                slash.move(to: NSPoint(x: rect.minX + 3, y: rect.minY + 3))
                slash.line(to: NSPoint(x: rect.maxX - 3, y: rect.maxY - 3))
                slash.lineWidth = 1
                slash.stroke()
            }
            return true
        }
    }
}
