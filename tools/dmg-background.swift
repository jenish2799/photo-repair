// Draws the background of the install window (the .dmg): drag-to-install arrow plus the first-open steps.
//   swift tools/dmg-background.swift assets/dmg-background.tiff
// Writes a 1x + 2x TIFF. The icon positions in tools/make-dmg.sh must match ICON_Y / APP_X / APPS_X here.
import AppKit

let W: CGFloat = 660, H: CGFloat = 470
let ICON_Y: CGFloat = 130, APP_X: CGFloat = 170, APPS_X: CGFloat = 490   // icon centres, from the top-left

func draw() {
    // top-left coordinates
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.translateBy(x: 0, y: H); ctx.scaleBy(x: 1, y: -1)
    let flipped = NSGraphicsContext(cgContext: ctx, flipped: true)
    NSGraphicsContext.current = flipped

    NSColor(calibratedWhite: 0.985, alpha: 1).setFill()
    NSRect(x: 0, y: 0, width: W, height: H).fill()

    func text(_ s: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, size: CGFloat, weight: NSFont.Weight = .regular,
              color: NSColor = .black, align: NSTextAlignment = .left) {
        let p = NSMutableParagraphStyle(); p.alignment = align; p.lineBreakMode = .byWordWrapping
        let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: p]
        NSAttributedString(string: s, attributes: a).draw(with: NSRect(x: x, y: y, width: w, height: 200),
                                                          options: [.usesLineFragmentOrigin, .usesFontLeading])
    }
    let ink = NSColor(calibratedWhite: 0.12, alpha: 1), grey = NSColor(calibratedWhite: 0.40, alpha: 1)
    let accent = NSColor(calibratedRed: 0.30, green: 0.36, blue: 0.95, alpha: 1)

    // 1. Install
    text("Drag Photo Repair onto Applications to install", 0, 26, W, size: 16, weight: .semibold, color: ink, align: .center)
    let arrow = NSBezierPath()
    let x0 = APP_X + 78, x1 = APPS_X - 86
    arrow.move(to: NSPoint(x: x0, y: ICON_Y)); arrow.line(to: NSPoint(x: x1, y: ICON_Y))
    arrow.lineWidth = 5; arrow.lineCapStyle = .round
    let dash: [CGFloat] = [0.1, 12]; arrow.setLineDash(dash, count: 2, phase: 0)
    accent.withAlphaComponent(0.55).setStroke(); arrow.stroke()
    let head = NSBezierPath()
    head.move(to: NSPoint(x: x1 - 4, y: ICON_Y - 13)); head.line(to: NSPoint(x: x1 + 12, y: ICON_Y)); head.line(to: NSPoint(x: x1 - 4, y: ICON_Y + 13))
    head.lineWidth = 5; head.lineCapStyle = .round; head.lineJoinStyle = .round
    accent.setStroke(); head.stroke()

    // 2. First open
    let panel = NSRect(x: 28, y: 238, width: W - 56, height: 210)
    let pp = NSBezierPath(roundedRect: panel, xRadius: 14, yRadius: 14)
    NSColor.white.setFill(); pp.fill()
    NSColor(calibratedWhite: 0.86, alpha: 1).setStroke(); pp.lineWidth = 1; pp.stroke()

    let L = panel.minX + 22
    text("Opening it the first time", L, panel.minY + 16, 400, size: 14, weight: .semibold, color: ink)
    text("Photo Repair isn't from the App Store, so macOS asks you to allow it once. If it says it \u{201C}could not verify\u{201D} Photo Repair:",
         L, panel.minY + 38, 340, size: 11.5, color: grey)
    let steps = ["Click Done (not Move to Bin).",
                 "Open System Settings \u{2192} Privacy & Security.",
                 "Scroll down, click Open Anyway, then confirm."]
    for (i, s) in steps.enumerated() {
        let y = panel.minY + 92 + CGFloat(i) * 30
        let c = NSRect(x: L, y: y - 1, width: 20, height: 20)
        accent.setFill(); NSBezierPath(ovalIn: c).fill()
        text("\(i + 1)", c.minX, c.minY + 2.5, 20, size: 11, weight: .bold, color: .white, align: .center)
        text(s, L + 30, y + 1, 320, size: 12.5, color: ink)
    }
    text("Only needed once. Updates install from inside the app.", L, panel.maxY - 24, 360, size: 11, color: grey)

    // mini Settings row with the Open Anyway button
    let m = NSRect(x: panel.maxX - 214, y: panel.minY + 36, width: 192, height: 132)
    let mp = NSBezierPath(roundedRect: m, xRadius: 10, yRadius: 10)
    NSColor(calibratedWhite: 0.955, alpha: 1).setFill(); mp.fill()
    NSColor(calibratedWhite: 0.85, alpha: 1).setStroke(); mp.stroke()
    text("Privacy & Security", m.minX + 12, m.minY + 10, 170, size: 11, weight: .semibold, color: ink)
    text("Security", m.minX + 12, m.minY + 34, 170, size: 10, weight: .semibold, color: grey)
    text("\u{201C}Photo Repair\u{201D} was blocked to protect your Mac.", m.minX + 12, m.minY + 50, 168, size: 10, color: ink)
    let b = NSRect(x: m.minX + 12, y: m.minY + 92, width: 104, height: 24)
    let bp = NSBezierPath(roundedRect: b, xRadius: 6, yRadius: 6)
    NSColor.white.setFill(); bp.fill()
    NSColor(calibratedWhite: 0.78, alpha: 1).setStroke(); bp.stroke()
    text("Open Anyway", b.minX, b.minY + 4.5, b.width, size: 11.5, weight: .medium, color: ink, align: .center)
    let ring = NSBezierPath(roundedRect: b.insetBy(dx: -3.5, dy: -3.5), xRadius: 9, yRadius: 9)
    ring.lineWidth = 2.5; accent.setStroke(); ring.stroke()
    // pointer
    let pt = NSBezierPath()
    let px = b.maxX + 2, py = b.midY + 2          // arrow tip touches the button, pointing up-left
    pt.move(to: NSPoint(x: px, y: py)); pt.line(to: NSPoint(x: px + 9, y: py + 22)); pt.line(to: NSPoint(x: px + 12.5, y: py + 12.5)); pt.line(to: NSPoint(x: px + 22, y: py + 9))
    pt.close(); accent.setFill(); pt.fill()
}

func rep(scale: CGFloat) -> NSBitmapImageRep {
    let r = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(W * scale), pixelsHigh: Int(H * scale), bitsPerSample: 8,
                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    r.size = NSSize(width: W, height: H)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: r)
    draw()
    NSGraphicsContext.restoreGraphicsState()
    return r
}

let out = CommandLine.arguments.dropFirst().first ?? "assets/dmg-background.tiff"
let tiff = NSBitmapImageRep.tiffRepresentationOfImageReps(in: [rep(scale: 1), rep(scale: 2)], using: .lzw, factor: 0)!
try! tiff.write(to: URL(fileURLWithPath: out))
if CommandLine.arguments.count > 2 {   // optional preview PNG
    try! rep(scale: 2).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
}
print("wrote \(out)")
