import AppKit

/// The app's mark: the same drawing as the app icon, half full. Original artwork; the
/// app icon (packaging/AppIcon.icon) uses the same outline.
enum AppMark {
    /// A template image, so the menu bar and
    /// SwiftUI colour it to match their surroundings.
    static func image(height: CGFloat = 17) -> NSImage {
        let scale = height / box.height
        let size = NSSize(width: (box.width * scale).rounded(.up), height: height)
        let image = NSImage(size: size, flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -box.minX, y: -box.minY)
            context.setLineCap(.round)
            context.setLineJoin(.round)

            context.saveGState()
            context.addPath(body)
            context.clip()
            context.fill(CGRect(x: box.minX, y: fillTop, width: box.width, height: box.maxY - fillTop))
            context.restoreGState()
            context.setLineWidth(52)
            context.addPath(body)
            context.strokePath()
            context.setLineWidth(42)
            context.addPath(tail)
            context.strokePath()

            context.fillEllipse(in: eye)
            return true
        }
        image.isTemplate = true
        return image
    }

    private static let box = CGRect(x: 88, y: 222, width: 816, height: 628)
    private static let fillTop: CGFloat = 536
    private static let eye = CGRect(x: 654, y: 428, width: 72, height: 72)

    private static var tail: CGPath {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 206, y: 506))
        p.addCurve(to: CGPoint(x: 130, y: 440), control1: CGPoint(x: 158, y: 510), control2: CGPoint(x: 122, y: 480))
        p.addCurve(to: CGPoint(x: 180, y: 438), control1: CGPoint(x: 137, y: 408), control2: CGPoint(x: 178, y: 408))
        return p
    }

    private static var body: CGPath {
        let p = CGMutablePath()
        func line(_ x: CGFloat, _ y: CGFloat) { p.addLine(to: CGPoint(x: x, y: y)) }
        func curve(_ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat, _ x: CGFloat, _ y: CGFloat) {
            p.addCurve(to: CGPoint(x: x, y: y), control1: CGPoint(x: a, y: b), control2: CGPoint(x: c, y: d))
        }
        p.move(to: CGPoint(x: 196, y: 520))
        curve(196, 392, 312, 300, 468, 300)   // back
        curve(520, 300, 566, 308, 606, 324)
        curve(626, 286, 664, 256, 712, 250)   // ear
        curve(726, 248, 736, 260, 732, 274)
        curve(724, 304, 722, 332, 728, 366)
        curve(760, 392, 782, 422, 794, 456)   // brow
        line(838, 456)                        // snout
        curve(860, 456, 876, 472, 876, 494)
        line(876, 572)
        curve(876, 594, 860, 610, 838, 610)
        line(800, 610)
        curve(780, 652, 748, 686, 708, 712)   // front leg
        line(708, 782)
        curve(708, 806, 692, 822, 668, 822)
        line(606, 822)
        curve(582, 822, 566, 806, 566, 782)
        line(566, 760)
        curve(534, 766, 500, 768, 468, 766)   // belly
        curve(446, 766, 424, 764, 404, 760)
        line(404, 782)                        // back leg
        curve(404, 806, 388, 822, 364, 822)
        line(302, 822)
        curve(278, 822, 262, 806, 262, 782)
        line(262, 694)
        curve(220, 650, 196, 590, 196, 520)
        p.closeSubpath()
        return p
    }
}
