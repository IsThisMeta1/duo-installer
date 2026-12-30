import AppKit
// render.swift <svg> <out folder>: iOS icon (full square) and Mac icons (rounded, with margin)
let a = CommandLine.arguments, img = NSImage(contentsOfFile: a[1])!, out = a[2]
func png(_ px: Int, mac: Bool, _ name: String) {
    let c = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: (mac ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue)!
    c.interpolationQuality = .high; NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
    let s = CGFloat(px); var r = CGRect(x: 0, y: 0, width: s, height: s)
    if mac { r = r.insetBy(dx: s * 100 / 1024, dy: s * 100 / 1024); NSBezierPath(roundedRect: r, xRadius: s * 185 / 1024, yRadius: s * 185 / 1024).addClip() }
    img.draw(in: r); try! NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out + "/" + name))
}
png(1024, mac: false, "ios.png"); for n in [16, 32, 64, 128, 256, 512, 1024] { png(n, mac: true, "mac\(n).png") }
