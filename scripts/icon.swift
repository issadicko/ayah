// Dessine l'icône : swift scripts/icon.swift <dossier.iconset>
import AppKit

let folder = CommandLine.arguments[1]
try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)

func draw(_ side: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let u = CGFloat(side) / 1024
    let box = NSBezierPath(roundedRect: NSRect(x: 100 * u, y: 100 * u, width: 824 * u, height: 824 * u), xRadius: 186 * u, yRadius: 186 * u)
    NSGradient(starting: NSColor(srgbRed: 0.17, green: 0.16, blue: 0.15, alpha: 1), ending: NSColor(srgbRed: 0.063, green: 0.059, blue: 0.059, alpha: 1))!.draw(in: box, angle: -90)
    // Un chevron d'invite, puis un curseur.
    let chevron = NSBezierPath()
    chevron.move(to: NSPoint(x: 318 * u, y: 668 * u))
    chevron.line(to: NSPoint(x: 484 * u, y: 512 * u))
    chevron.line(to: NSPoint(x: 318 * u, y: 356 * u))
    (chevron.lineWidth, chevron.lineCapStyle, chevron.lineJoinStyle) = (78 * u, .round, .round)
    NSColor(srgbRed: 0.808, green: 0.804, blue: 0.765, alpha: 1).setStroke()
    chevron.stroke()
    NSColor(srgbRed: 0.227, green: 0.663, blue: 0.624, alpha: 1).setFill()
    NSBezierPath(roundedRect: NSRect(x: 590 * u, y: 330 * u, width: 124 * u, height: 364 * u), xRadius: 30 * u, yRadius: 30 * u).fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try draw(size).write(to: URL(fileURLWithPath: "\(folder)/icon_\(size)x\(size).png"))
    try draw(size * 2).write(to: URL(fileURLWithPath: "\(folder)/icon_\(size)x\(size)@2x.png"))
}
