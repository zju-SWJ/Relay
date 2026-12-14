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

  // The same paths draw both sizes. In a template, cut out the eyes and gap.
  private static func spirit(in ctx: CGContext, center: CGPoint, scale: CGFloat, small: Bool, menu: Bool) {
    ctx.saveGState()
    defer { ctx.restoreGState() }
    ctx.translateBy(x: center.x, y: center.y)
    ctx.scaleBy(x: scale, y: scale)

    let body = CGMutablePath()
    func curve(_ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat, _ x: CGFloat, _ y: CGFloat) {
      body.addCurve(to: CGPoint(x: x, y: y), control1: CGPoint(x: a, y: b), control2: CGPoint(x: c, y: d))
    }
    body.move(to: CGPoint(x: -35, y: 23))
    curve(-32, 10, -37, -34, 0, -34)
    curve(37, -34, 32, 10, 35, 23)
    curve(37, 34, 31, 37, 23, 32)
    curve(12, 25, 12, 36, 0, 36)
    curve(-12, 36, -12, 25, -23, 32)
    curve(-31, 37, -37, 34, -35, 23)
    body.closeSubpath()

    let white = CGColor(gray: 1, alpha: 1)
    if small {
      if menu { ctx.setBlendMode(.clear) }
      ctx.setStrokeColor(white)
      ctx.setLineWidth((menu ? 10 : 6) / scale)
      ctx.addPath(body)
      ctx.strokePath()
    }
    ctx.addPath(body)
    if menu {
      ctx.setBlendMode(.normal)
      ctx.setFillColor(CGColor(gray: 0, alpha: 1))
      ctx.fillPath()
      ctx.setBlendMode(.clear)
    } else {
      ctx.clip()
      paint(ctx, small: small)
    }

    let width: CGFloat = menu ? 12 : (small ? 11 : 9.5)
    let height: CGFloat = menu ? 23 : (small ? 21 : 19)
    ctx.setFillColor(white)
    for offset: CGFloat in [-10, 10] {
      let eye = CGRect(x: offset - (small ? 3 : 2) - width / 2, y: -3 - height / 2,
        width: width, height: height)
      ctx.addPath(CGPath(roundedRect: eye, cornerWidth: width / 2, cornerHeight: width / 2, transform: nil))
      ctx.fillPath()
    }
  }

  private static func paint(_ ctx: CGContext, small: Bool) {
    let stops = small ? [0xad8bff, 0x8264ff, 0x5937f3] : [0x42bdff, 0x2180ff, 0x234ae6]
    let colors = stops.map {
      CGColor(srgbRed: CGFloat($0 >> 16) / 255, green: CGFloat($0 >> 8 & 255) / 255,
        blue: CGFloat($0 & 255) / 255, alpha: 1)
    }
    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
      colors: colors as CFArray, locations: nil)!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: -24, y: -32), end: CGPoint(x: 24, y: 31),
      options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
  }

  private static func render(_ size: Int, _ menu: Bool = false) -> Data {
    let width = menu ? size * 20 / 18 : size
    let ctx = CGContext(
      data: nil, width: width, height: size, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.translateBy(x: CGFloat(width) / 2, y: CGFloat(size) / 2)
    let scale = CGFloat(size) / (menu ? 82 : 124)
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
    spirit(in: ctx, center: CGPoint(x: -12, y: -7), scale: 0.82, small: false, menu: menu)
    spirit(in: ctx, center: CGPoint(x: 19, y: 16), scale: 0.59, small: true, menu: menu)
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
