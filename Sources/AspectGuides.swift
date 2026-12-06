import Cocoa

/// The shapes videos are posted in. A selection snaps to one when it is dragged close, and a picked
/// one holds while dragging. Snapped sizes are exact in pixels (1920 × 1080, not 1920 × 1079) and even,
/// as the encoder needs, so the file comes out in that ratio.
struct AspectRatio: Equatable {
    let w: Int, h: Int

    static let landscape = AspectRatio(w: 16, h: 9)
    static let vertical = AspectRatio(w: 9, h: 16)
    static let square = AspectRatio(w: 1, h: 1)
    static let portrait = AspectRatio(w: 4, h: 5)
    static let standard: [AspectRatio] = [.landscape, .vertical, .square, .portrait]

    var name: String { "\(w):\(h)" }
    var value: CGFloat { CGFloat(w) / CGFloat(h) }

    init(w: Int, h: Int) { self.w = w; self.h = h }

    init?(name: String) {
        guard let r = Self.standard.first(where: { $0.name == name }) else { return nil }
        self = r
    }

    /// How close a dragged shape must be to snap (2.5%).
    static let snapTolerance: CGFloat = 0.025

    static func near(_ size: NSSize) -> AspectRatio? {
        guard size.width > 0, size.height > 0 else { return nil }
        let v = log(size.width / size.height)
        return standard
            .map { ($0, abs(v - log($0.value))) }
            .filter { $0.1 < snapTolerance }
            .min { $0.1 < $1.1 }?.0
    }

    /// The standard ratio these pixels are exactly in, if any.
    static func exact(pixels w: Int, _ h: Int) -> AspectRatio? {
        standard.first { w > 0 && h > 0 && w * $0.h == h * $0.w }
    }

    /// Steps: `k` units of w × h pixels, `k` even so both sides are even.
    func units(width points: CGFloat, scale: CGFloat) -> Int { Self.even(points * scale / CGFloat(w)) }
    func units(height points: CGFloat, scale: CGFloat) -> Int { Self.even(points * scale / CGFloat(h)) }

    /// The size in points for `k` units.
    func size(units k: Int, scale: CGFloat) -> NSSize {
        NSSize(width: CGFloat(w * k) / scale, height: CGFloat(h * k) / scale)
    }

    private static func even(_ x: CGFloat) -> Int { max(2, Int((x / 2).rounded()) * 2) }
}

/// Rule-of-thirds lines and, for vertical video, the parts Shorts, Reels and TikTok cover with their
/// own buttons and captions. Drawn in QuickShot's own windows only, so never in a screenshot or a video.
enum AspectGuides {
    private static let key = "aspectGuides"

    static var isOn: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    static func draw(in r: NSRect) {
        guard r.width >= 30, r.height >= 30 else { return }
        let lines = NSBezierPath()
        if AspectRatio.near(r.size) == .vertical {
            // Shorts: the header on top, title and channel at the bottom, the action buttons on the right.
            // Shaded, with their inner edge drawn so they read on dark screens too.
            let top = (r.maxY - r.height * 0.1).rounded() + 0.5, bottom = (r.minY + r.height * 0.24).rounded() + 0.5
            let side = (r.maxX - r.width * 0.15).rounded() + 0.5, sideTop = (r.minY + r.height * 0.6).rounded() + 0.5
            lines.move(to: NSPoint(x: r.minX, y: top)); lines.line(to: NSPoint(x: r.maxX, y: top))
            lines.move(to: NSPoint(x: r.minX, y: bottom)); lines.line(to: NSPoint(x: side, y: bottom))
            lines.line(to: NSPoint(x: side, y: sideTop)); lines.line(to: NSPoint(x: r.maxX, y: sideTop))
            NSColor(white: 0, alpha: 0.35).setFill()
            for zone in [NSRect(x: r.minX, y: r.maxY - r.height * 0.1, width: r.width, height: r.height * 0.1),
                         NSRect(x: r.minX, y: r.minY, width: r.width, height: r.height * 0.24),
                         NSRect(x: r.maxX - r.width * 0.15, y: r.minY + r.height * 0.24,
                                width: r.width * 0.15, height: r.height * 0.36)] {
                NSBezierPath(rect: zone).fill()
            }
        }
        for i in 1...2 {
            let x = (r.minX + r.width * CGFloat(i) / 3).rounded() + 0.5
            let y = (r.minY + r.height * CGFloat(i) / 3).rounded() + 0.5
            lines.move(to: NSPoint(x: x, y: r.minY))
            lines.line(to: NSPoint(x: x, y: r.maxY))
            lines.move(to: NSPoint(x: r.minX, y: y))
            lines.line(to: NSPoint(x: r.maxX, y: y))
        }
        // A dark line under a light one, so they read on both light and dark screens.
        lines.lineWidth = 2
        NSColor(white: 0, alpha: 0.18).setStroke()
        lines.stroke()
        lines.lineWidth = 1
        NSColor(white: 1, alpha: 0.5).setStroke()
        lines.stroke()
    }
}

/// The guides over a region while it records. A QuickShot window, so the recording leaves it out.
final class RecordingGuidesView: NSView {
    override func draw(_ dirtyRect: NSRect) { AspectGuides.draw(in: bounds) }

    static func window(over region: NSRect) -> NSWindow {
        let w = NSWindow(contentRect: region, styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.level = .screenSaver
        w.ignoresMouseEvents = true
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        w.animationBehavior = .none
        w.contentView = RecordingGuidesView()
        return w
    }
}

/// A video side in pixels: rounded, then even, as H.264 and HEVC need.
func evenPixels(_ points: CGFloat, _ scale: CGFloat) -> Int { max(2, Int((points * scale).rounded()) & ~1) }
