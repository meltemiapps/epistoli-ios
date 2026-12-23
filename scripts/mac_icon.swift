// mac_icon.swift: makes the Mac icon sizes from the iOS icon, on the Mac's rounded shape with its
// usual margin. Run from the repository root: swift scripts/mac_icon.swift
import AppKit
let folder = "App/Resources/Assets.xcassets/AppIcon.appiconset/"
let source = NSImage(contentsOfFile: folder + "AppIcon-1024.png")!.cgImage(forProposedRect: nil, context: nil, hints: nil)!
for side in [16, 32, 64, 128, 256, 512, 1024] {
    let c = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let s = CGFloat(side), margin = s * 100 / 1024, box = CGRect(x: margin, y: margin, width: s - 2 * margin, height: s - 2 * margin)
    c.interpolationQuality = .high
    let shape = CGPath(roundedRect: box, cornerWidth: box.width * 0.225, cornerHeight: box.width * 0.225, transform: nil)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -s * 0.01), blur: s * 0.02, color: CGColor(gray: 0, alpha: 0.3))
    c.addPath(shape); c.setFillColor(CGColor(gray: 0, alpha: 1)); c.fillPath()
    c.restoreGState()
    c.addPath(shape); c.clip(); c.draw(source, in: box)
    let png = NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
    try! png.write(to: URL(fileURLWithPath: folder + "mac-\(side).png"))
}
