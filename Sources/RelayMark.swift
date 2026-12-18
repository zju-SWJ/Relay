import CoreGraphics

// Receipt indicator sprite rendered into cached NSImages.
enum RelayMark {
  private static let space = CGColorSpace(name: CGColorSpace.sRGB)!
  private static func color(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 255) / 255,
      blue: CGFloat(hex & 255) / 255, alpha: alpha)
  }

  private static let body: CGPath = {
    let p = CGMutablePath()
    func curve(_ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat, _ x: CGFloat, _ y: CGFloat) {
      p.addCurve(to: CGPoint(x: x, y: y), control1: CGPoint(x: a, y: b), control2: CGPoint(x: c, y: d))
    }
    p.move(to: CGPoint(x: -38, y: 14))
    curve(-34, 3, -37, -23, -19, -23)
    curve(-7, -23, 0, -16.5, 0, -6)
    p.addLine(to: CGPoint(x: 0, y: 14))
    curve(0, 20, -2, 22, -5, 21)
    curve(-8, 20, -10, 16.5, -14.5, 20)
    curve(-18, 23.6, -21, 23.6, -25, 20.5)
    curve(-30, 16.4, -31, 22, -35, 21.5)
    curve(-38.7, 21.2, -39.3, 18, -38, 14)
    p.closeSubpath()
    return p
  }()

  private static func paint(_ body: CGPath, in ctx: CGContext, left: Bool) {
    let stops = left ? [0x3597ff, 0x1e67fd, 0x1648e3] : [0x948aff, 0x7366ff, 0x5836f4]
    ctx.addPath(body)
    ctx.clip()
    let gradient = CGGradient(colorsSpace: space, colors: stops.map { color($0) } as CFArray, locations: nil)!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: -26, y: -24), end: CGPoint(x: -12, y: 23),
      options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    let glow = CGGradient(colorsSpace: space, colors: [color(0xffffff, 0.2), color(0xffffff, 0)] as CFArray,
      locations: nil)!
    let center = CGPoint(x: -22, y: -23)
    ctx.drawRadialGradient(glow, startCenter: center, startRadius: 0, endCenter: center, endRadius: 18, options: [])
  }

  enum Side { case left, right }

  // Coordinates are centered, with positive y pointing down.
  static func draw(in ctx: CGContext, side: Side, tint: CGColor? = nil) {
    ctx.saveGState()
    defer { ctx.restoreGState() }
    // Both receipts sit to the right of the answer and look back at it.
    ctx.translateBy(x: 19.4, y: 0)
    if let tint {
      ctx.setFillColor(tint)
      ctx.addPath(body)
      ctx.fillPath()
      ctx.setBlendMode(.clear)
    } else {
      ctx.saveGState()
      paint(body, in: ctx, left: side == .left)
      ctx.restoreGState()
    }
    ctx.setFillColor(color(0xffffff))
    for offset: CGFloat in [-4.85, 4.85] {
      let rect = CGRect(x: -19.4 + offset - 4.5 - 5.7 / 2, y: -1.6 - 6, width: 5.7, height: 12)
      ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 2.85, cornerHeight: 2.85, transform: nil))
      ctx.fillPath()
    }
  }
}
