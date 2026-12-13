// Run `swift tool/generate_brand.swift` from the project root on macOS.
// All coordinates are on a 1024-point canvas, with the origin at top left.
import Foundation
import CoreGraphics
import ImageIO

let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
let ios = "ios/Runner/Assets.xcassets"
let android = "android/app/src/main/res"

func color(_ hex: Int) -> CGColor {
    let components = [16, 8, 0].map { CGFloat((hex >> $0) & 255) / 255 }
    return CGColor(colorSpace: rgb, components: components + [1])!
}

func gradient(_ c: CGContext, _ colors: [Int], from: CGPoint, to: CGPoint) {
    let fill = CGGradient(colorsSpace: rgb, colors: colors.map(color) as CFArray, locations: nil)!
    c.drawLinearGradient(fill, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

func mark(_ c: CGContext, monochrome: Bool) {
    // A photo landscape nested in a single continuous cloud silhouette.
    c.setFillColor(color(0xffffff))
    c.move(to: CGPoint(x: 318, y: 774))
    c.addCurve(to: CGPoint(x: 280, y: 403), control1: CGPoint(x: 89, y: 774), control2: CGPoint(x: 62, y: 454))
    c.addCurve(to: CGPoint(x: 746, y: 437), control1: CGPoint(x: 350, y: 156), control2: CGPoint(x: 708, y: 175))
    c.addCurve(to: CGPoint(x: 724, y: 774), control1: CGPoint(x: 953, y: 468), control2: CGPoint(x: 935, y: 774))
    c.closePath()
    c.fillPath()

    if monochrome { c.setBlendMode(.clear) }
    c.setFillColor(color(0xffad22))
    c.fillEllipse(in: CGRect(x: 404, y: 335, width: 124, height: 124))

    c.saveGState()
    c.move(to: CGPoint(x: 222, y: 633))
    c.addLine(to: CGPoint(x: 342, y: 513))
    c.addQuadCurve(to: CGPoint(x: 393, y: 513), control: CGPoint(x: 367, y: 487))
    c.addLine(to: CGPoint(x: 575, y: 695))
    c.addLine(to: CGPoint(x: 318, y: 695))
    c.addQuadCurve(to: CGPoint(x: 222, y: 633), control: CGPoint(x: 251, y: 695))
    c.clip()
    gradient(c, [0x18c9e5, 0x0099e3], from: CGPoint(x: 310, y: 500), to: CGPoint(x: 423, y: 695))
    c.restoreGState()

    c.saveGState()
    c.move(to: CGPoint(x: 352, y: 695))
    c.addLine(to: CGPoint(x: 588, y: 459))
    c.addQuadCurve(to: CGPoint(x: 648, y: 459), control: CGPoint(x: 618, y: 429))
    c.addLine(to: CGPoint(x: 805, y: 616))
    c.addQuadCurve(to: CGPoint(x: 718, y: 695), control: CGPoint(x: 795, y: 695))
    c.closePath()
    c.clip()
    gradient(c, [0x078fef, 0x2050d9], from: CGPoint(x: 644, y: 445), to: CGPoint(x: 540, y: 710))
    c.restoreGState()
}

enum Variant { case icon, rounded, foreground, background, mono }

func render(_ path: String, _ size: Int, _ variant: Variant) throws {
    let alpha: CGImageAlphaInfo = (variant == .icon || variant == .background) ? .noneSkipLast : .premultipliedLast
    func bitmap(_ n: Int) -> CGContext {
        CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4, space: rgb, bitmapInfo: alpha.rawValue)!
    }
    let n = max(size * 2, 512)
    let c = bitmap(n)
    c.translateBy(x: 0, y: CGFloat(n))
    c.scaleBy(x: CGFloat(n) / 1024, y: -CGFloat(n) / 1024)
    if variant == .rounded {
        c.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: 1024, height: 1024), cornerWidth: 224, cornerHeight: 224, transform: nil))
        c.clip()
    }
    if variant == .foreground || variant == .mono {
        // Leave room for launcher masks, parallax and themed icons.
        c.translateBy(x: 128, y: 128)
        c.scaleBy(x: 0.75, y: 0.75)
    } else {
        gradient(c, [0x12bdea, 0x007ee1, 0x2145c7], from: CGPoint(x: 165, y: 0), to: CGPoint(x: 845, y: 1024))
    }
    if variant != .background { mark(c, monochrome: variant == .mono) }
    let output = bitmap(size)
    output.interpolationQuality = .high
    output.draw(c.makeImage()!, in: CGRect(x: 0, y: 0, width: size, height: size))
    let url = URL(fileURLWithPath: path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let png = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(png, output.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(png))
}

let set = "\(ios)/AppIcon.appiconset"
let contents = try Data(contentsOf: URL(fileURLWithPath: "\(set)/Contents.json"))
let catalog = try JSONSerialization.jsonObject(with: contents) as! [String: Any]
for item in catalog["images"] as! [[String: String]] {
    let points = Double(item["size"]!.split(separator: "x")[0])!
    let scale = Double(item["scale"]!.dropLast())!
    try render("\(set)/\(item["filename"]!)", Int(points * scale), .icon)
}
for scale in 1...3 {
    let suffix = scale == 1 ? "" : "@\(scale)x"
    try render("\(ios)/LaunchImage.imageset/LaunchImage\(suffix).png", 88 * scale, .rounded)
}
for (density, size) in [("mdpi",48), ("hdpi",72), ("xhdpi",96), ("xxhdpi",144), ("xxxhdpi",192)] {
    try render("\(android)/mipmap-\(density)/ic_launcher.png", size, .rounded)
}
try render("\(android)/drawable-xxxhdpi/brand_foreground.png", 432, .foreground)
try render("\(android)/drawable-xxxhdpi/brand_background.png", 432, .background)
try render("\(android)/drawable-xxxhdpi/brand_mono.png", 432, .mono)
try render("\(android)/drawable-xxxhdpi/launch_mark.png", 352, .rounded)
try render("assets/ncloud.png", 192, .rounded)
