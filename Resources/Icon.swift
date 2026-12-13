import AppKit

// The same pair of paths is used for Finder and the monochrome status item.
let out = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
  CGColor(
    colorSpace: rgb,
    components: [
      CGFloat((hex >> 16) & 255) / 255, CGFloat((hex >> 8) & 255) / 255, CGFloat(hex & 255) / 255,
      alpha,
    ])!
}
func bubble() -> CGPath {
  let p = CGMutablePath()
  p.move(to: CGPoint(x: 334, y: 214))
  p.addLine(to: CGPoint(x: 546, y: 214))
  p.addCurve(
    to: CGPoint(x: 686, y: 354), control1: CGPoint(x: 626, y: 214),
    control2: CGPoint(x: 686, y: 274))
  p.addCurve(
    to: CGPoint(x: 546, y: 494), control1: CGPoint(x: 686, y: 434),
    control2: CGPoint(x: 626, y: 494))
  p.addLine(to: CGPoint(x: 363, y: 494))
  p.addCurve(
    to: CGPoint(x: 222, y: 557), control1: CGPoint(x: 325, y: 536),
    control2: CGPoint(x: 274, y: 556))
  p.addCurve(
    to: CGPoint(x: 211, y: 533), control1: CGPoint(x: 205, y: 558),
    control2: CGPoint(x: 201, y: 545))
  p.addCurve(
    to: CGPoint(x: 247, y: 464), control1: CGPoint(x: 233, y: 506),
    control2: CGPoint(x: 241, y: 485))
  p.addCurve(
    to: CGPoint(x: 194, y: 354), control1: CGPoint(x: 214, y: 437),
    control2: CGPoint(x: 194, y: 400))
  p.addCurve(
    to: CGPoint(x: 334, y: 214), control1: CGPoint(x: 194, y: 274),
    control2: CGPoint(x: 254, y: 214))
  p.closeSubpath()
  return p
}
func arrow(_ bold: Bool) -> CGPath {
  let path = CGMutablePath()
  path.move(to: CGPoint(x: 323, y: 354))
  path.addLine(to: CGPoint(x: 550, y: 354))
  path.move(to: CGPoint(x: 485, y: 286))
  path.addLine(to: CGPoint(x: 554, y: 354))
  path.addLine(to: CGPoint(x: 485, y: 422))
  return path.copy(
    strokingWithWidth: bold ? 62 : 48, lineCap: .round, lineJoin: .round, miterLimit: 1)
}
func render(_ size: Int, _ menu: Bool = false) -> Data {
  let ctx = CGContext(
    data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: rgb,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  let scale = CGFloat(size) / (menu ? 744 : 1024)
  ctx.translateBy(x: 0, y: CGFloat(size))
  ctx.scaleBy(x: scale, y: -scale)
  if menu { ctx.translateBy(x: -140, y: -140) }
  func paint(_ p: CGPath, _ c: CGColor) {
    ctx.addPath(p)
    ctx.setFillColor(c)
    ctx.fillPath()
  }
  func gradient(_ p: CGPath, _ colors: [CGColor], _ start: CGPoint, _ end: CGPoint) {
    ctx.saveGState()
    ctx.addPath(p)
    ctx.clip()
    let g = CGGradient(colorsSpace: rgb, colors: colors as CFArray, locations: nil)!
    ctx.drawLinearGradient(
      g, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
  }
  func edge(_ p: CGPath, _ width: CGFloat, _ c: CGColor) {
    ctx.addPath(p)
    ctx.setStrokeColor(c)
    ctx.setLineWidth(width)
    ctx.strokePath()
  }
  func raised(_ p: CGPath, _ c: CGColor, _ blur: CGFloat, _ dy: CGFloat) {
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -dy * scale), blur: blur * scale, color: c)
    paint(p, color(0x182067))
    ctx.restoreGState()
  }
  if !menu {
    let plate = NSBezierPath(
      roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 191, yRadius: 191
    ).cgPath
    raised(plate, color(0x090d2d, 0.28), 18, 10)
    gradient(
      plate, [color(0x8276ff), color(0x4c43e6), color(0x251b95), color(0x101445)],
      CGPoint(x: 194, y: 83), CGPoint(x: 717, y: 993))
    gradient(
      plate, [color(0x02aeff, 0.7), color(0x4274ff, 0), color(0xb32aff, 0.28)],
      CGPoint(x: 40, y: 550), CGPoint(x: 947, y: 361))
    ctx.saveGState()
    ctx.addPath(plate)
    ctx.clip()
    edge(plate, 12, color(0xffffff, 0.13))
    edge(plate, 4, color(0xffffff, 0.42))
    ctx.restoreGState()
  }
  for bottom in [true, false] {
    ctx.saveGState()
    if bottom {
      ctx.translateBy(x: 1024, y: 1024)
      ctx.scaleBy(x: -1, y: -1)
    }
    if menu { ctx.translateBy(x: 0, y: -21) }
    let b = bubble()
    let a = arrow(size <= 64)
    if menu {
      paint(b, color(0))
      ctx.setBlendMode(.clear)
      paint(a, color(0))
    } else {
      raised(b, color(0x0e034a, 0.55), 31, 17)
      let c =
        bottom
        ? [color(0x42d9ff), color(0x8bf9ff), color(0xe0ffff)]
        : [color(0xffffff), color(0xf7faff), color(0xd4dcff)]
      gradient(b, c, CGPoint(x: 478, y: 216), CGPoint(x: 416, y: 518))
      edge(b, 4, color(0xffffff, 0.66))
      gradient(
        a, [color(0x3726b3), color(0x3449e0)], CGPoint(x: 327, y: 252), CGPoint(x: 536, y: 427))
    }
    ctx.restoreGState()
  }
  return NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
}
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
