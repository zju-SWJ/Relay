import AppKit

@main
struct Icon {
  private static func plate() -> CGPath {
    let path = CGMutablePath()
    path.move(to: CGPoint(x: 0, y: -50))
    for i in 0..<4 {
      let t = CGAffineTransform(rotationAngle: CGFloat(i) * .pi / 2)
      path.addLine(to: CGPoint(x: 20, y: -50).applying(t))
      path.addCurve(to: CGPoint(x: 50, y: -20).applying(t),
        control1: CGPoint(x: 42.5, y: -50).applying(t), control2: CGPoint(x: 50, y: -42.5).applying(t))
    }
    path.closeSubpath()
    return path
  }

  private static func render(_ size: Int, _ menu: Bool = false) -> Data {
    let ctx = CGContext(
      data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(size) / (menu ? 84 : 124)
    ctx.translateBy(x: CGFloat(size) / 2, y: CGFloat(size) / 2)
    ctx.scaleBy(x: scale, y: -scale)
    if !menu {
      ctx.saveGState()
      ctx.setShadow(offset: CGSize(width: 0, height: -1.8 * scale), blur: 2.9 * scale,
        color: CGColor(gray: 0, alpha: 0.19))
      ctx.setFillColor(CGColor(gray: 1, alpha: 1))
      ctx.addPath(plate())
      ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.07))
      ctx.setLineWidth(0.45)
      ctx.drawPath(using: .fillStroke)
      ctx.restoreGState()
    }
    RelayMark.draw(in: ctx, progress: 1, tint: menu ? CGColor(gray: 0, alpha: 1) : nil, compact: menu || size <= 64)
    return NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
  }

  static func main() throws {
    let out = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let set = out.appendingPathComponent("Relay.iconset")
    try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
    for n in [16, 32, 128, 256, 512] {
      for r in 1...2 {
        let name = "icon_\(n)x\(n)" + (r == 2 ? "@2x" : "") + ".png"
        try render(n * r).write(to: set.appendingPathComponent(name))
      }
    }
    for r in 1...2 {
      try render(18 * r, true).write(
        to: out.appendingPathComponent(r == 1 ? "RelayTemplate.png" : "RelayTemplate@2x.png"))
    }
  }
}
