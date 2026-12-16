import SwiftUI
import SwiftMath
import Textual

final class Formula {
  let image: NSImage
  let descent: CGFloat

  private static let cache: NSCache<NSString, Formula> = {
    let cache = NSCache<NSString, Formula>()
    cache.countLimit = 256
    cache.totalCostLimit = 12 * 1024 * 1024
    return cache
  }()

  private init(image: NSImage, descent: CGFloat) {
    self.image = image
    self.descent = descent
  }

  static func isDisplay(_ raw: String) -> Bool {
    raw.hasPrefix("$$") || raw.hasPrefix("\\[")
  }

  static func render(_ raw: String, size: CGFloat) -> Formula? {
    let key = "\(size):\(raw)" as NSString
    if let hit = cache.object(forKey: key) { return hit }
    let display = isDisplay(raw)
    let n = raw.hasPrefix("$") && !display ? 1 : 2
    let latex = String(raw.dropFirst(n).dropLast(n)).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !latex.isEmpty else { return nil }
    var math = MathImage(latex: latex, fontSize: size, textColor: .black, labelMode: display ? .display : .text)
    let (error, image, layout) = math.asImage()
    guard error == nil, let image, let layout, image.size.width > 0, image.size.height > 0 else { return nil }
    let result = Formula(image: image, descent: layout.descent)
    cache.setObject(result, forKey: key, cost: Int(image.size.width * image.size.height * 16))
    return result
  }

  var template: Image { Image(nsImage: image).renderingMode(.template) }
}

private struct Equation: Attachment {
  let description: String
  let image: Image
  let size: CGSize
  let descent: CGFloat
  init?(_ raw: String) {
    guard let formula = Formula.render(raw, size: 16) else { return nil }
    description = raw
    image = formula.template
    size = formula.image.size
    descent = formula.descent
  }

  var selectionStyle: AttachmentSelectionStyle { .text }
  var body: some View { image }
  func baselineOffset(in _: TextEnvironmentValues) -> CGFloat { -descent }
  func sizeThatFits(_: ProposedViewSize, in _: TextEnvironmentValues) -> CGSize { size }
  static func == (lhs: Self, rhs: Self) -> Bool { lhs.description == rhs.description }
  func hash(into hasher: inout Hasher) { hasher.combine(description) }
}

// Protect TeX before Markdown consumes backslashes, underscores and table separators.
// Only bridge delimiters. SwiftMath handles the complete expression or it stays literal.
struct ReplyMarkdown {
  enum Part {
    case markdown(String, Inline)
    case display(String, Formula)
  }
  let parts: [Part]

