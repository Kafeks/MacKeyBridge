// Draws the MacKeyBridge icon: the Command sign with round loops on the left (Mac)
// and square, window-like loops on the right (Windows).
// Usage:  cd Mac/Icon && swift make-icon.swift [output folder]
// Writes AppIcon.icns, MacKeyBridge.ico and icon-1024.png (output folder: the current one by default).
import AppKit
import SwiftUI

let outDir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
let rgb = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: 1)
}

let background = color(0x1B1F3A), sign = color(0xF7A8D9)

/// The sign around (0, 0). The square loops are a little smaller than the round ones, so that both look equally big.
func signPath() -> CGPath {
    let a: CGFloat = 84, radius: CGFloat = 92, side: CGFloat = 174
    let path = CGMutablePath()
    for flip in [CGFloat(1), -1] {
        let left = CGAffineTransform(scaleX: -1, y: flip), right = CGAffineTransform(scaleX: 1, y: flip)
        path.move(to: CGPoint(x: a, y: 0), transform: left)
        path.addLine(to: CGPoint(x: a, y: a + radius), transform: left)
        path.addArc(center: CGPoint(x: a + radius, y: a + radius), radius: radius,
                    startAngle: .pi, endAngle: -.pi / 2, clockwise: true, transform: left)
        path.addLine(to: CGPoint(x: 0, y: a), transform: left)

        path.move(to: CGPoint(x: a, y: 0), transform: right)
        for (x, y) in [(a, a + side), (a + side, a + side), (a + side, a), (0, a)] {
            path.addLine(to: CGPoint(x: x, y: y), transform: right)
        }
    }
    return path
}

/// The artwork on a 1024 grid. `simple` is the 16-32 px version: a bigger, bolder sign.
func draw(_ c: CGContext, simple: Bool) {
    c.addPath(Path(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerRadius: 185,
                   style: .continuous).cgPath)
    c.setFillColor(background)
    c.fillPath()

    let scale: CGFloat = simple ? 1.04 : 0.88
    c.translateBy(x: 512 + 5 * scale, y: 512)
    c.scaleBy(x: scale, y: scale)
    c.addPath(signPath())
    c.setLineWidth(simple ? 66 : 58)
    c.setLineJoin(.round)
    c.setLineCap(.round)
    c.setStrokeColor(sign)
    c.strokePath()
}

/// `margin` is how much of the empty border stays (1: macOS grid, 0: edge to edge, for Windows).
func png(_ size: Int, margin: CGFloat = 1) -> Data {
    let c = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: rgb,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let visible = 824 + 200 * margin
    let scale = CGFloat(size) / visible
    c.scaleBy(x: scale, y: scale)
    c.translateBy(x: -(1024 - visible) / 2, y: -(1024 - visible) / 2)
    draw(c, simple: size <= 32)
    return NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
}

func ico(_ sizes: [Int]) -> Data {
    let images = sizes.map { png($0, margin: 0.1) }
    var out = Data()
    func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
    put(UInt16(0)); put(UInt16(1)); put(UInt16(sizes.count))
    var offset = 6 + 16 * sizes.count
    for (size, image) in zip(sizes, images) {
        put(UInt8(size % 256)); put(UInt8(size % 256)); put(UInt8(0)); put(UInt8(0))
        put(UInt16(1)); put(UInt16(32)); put(UInt32(image.count)); put(UInt32(offset))
        offset += image.count
    }
    images.forEach { out.append($0) }
    return out
}

let fm = FileManager.default
let set = fm.temporaryDirectory.appendingPathComponent("MacKeyBridge-\(UUID().uuidString).iconset")
try fm.createDirectory(at: set, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: set) }
for size in [16, 32, 128, 256, 512] {
    try png(size).write(to: set.appendingPathComponent("icon_\(size)x\(size).png"))
    try png(size * 2).write(to: set.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", set.path, "-o", outDir.appendingPathComponent("AppIcon.icns").path]
try tool.run()
tool.waitUntilExit()
guard tool.terminationStatus == 0 else { fatalError("iconutil failed") }
try png(1024).write(to: outDir.appendingPathComponent("icon-1024.png"))
try ico([16, 24, 32, 48, 64, 128, 256]).write(to: outDir.appendingPathComponent("MacKeyBridge.ico"))
print("Wrote AppIcon.icns, MacKeyBridge.ico and icon-1024.png to \(outDir.path)")
