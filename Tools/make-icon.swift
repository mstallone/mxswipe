// Renders the app icon into an .iconset directory: a white plate, a finely drawn MX Master in graphite,
// and its motion as fading orange outlines.
// The plate and line weight are shared with the other menu-bar apps, so the icons read as one family.
// Usage: make-icon <output.iconset>
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments[1])
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}
let ink = rgb(0x26282C)

/// A square with continuous corners, close to the shape macOS gives app icons.
func squircle(_ r: NSRect) -> NSBezierPath {
    let path = NSBezierPath(), n: CGFloat = 5, steps = 240
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi, c = cos(t), s = sin(t)
        let point = NSPoint(x: r.midX + r.width / 2 * (c < 0 ? -1 : 1) * pow(abs(c), 2 / n),
                            y: r.midY + r.height / 2 * (s < 0 ? -1 : 1) * pow(abs(s), 2 / n))
        i == 0 ? path.move(to: point) : path.line(to: point)
    }
    path.close()
    return path
}

/// The plate: white falling to light grey, on Apple's icon grid (80% of the canvas) with a soft shadow.
/// Returns the plate's square, which the glyph is laid out in.
func drawPlate(_ px: CGFloat) -> NSRect {
    let square = NSRect(x: px * 0.10, y: px * 0.10, width: px * 0.80, height: px * 0.80), plate = squircle(square)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
    shadow.shadowOffset = NSSize(width: 0, height: -px * 0.012)
    shadow.shadowBlurRadius = px * 0.03
    shadow.set()
    rgb(0xE4E6EA).setFill()
    plate.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: .white, ending: rgb(0xE4E6EA))!.draw(in: plate, angle: -90)
    let rim = squircle(square.insetBy(dx: px * 0.004, dy: px * 0.004))
    rim.lineWidth = px * 0.008
    NSColor.white.withAlphaComponent(0.9).setStroke()
    rim.stroke()
    return square
}

/// Glyph strokes are thin at full size and thicken at the smallest sizes so they survive.
func strokeWidth(_ square: NSRect, _ px: CGFloat) -> CGFloat { square.width * (px < 64 ? 0.055 : 0.034) }

func stroke(_ path: NSBezierPath, _ color: NSColor, _ width: CGFloat) {
    path.lineWidth = width
    path.lineCapStyle = .round
    path.lineJoinStyle = .round
    color.setStroke()
    path.stroke()
}

let accent = rgb(0xD9772F)

/// An MX Master from above, thumb rest to the left, tilted into a swipe and trailing fading outlines of itself.
func drawGlyph(in square: NSRect, px: CGFloat) {
    let w = square.width * 1.32, lw = strokeWidth(square, px)   // the drawing is laid out small, then enlarged
    let cx = square.midX - w * 0.045, cy = square.midY
    func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: cx + x * w, y: cy + y * w) }
    func capsule(_ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> NSBezierPath {
        NSBezierPath(roundedRect: NSRect(x: cx - width * w / 2, y: cy + (y - height / 2) * w, width: width * w, height: height * w),
                     xRadius: width * w / 2, yRadius: width * w / 2)
    }
    let body = NSBezierPath()
    body.move(to: p(0, 0.225))
    body.curve(to: p(0.128, 0.05), controlPoint1: p(0.085, 0.225), controlPoint2: p(0.128, 0.16))
    body.curve(to: p(0, -0.225), controlPoint1: p(0.128, -0.14), controlPoint2: p(0.085, -0.225))
    body.curve(to: p(-0.172, -0.115), controlPoint1: p(-0.10, -0.225), controlPoint2: p(-0.172, -0.195))
    body.curve(to: p(-0.128, 0.05), controlPoint1: p(-0.172, -0.045), controlPoint2: p(-0.128, -0.02))
    body.curve(to: p(0, 0.225), controlPoint1: p(-0.128, 0.16), controlPoint2: p(-0.085, 0.225))
    body.close()
    // Leaning into the swipe.
    var tilt = AffineTransform(translationByX: cx, byY: cy)
    tilt.rotate(byDegrees: 14)
    tilt.translate(x: -cx, y: -cy)
    body.transform(using: tilt)

    // Where the mouse just was: three outlines behind it, each fainter than the last.
    for (step, alpha) in [(3, 0.16), (2, 0.34), (1, 0.62)] as [(CGFloat, CGFloat)] {
        let ghost = body.copy() as! NSBezierPath
        ghost.transform(using: AffineTransform(translationByX: step * w * 0.047, byY: 0))
        stroke(ghost, accent.withAlphaComponent(alpha), lw * 0.8)
    }

    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.20)
    shadow.shadowOffset = NSSize(width: 0, height: -px * 0.010)
    shadow.shadowBlurRadius = px * 0.022
    shadow.set()
    NSColor.white.setFill()
    body.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: .white, ending: rgb(0xDCDFE4))!.draw(in: body, angle: -90)

    // Button seams, kept inside the body and lighter than its outline.
    NSGraphicsContext.saveGraphicsState()
    body.addClip()
    (tilt as NSAffineTransform).concat()
    let seams = NSBezierPath()
    seams.move(to: p(-0.128, 0.035))
    seams.curve(to: p(0.128, 0.035), controlPoint1: p(-0.05, 0.005), controlPoint2: p(0.05, 0.005))
    seams.move(to: p(0, 0.225))
    seams.line(to: p(0, 0.02))
    stroke(seams, ink.withAlphaComponent(0.55), lw * 0.55)
    NSGraphicsContext.restoreGraphicsState()

    let wheelGap = capsule(0.125, 0.062, 0.115), wheel = capsule(0.125, 0.034, 0.087)
    wheelGap.transform(using: tilt)
    wheel.transform(using: tilt)
    rgb(0xF6F7F8).setFill()
    wheelGap.fill()   // clears the seam behind the wheel
    ink.setFill()
    wheel.fill()
    stroke(body, ink, lw)
}

func render(_ px: CGFloat) -> NSImage {
    let image = NSImage(size: NSSize(width: px, height: px))
    image.lockFocus()
    NSGraphicsContext.current?.imageInterpolation = .high
    drawGlyph(in: drawPlate(px), px: px)
    image.unlockFocus()
    return image
}

/// The image at exactly `px` pixels, whatever the screen's scale.
func png(_ image: NSImage, _ px: CGFloat) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(px), pixelsHigh: Int(px), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    image.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = CGFloat(size * scale)
        let name = scale == 1 ? "icon_\(size)x\(size).png" : "icon_\(size)x\(size)@2x.png"
        try! png(render(px), px).write(to: out.appendingPathComponent(name))
    }
}