  private static let tokens = try! NSRegularExpression(pattern:
    #"(?ms)^ {0,3}(`{3,}|~{3,})[^\n]*\n.*?(?:^ {0,3}\1[ \t]*$|\z)|(`+)[^`\n]*?\2|(?<!\\)(\$\$.+?\$\$|\$(?![\s$])[^\n$]+?(?<![\s，。、：；！？])\$(?![\d\\])|\\\(.+?\\\)|\\\[.+?\\\])"#)
  private static let strong = try! NSRegularExpression(pattern: #"(?<![\\*])\*\*(?!\s|\*)([^\n]*?\S)\*\*(?!\*)"#)
  private final class CacheBox {
    let parts: [Part]
    init(_ parts: [Part]) { self.parts = parts }
  }
  private static let cache: NSCache<NSString, CacheBox> = {
    let store = NSCache<NSString, CacheBox>()
    store.countLimit = 256
    return store
  }()

  static func cached(_ input: String) -> [Part] {
    let key = input as NSString
    if let hit = cache.object(forKey: key) { return hit.parts }
    let parts = ReplyMarkdown(input).parts
    cache.setObject(CacheBox(parts), forKey: key)
    return parts
  }

  init(_ input: String) {
    var parts = [Part]()
    let source = input as NSString
    var equations = [Unicode.Scalar: String]()
    var next = 0xF0000
    let used = Set(input.unicodeScalars.filter { $0.value >= next })
    let adjustBold = input.contains("**") && !input.contains("\u{200A}")
    func prose(_ s: String) -> String {
      // CommonMark treats stars next to CJK punctuation as literal. Preserve empty table cells.
      let text = adjustBold ? Self.strong.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s),
        withTemplate: "\u{200A}**$1**\u{200A}") : s
      guard text.contains("|") else { return text }
      return text.replacingOccurrences(of: #"(?<=\|)[ \t]*(?=\|)"#, with: "\u{200B}", options: .regularExpression)
    }
    var start = 0
    var result = ""
    func flush() {
      if !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        parts.append(.markdown(result, Inline(equations: equations, adjustBold: adjustBold)))
      }
      equations = [:]
      result = ""
    }
    for match in Self.tokens.matches(in: input, range: NSRange(location: 0, length: source.length)) {
      result += prose(source.substring(with: NSRange(location: start, length: match.range.location - start)))
      let raw = source.substring(with: match.range)
      start = NSMaxRange(match.range)
      guard match.range(at: 3).location != NSNotFound else { result += raw; continue }
      while let scalar = Unicode.Scalar(next), used.contains(scalar) { next += 1 }
      guard let key = Unicode.Scalar(next) else { result += raw; continue }
      next += 1
      let standalone = Formula.isDisplay(raw)
        && (match.range.location == 0 || source.character(at: match.range.location - 1) == 10)
        && (start == source.length || source.character(at: start) == 10)
      if standalone, let formula = Formula.render(raw, size: 19) {
        flush()
        parts.append(.display(raw, formula))
      } else {
        equations[key] = raw
        result.unicodeScalars.append(key)
      }
    }
    result += prose(source.substring(from: start))
    flush()
    self.parts = parts
  }

  struct Inline: MarkupParser {
    let equations: [Unicode.Scalar: String]
    let adjustBold: Bool

    func attributedString(for input: String) -> AttributedString {
      let parser = AttributedStringMarkdownParser.markdown()
      var parsed = (try? parser.attributedString(for: input)) ?? AttributedString(input)
      // Relay previews local attachments separately. Do not load remote images.
      parsed.imageURL = nil
      guard adjustBold || !equations.isEmpty else { return parsed }
      // Keep the source indices valid while replacing attachments.
      var output = AttributedString()
      var start = parsed.startIndex
      for i in parsed.unicodeScalars.indices {
        let scalar = parsed.unicodeScalars[i]
        guard equations[scalar] != nil || (adjustBold && scalar == "\u{200A}") else { continue }
        output.append(AttributedString(parsed[start..<i]))
        start = parsed.unicodeScalars.index(after: i)
        guard let item = equations[scalar] else { continue }
        let range = i..<start
        var attributes = parsed[range].runs.first!.attributes
        let isCode = attributes.inlinePresentationIntent?.contains(.code) == true ||
          attributes.presentationIntent?.components.contains {
            if case .codeBlock = $0.kind { return true }
            return false
          } == true
        if !isCode, let math = Equation(item) {
          attributes.textual.attachment = AnyAttachment(math)
          output.append(AttributedString("\u{FFFC}", attributes: attributes))
        } else {
          output.append(AttributedString(item, attributes: attributes))
        }
      }
      output.append(AttributedString(parsed[start...]))
      return output
    }
  }
}

private struct ReplyParagraph: StructuredText.ParagraphStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .textual.lineSpacing(.fontScaled(0.32))
      .textual.blockSpacing(.fontScaled(top: 0.95))
  }
}

private struct ReplyHeading: StructuredText.HeadingStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .textual.fontScale([1.4, 1.25, 1.125, 1, 1, 1][configuration.headingLevel-1])
      .fontWeight(.semibold)
      .textual.blockSpacing(.fontScaled(top: 1.25, bottom: 0.65))
  }
}

