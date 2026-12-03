import AppKit

/// The parrot mark, once, for everywhere it appears — the menu bar, the
/// settings sidebar, About and onboarding. The same reverse-C shape as the
/// app icon (`scripts/make-icon.swift`, which draws the same curves; change
/// one, change both), in one colour with the eye as a hole. Drawn in code rather than shipped as an
/// asset: there is no resource bundle to install alongside the executable,
/// which is what makes `parrot` a single file you can drop on `$PATH`, and a
/// drawing handler renders crisp at whatever scale the screen asks for.
enum ParrotGlyph {
    /// `template: true` lets the menu bar tint it for light/dark and for the
    /// highlighted state; the About pane wants it tinted too, so it is the
    /// default rather than the exception.
    static func image(size: CGFloat, template: Bool = true) -> NSImage? {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            draw(in: rect, context: ctx)
            return true
        }
        image.isTemplate = template
        return image
    }

    static func draw(in rect: CGRect, context ctx: CGContext) {
        let side = min(rect.width, rect.height)
        // The shape spans ~0.05…0.92 of its unit square; centre it.
        let box = CGRect(x: rect.midX - side * 0.51, y: rect.midY - side * 0.47, width: side * 1.04, height: side * 1.04)
        let mark = Geometry(r: box)

        ctx.setFillColor(NSColor.black.cgColor)
        ctx.addPath(mark.shape)
        ctx.fillPath()

        // The eye, as a hole.
        ctx.saveGState()
        ctx.setBlendMode(.clear)
        let e = max(1.2, box.width * 0.075)
        ctx.fillEllipse(in: CGRect(x: mark.eye.x - e, y: mark.eye.y - e, width: e * 2, height: e * 2))
        ctx.restoreGState()
    }

    /// The mark in a unit square with the origin bottom-left, mapped into `r`.
    struct Geometry {
        let r: CGRect

        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: r.minX + x * r.width, y: r.minY + y * r.height)
        }

        var shape: CGPath {
            let path = CGMutablePath()
            path.move(to: p(0.12, 0.78))
            path.addCurve(to: p(0.92, 0.46), control1: p(0.42, 1.02), control2: p(0.92, 0.88))
            path.addCurve(to: p(0.70, 0.06), control1: p(0.92, 0.26), control2: p(0.82, 0.12))
            path.addCurve(to: p(0.62, 0.30), control1: p(0.70, 0.16), control2: p(0.66, 0.24))
            path.addCurve(to: p(0.12, 0.40), control1: p(0.50, 0.46), control2: p(0.30, 0.48))
            path.addCurve(to: p(0.12, 0.78), control1: p(0.02, 0.52), control2: p(0.02, 0.66))
            path.closeSubpath()
            return path
        }

        var eye: CGPoint { p(0.353, 0.698) }
    }
}
