// Renders packaging/icon/AppIcon.svg into packaging/macos/AppIcon.icns. Run: swift scripts/make-icon.swift
import AppKit
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let svg = root.appendingPathComponent("packaging/icon/AppIcon.svg")
guard let image = NSImage(contentsOf: svg) else { fatalError("cannot read \(svg.path)") }
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
func png(_ px: Int, _ name: String, to dir: URL = iconset) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    image.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent(name))
}
for s in [16, 32, 128, 256, 512] { png(s, "icon_\(s)x\(s).png"); png(s * 2, "icon_\(s)x\(s)@2x.png") }
png(1024, "AppIcon-1024.png", to: root.appendingPathComponent("packaging/icon")) // shown in the README
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", root.appendingPathComponent("packaging/macos/AppIcon.icns").path]
try! p.run(); p.waitUntilExit()
print("OK: packaging/macos/AppIcon.icns")