// Keep code in the surrounding selection surface. A nested horizontal scroll
// view intercepts drags on macOS, even when the block fits the column.
private struct ReplyCodeBlock: StructuredText.CodeBlockStyle {
  func makeBody(configuration: Configuration) -> some View {
    let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
    configuration.label
      .textual.lineSpacing(.fontScaled(0.39))
      .textual.fontScale(0.882)
      .monospaced()
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.vertical, 8).padding(.horizontal, 14)
      .background(Color.primary.opacity(0.045), in: shape)
      .overlay { shape.strokeBorder(Color(nsColor: .gridColor)).allowsHitTesting(false) }
      .textual.blockSpacing(.fontScaled(top: 0.88))
  }
}

private struct ReplyCell: StructuredText.TableCellStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.font(.system(size: 14, weight: configuration.row == 0 ? .semibold : .regular))
      .monospacedDigit().lineSpacing(3).fixedSize(horizontal: false, vertical: true)
      .frame(minWidth: 40, alignment: .leading).padding(7)
  }
}

// Propose the column width without forcing the grid into it. When even its
// minimum width won't fit, scroll at the grid's natural size.
private struct ReplyTableLayout: Layout {
  let width: CGFloat?

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let grid = subviews[0]
    let size = grid.sizeThatFits(ProposedViewSize(width: width, height: nil))
    if let width, size.width > width { return grid.sizeThatFits(.unspecified) }
    return size
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
  }
}

private struct ReplyTable: StructuredText.TableStyle {
  @State private var width: CGFloat?

