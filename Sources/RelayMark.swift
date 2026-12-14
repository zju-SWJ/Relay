import CoreGraphics

// Shared by receipt indicators and the animated composer control.
enum RelayMark {
  private static let space = CGColorSpace(name: CGColorSpace.sRGB)!
  private static func color(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 255) / 255,
      blue: CGFloat(hex & 255) / 255, alpha: alpha)
  }

  private static func smooth(_ t: CGFloat) -> CGFloat {
    let v = min(1, max(0, t))
    return v * v * (3 - 2 * v)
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

  private static let star: CGPath = {
    let path = CGMutablePath()
    path.move(to: CGPoint(x: -0.073, y: -0.925))
    for i in 0..<4 {
      let turn = CGAffineTransform(rotationAngle: CGFloat(i) * .pi / 2)
      func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y).applying(turn) }
      path.addCurve(to: point(0.073, -0.925), control1: point(-0.05, -1.02), control2: point(0.05, -1.02))
      path.addCurve(to: point(0.925, -0.073), control1: point(0.19, -0.38), control2: point(0.38, -0.19))
    }
    path.closeSubpath()
    return path
  }()

  private static func paint(_ body: CGPath, in ctx: CGContext, left: Bool) {
    let stops = left ? [0x3597ff, 0x1e67fd, 0x1648e3] : [0x948aff, 0x7366ff, 0x5836f4]
    let colors = stops.map { color($0) }
    ctx.addPath(body)
    ctx.clip()
    let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: -26, y: -24), end: CGPoint(x: -12, y: 23),
      options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    let glow = CGGradient(colorsSpace: space, colors: [color(0xffffff, 0.2), color(0xffffff, 0)] as CFArray,
      locations: nil)!
    let center = CGPoint(x: -22, y: -23)
    ctx.drawRadialGradient(glow, startCenter: center, startRadius: 0, endCenter: center, endRadius: 18, options: [])
  }

  enum Side { case left, right }

  // Coordinates are centered, with positive y pointing down.
  static func draw(in ctx: CGContext, progress: CGFloat, tint: CGColor? = nil,
    single: Side? = nil
  ) {
    let t = single == nil ? progress : 0
    ctx.saveGState()
    defer { ctx.restoreGState() }
    let amount = smooth(t)
    // Leave a gap between the pair and make room for the star above them.
    let distance = 8 - 4.5 * amount
    let width = 0.83 + 0.08 * amount
    ctx.translateBy(x: 0, y: 5.5 * amount)
    let gaze: CGFloat = single == nil ? -2.5 + 3.1 * smooth((t + 0.05) / 0.65) + 3.2 * amount : -4.5
    let eyeWidth = 5.7 - 0.9 * amount
    let eyeHeight: CGFloat = 12 - 9 * smooth(1 - abs(t - 0.43) / 0.17)
    for side in [Side.left, .right] where single == nil || side == single {
      let left = side == .left
      ctx.saveGState()
      if single != nil {
        // Both receipts sit to the right of the answer and look back at it.
        ctx.translateBy(x: 19.4, y: 0)
      } else {
        if !left { ctx.scaleBy(x: -1, y: 1) }
        ctx.translateBy(x: -distance, y: 0)
        ctx.scaleBy(x: width, y: 1)
      }
      if let tint {
        ctx.setFillColor(tint)
        ctx.addPath(body)
        ctx.fillPath()
      } else {
        ctx.saveGState()
        paint(body, in: ctx, left: left)
        ctx.restoreGState()
      }
      if tint != nil { ctx.setBlendMode(.clear) }
      ctx.setFillColor(color(0xffffff))
      for offset: CGFloat in [-4.85, 4.85] {
        let rect = CGRect(x: -19.4 + offset + gaze - eyeWidth / 2, y: -1.6 - eyeHeight / 2,
          width: eyeWidth, height: eyeHeight)
        let r = min(eyeWidth, eyeHeight) / 2
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil))
        ctx.fillPath()
      }
      ctx.restoreGState()
    }
    let radius = 8 * smooth((t - 0.61) / 0.39)
    guard radius > 0 else { return }
    ctx.translateBy(x: 0, y: -30)
    ctx.scaleBy(x: radius, y: radius * 1.12)
    ctx.setFillColor(color(0xF5B400))
    ctx.addPath(star)
    ctx.fillPath()
  }
}