  func makeBody(configuration: Configuration) -> some View {
    // Textual's Overflow isolates selection. Keep cells in the surrounding
    // paragraph selection so a drag across the table also copies its rows.
    ScrollView(.horizontal) {
      ReplyTableLayout(width: width) {
        configuration.label
          .textual.tableOverlay { layout in
            Canvas { context, _ in
              for i in layout.rowIndices {
                let row = layout.rowBounds(i)
                let rule = CGRect(x: row.minX, y: row.maxY, width: row.width, height: 1)
                context.fill(Path(rule), with: .color(.primary.opacity(i == 0 ? 0.16 : 0.08)))
              }
            }
          }
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .defaultScrollAnchor(.center, for: .alignment)
    .onScrollGeometryChange(for: CGFloat.self, of: { $0.containerSize.width }) { _, new in width = new }
    .textual.tableCellSpacing(horizontal: 1, vertical: 1)
    .textual.blockSpacing(.fontScaled(top: 1, bottom: 1))
  }
}

@discardableResult
func copyMessageText(_ text: String, to board: NSPasteboard = .general) -> Bool {
  board.clearContents()
  return board.setString(text, forType: .string)
}

// Textual owns the selection overlay. Find the enclosing message by its
// bounds at menu time, even when identical passages appear in both columns.
struct ReplySource: NSViewRepresentable {
  let id: UUID

  final class Marker: NSView {
    var sourceID: UUID?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }

  func makeNSView(context: Context) -> Marker { Marker() }
  func updateNSView(_ view: Marker, context: Context) { view.sourceID = id }

  static func find(in root: NSView, at location: NSPoint) -> UUID? {
    if let marker = root as? Marker,
      marker.bounds.contains(marker.convert(location, from: nil)), !marker.isHiddenOrHasHiddenAncestor {
      return marker.sourceID
    }
    for view in root.subviews {
      if let id = find(in: view, at: location) { return id }
    }
    return nil
  }
}

// Textual's TextSelectionInteraction can miss the final non-empty Text.LayoutKey
// pass when a StructuredText mounts inside an already-sized ScrollView. A single
// sub-pixel layout nudge forces its GeometryReader to flush the real layouts.
private struct SelectionSync: ViewModifier {
  private final class Tracker {
    var layouts: [Text.Layout] = []
    var pending: DispatchWorkItem?
  }
  @State private var settled = false
  @State private var tracker = Tracker()

  func body(content: Content) -> some View {
    content
      .padding(.top, settled ? 0 : 0.01)
      .backgroundPreferenceValue(Text.LayoutKey.self) { value in
        let layouts = value.map(\.layout)
        if layouts.contains(where: { !$0.isEmpty }) && layouts != tracker.layouts {
          let _ = {
            tracker.layouts = layouts
            tracker.pending?.cancel()
            let work = DispatchWorkItem { settled.toggle() }
            tracker.pending = work
            DispatchQueue.main.async(execute: work)
          }()
        }
        Color.clear
      }
      .onDisappear { tracker.pending?.cancel() }
  }
}

// Split a Markdown reply into top-level structural blocks (keeping fenced code,
// display math, tables and contiguous lists intact) and fold outward from the
// middle so a much taller side-by-side reply approximates the shorter peer.
struct CollapsedReply: Equatable {
  let head: String
  let tail: String
  let hiddenCount: Int
}

enum ReplyCollapse {
  static func blocks(_ input: String, limit: Int? = nil) -> [String] {
    var result = [String]()
    var current = [Substring]()
    var fence: (char: Character, count: Int)? = nil
    var mathFence: String? = nil

    func flush() {
      guard !current.isEmpty else { return }
      let text = current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
      if !text.isEmpty { result.append(text) }
      current.removeAll(keepingCapacity: true)
    }
    func fencePrefix(_ trimmed: Substring) -> (Character, Int)? {
      guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
      let count = trimmed.prefix { $0 == first }.count
      return count >= 3 ? (first, count) : nil
    }
    func isHeading(_ trimmed: Substring) -> Bool {
      let hashes = trimmed.prefix { $0 == "#" }.count
      guard (1...6).contains(hashes) else { return false }
      let rest = trimmed.dropFirst(hashes)
      return rest.first == " " || rest.first == "\t"
    }
    func isRule(_ trimmed: Substring) -> Bool {
      let compact = trimmed.filter { $0 != " " && $0 != "\t" }
      guard compact.count >= 3, let c = compact.first, c == "-" || c == "*" || c == "_" else { return false }
      return compact.allSatisfy { $0 == c }
    }

    var index = input.startIndex
    while index < input.endIndex {
      if let limit, result.count >= limit { return Array(result.prefix(limit)) }
      let newline = input[index...].firstIndex(where: \.isNewline)
      let line = input[index..<(newline ?? input.endIndex)]
      index = newline.map { input.index(after: $0) } ?? input.endIndex
      let trimmed = line.drop { $0 == " " || $0 == "\t" }
      let stripped = trimmed.trimmingCharacters(in: .whitespaces)
      if let open = fence {
        current.append(line)
        if let close = fencePrefix(trimmed), close.0 == open.char, close.1 >= open.count,
          trimmed.dropFirst(close.1).allSatisfy({ $0 == " " || $0 == "\t" })
        {
          fence = nil
          flush()
        }
        continue
      }
      if let closeToken = mathFence {
        current.append(line)
        if stripped == closeToken || stripped.hasSuffix(closeToken) {
          mathFence = nil
          flush()
        }
        continue
      }
      if stripped.isEmpty {
        flush()
        continue
      }
      if let open = fencePrefix(trimmed) {
        flush()
        fence = open
        current.append(line)
        continue
      }
      if stripped == "$$" || (stripped.hasPrefix("$$") && !stripped.dropFirst(2).contains("$$")) {
        flush()
        mathFence = "$$"
        current.append(line)
        continue
      }
      if stripped == "\\[" || (stripped.hasPrefix("\\[") && !stripped.contains("\\]")) {
        flush()
        mathFence = "\\]"
        current.append(line)
        continue
      }
      if (stripped.hasPrefix("$$") && stripped.hasSuffix("$$") && stripped.count > 4)
        || (stripped.hasPrefix("\\[") && stripped.hasSuffix("\\]") && stripped.count > 4)
      {
        flush()
        result.append(line.trimmingCharacters(in: .whitespacesAndNewlines))
        continue
      }
      if !current.isEmpty && (isHeading(trimmed) || isRule(trimmed)) {
        flush()
      }
      current.append(line)
      if isHeading(trimmed) || isRule(trimmed) {
        flush()
      }
    }
    flush()
    if let limit, result.count > limit { return Array(result.prefix(limit)) }
    return result
  }

  static func canCollapse(_ input: String) -> Bool {
    blocks(input, limit: 3).count >= 3
  }

  private static func weight(_ block: String) -> CGFloat {
    let lines = block.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    var units: CGFloat = 0.85
    for line in lines {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.hasPrefix("$$") || trimmed.hasPrefix("\\[") {
        units += 2.2
        continue
      }
      var chars: CGFloat = 0
      for scalar in trimmed.unicodeScalars {
        chars += scalar.isASCII ? 0.55 : 1.0
      }
      let visualLines = max(1, ceil(chars / 26))
      let scale: CGFloat = trimmed.hasPrefix("#") ? 1.4 : 1.0
      units += visualLines * scale
    }
    return units
  }

  static func make(
    text: String, longHeight: CGFloat, shortHeight: CGFloat, dividerHeight: CGFloat = 42
  ) -> CollapsedReply? {
    let parts = blocks(text)
    guard parts.count >= 3, longHeight > shortHeight + dividerHeight else { return nil }
    let weights = parts.map(weight)
    let totalWeight = weights.reduce(0, +)
    guard totalWeight > 0 else { return nil }
    let heights = weights.map { longHeight * ($0 / totalWeight) }

    // Start from the center block (always preserving at least first and last block)
    // and expand outward toward whichever remaining side is taller.
    let mid = parts.count / 2
    var left = max(1, min(parts.count - 2, mid))
    var right = left + 1
    var hiddenHeight = heights[left]
    var headHeight = heights[0..<left].reduce(0, +)
    var tailHeight = heights[right...].reduce(0, +)

    let target = max(shortHeight, 120)
    while left > 1 || right < parts.count - 1 {
      let current = headHeight + dividerHeight + tailHeight
      if current <= target { break }
      let pickLeft: Bool
      if left <= 1 {
        pickLeft = false
      } else if right >= parts.count - 1 {
        pickLeft = true
      } else {
        pickLeft = headHeight >= tailHeight
      }
      let nextIdx = pickLeft ? left - 1 : right
      let nextHeight = current - heights[nextIdx]
      // Stop if taking one more block makes the column noticeably further from target.
      if nextHeight < target && (target - nextHeight) > (current - target) {
        break
      }
      hiddenHeight += heights[nextIdx]
      if pickLeft {
        left -= 1
        headHeight -= heights[nextIdx]
      } else {
        right += 1
        tailHeight -= heights[nextIdx]
      }
    }
    guard hiddenHeight > 0, right > left else { return nil }
    return CollapsedReply(
      head: parts[0..<left].joined(separator: "\n\n"),
      tail: parts[right...].joined(separator: "\n\n"),
      hiddenCount: right - left
    )
  }
}

struct ResponseBody: View, Equatable {
  let text: String
  var sourceID: UUID? = nil
  var body: some View {
    let parts = ReplyMarkdown.cached(text)
    VStack(alignment: .leading, spacing: 14) {
      ForEach(parts.indices, id: \.self) { i in
        switch parts[i] {
        case let .markdown(markup, parser):
          StructuredText(markup, parser: parser).modifier(SelectionSync()).id(text)
        case let .display(raw, formula):
          Overflow { state in
            formula.template.frame(minWidth: state.containerWidth).accessibilityLabel(raw)
          }
          .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
      .textual.paragraphStyle(ReplyParagraph())
      .textual.headingStyle(ReplyHeading())
      .textual.blockQuoteStyle(.gitHub)
      .textual.codeBlockStyle(ReplyCodeBlock())
      .textual.tableCellStyle(ReplyCell())
      .textual.tableStyle(ReplyTable())
      .textual.textSelection(.enabled)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background { if let sourceID { ReplySource(id: sourceID) } }
      .contextMenu {
        Button("复制回答原文") {
          copyMessageText(text)
        }
      }
  }
}
