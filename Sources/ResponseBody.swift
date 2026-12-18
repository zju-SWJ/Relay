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
    #"(?ms)^ {0,3}(`{3,})[^`\n]*\n.*?(?:^ {0,3}\1`*[ \t]*$|\z)|^ {0,3}(~{3,})[^\n]*\n.*?(?:^ {0,3}\2~*[ \t]*$|\z)|(`+)[^`\n]*?\3|(?<!\\)(\$\$.+?\$\$|\$(?![\s$])(?:\\\$|[^\n$])+?(?<![\s，。、：；！？])\$(?![\d\\])|\\\(.+?\\\)|\\\[.+?\\\])"#)
  private static let strong = try! NSRegularExpression(pattern: #"(?<![\\*])\*\*(?!\s|\*)([^\n]*?\S)\*\*(?!\*)"#)
  private static let emptyCell = try! NSRegularExpression(pattern: #"(?<=\|)[ \t]*(?=\|)"#)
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
    let parts = ReplyMarkdown(input, cacheParsed: true).parts
    cache.setObject(CacheBox(parts), forKey: key)
    return parts
  }

  init(_ input: String, cacheParsed: Bool = false) {
    var parts = [Part]()
    let source = input as NSString
    var equations = [Unicode.Scalar: String]()
    var protected = [Unicode.Scalar: String]()
    var next = 0xF0000
    let used = Set(input.unicodeScalars.filter { $0.value >= next })
    let adjustBold = input.contains("**") && !input.contains("\u{200A}")
    func nextScalar() -> Unicode.Scalar? {
      while let scalar = Unicode.Scalar(next), used.contains(scalar) { next += 1 }
      guard let key = Unicode.Scalar(next) else { return nil }
      next += 1
      return key
    }
    func isStandaloneMath(range: NSRange) -> Bool {
      var i = range.location
      while i > 0 {
        let ch = source.character(at: i - 1)
        if ch == 10 { break }
        if ch != 32 && ch != 9 { return false }
        i -= 1
      }
      var j = NSMaxRange(range)
      while j < source.length {
        let ch = source.character(at: j)
        if ch == 10 { break }
        if ch != 32 && ch != 9 && ch != 13 { return false }
        j += 1
      }
      return true
    }
    func padEmptyTableCells(_ text: String) -> String {
      guard text.contains("|") else { return text }
      return text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
        let s = String(line)
        guard s.contains("|"), !s.hasPrefix("    "), !s.hasPrefix("\t") else { return s }
        return Self.emptyCell.stringByReplacingMatches(
          in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "\u{200B}")
      }.joined(separator: "\n")
    }
    var start = 0
    var result = ""
    func flush() {
      defer {
        equations = [:]
        protected = [:]
        result = ""
      }
      guard result.contains(where: { !$0.isWhitespace && !$0.isNewline }) else { return }
      // Run strong-span normalization across the full block with inline code/math
      // replaced by single-scalar placeholders so `**foo `code`**` never corrupts.
      var processed = adjustBold
        ? Self.strong.stringByReplacingMatches(
          in: result, range: NSRange(result.startIndex..., in: result),
          withTemplate: "\u{200A}**$1**\u{200A}")
        : result
      processed = padEmptyTableCells(processed)
      if !protected.isEmpty {
        var restored = String()
        restored.reserveCapacity(processed.utf8.count + protected.values.reduce(0) { $0 + $1.utf8.count })
        var chunkStart = processed.unicodeScalars.startIndex
        for idx in processed.unicodeScalars.indices {
          let scalar = processed.unicodeScalars[idx]
          guard let raw = protected[scalar] else { continue }
          if chunkStart < idx {
            restored.append(contentsOf: processed[chunkStart..<idx])
          }
          restored.append(raw)
          chunkStart = processed.unicodeScalars.index(after: idx)
        }
        if chunkStart < processed.unicodeScalars.endIndex {
          restored.append(contentsOf: processed[chunkStart...])
        }
        processed = restored
      }
      parts.append(.markdown(processed, Inline(equations: equations, adjustBold: adjustBold, cacheParsed: cacheParsed)))
    }
    for match in Self.tokens.matches(in: input, range: NSRange(location: 0, length: source.length)) {
      result += source.substring(with: NSRange(location: start, length: match.range.location - start))
      let raw = source.substring(with: match.range)
      start = NSMaxRange(match.range)
      if match.range(at: 4).location == NSNotFound {
        if let key = nextScalar() {
          protected[key] = raw
          result.unicodeScalars.append(key)
        } else {
          result += raw
        }
        continue
      }
      guard let key = nextScalar() else { result += raw; continue }
      let standalone = Formula.isDisplay(raw) && isStandaloneMath(range: match.range)
      if standalone, let formula = Formula.render(raw, size: 19) {
        flush()
        parts.append(.display(raw, formula))
      } else {
        equations[key] = raw
        result.unicodeScalars.append(key)
      }
    }
    result += source.substring(from: start)
    flush()
    self.parts = parts
  }

  struct Inline: MarkupParser {
    private final class ParsedCache: @unchecked Sendable {
      var input: String?
      var value: AttributedString?
      nonisolated init() {}
    }
    let equations: [Unicode.Scalar: String]
    let adjustBold: Bool
    private let parsedCache: ParsedCache?

    nonisolated init(equations: [Unicode.Scalar: String], adjustBold: Bool, cacheParsed: Bool = false) {
      self.equations = equations
      self.adjustBold = adjustBold
      self.parsedCache = cacheParsed ? ParsedCache() : nil
    }

    func attributedString(for input: String) -> AttributedString {
      if let box = parsedCache, box.input == input, let cached = box.value {
        return cached
      }
      let parser = AttributedStringMarkdownParser.markdown()
      var parsed = (try? parser.attributedString(for: input)) ?? AttributedString(input)
      // Relay previews local attachments separately. Do not load remote images.
      parsed.imageURL = nil
      let stripZWSP = input.contains("\u{200B}")
      let result: AttributedString
      if !adjustBold && !stripZWSP && equations.isEmpty {
        result = parsed
      } else {
        func isCode(_ attrs: AttributeContainer) -> Bool {
          attrs.inlinePresentationIntent?.contains(.code) == true ||
            attrs.presentationIntent?.components.contains {
              if case .codeBlock = $0.kind { return true }
              return false
            } == true
        }
        // Keep the source indices valid while replacing attachments.
        var output = AttributedString()
        var start = parsed.startIndex
        for i in parsed.unicodeScalars.indices {
          let scalar = parsed.unicodeScalars[i]
          guard equations[scalar] != nil || (adjustBold && scalar == "\u{200A}")
            || (stripZWSP && scalar == "\u{200B}")
          else { continue }
          let nextIdx = parsed.unicodeScalars.index(after: i)
          if scalar == "\u{200B}" {
            guard isCode(parsed[i..<nextIdx].runs.first!.attributes) else { continue }
            output.append(AttributedString(parsed[start..<i]))
            start = nextIdx
            continue
          }
          output.append(AttributedString(parsed[start..<i]))
          start = nextIdx
          guard let item = equations[scalar] else { continue }
          var attributes = parsed[i..<start].runs.first!.attributes
          if !isCode(attributes), let math = Equation(item) {
            attributes.textual.attachment = AnyAttachment(math)
            output.append(AttributedString("\u{FFFC}", attributes: attributes))
          } else {
            output.append(AttributedString(item, attributes: attributes))
          }
        }
        output.append(AttributedString(parsed[start...]))
        result = output
      }
      if let box = parsedCache {
        box.input = input
        box.value = result
      }
      return result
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
  @State private var contentWidth: CGFloat?

  private var overflows: Bool {
    guard let width, let contentWidth else { return false }
    return contentWidth > width + 1
  }

  private func grid(_ configuration: Configuration) -> some View {
    ReplyTableLayout(width: width) {
      configuration.label
        .padding(.bottom, 1)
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
    .fixedSize(horizontal: false, vertical: true)
    .onGeometryChange(for: CGFloat.self, of: \.size.width) { _, newWidth in
      if contentWidth == nil || abs((contentWidth ?? 0) - newWidth) > 0.5 {
        contentWidth = newWidth
      }
    }
  }

  func makeBody(configuration: Configuration) -> some View {
    // Keep fitting tables directly inside the surrounding selection surface with zero
    // nested scroll view. Only overflowing wide tables use Textual's Overflow so
    // NSTextInteractionView yields horizontal scrolling and scrollbar dragging to them.
    Group {
      if overflows {
        Overflow { _ in
          grid(configuration)
        }
      } else {
        grid(configuration)
          .frame(maxWidth: .infinity, alignment: .center)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .onGeometryChange(for: CGFloat.self, of: \.size.width) { _, new in
      if new > 0, abs((width ?? 0) - new) > 0.5 { width = new }
    }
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
    static let registry = NSHashTable<Marker>.weakObjects()
    var sourceID: UUID?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if window != nil { Marker.registry.add(self) }
      else { Marker.registry.remove(self) }
    }
    deinit { Marker.registry.remove(self) }
  }

  func makeNSView(context: Context) -> Marker { Marker() }
  func updateNSView(_ view: Marker, context: Context) { view.sourceID = id }

  static func find(in root: NSView, at location: NSPoint) -> UUID? {
    for marker in Marker.registry.allObjects {
      guard marker.isDescendant(of: root),
        !marker.isHiddenOrHasHiddenAncestor,
        marker.bounds.contains(marker.convert(location, from: nil))
      else { continue }
      return marker.sourceID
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

enum StreamingMarkdown {
  struct Parts: Equatable {
    let stable: [String]
    let tail: String
    let openFence: Bool
  }

  private static func isHeading(_ trimmed: Substring) -> Bool {
    let hashes = trimmed.prefix { $0 == "#" }.count
    guard (1...6).contains(hashes) else { return false }
    let rest = trimmed.dropFirst(hashes)
    return rest.first == " " || rest.first == "\t"
  }

  static func hasTable(_ text: String) -> Bool {
    text.contains("|") && text.contains("---")
  }

  // Incremental splitter keeps committed blocks across 10 Hz streaming ticks,
  // scanning only the uncommitted suffix instead of O(L²) rescanning from index 0.
  final class Incremental {
    private var source = ""
    private var committedUTF8 = 0
    private var committed: [String] = []

    func split(_ input: String) -> Parts {
      var nextInput = input
      let reusablePrefix: Bool
      if committedUTF8 == 0 {
        reusablePrefix = true
      } else {
        reusablePrefix = source.withUTF8 { old in
          nextInput.withUTF8 { new in
            old.count >= committedUTF8 && new.count >= committedUTF8
              && memcmp(old.baseAddress!, new.baseAddress!, committedUTF8) == 0
          }
        }
      }
      if !reusablePrefix {
        committedUTF8 = 0
        committed.removeAll(keepingCapacity: true)
      }
      let startIdx = input.utf8.index(input.utf8.startIndex, offsetBy: committedUTF8)
      let suffix = String(input[startIdx...])
      let (parts, consumed) = StreamingMarkdown.splitWithCursor(suffix)
      if consumed > 0 {
        committed.append(contentsOf: parts.stable)
        committedUTF8 += consumed
      }
      source = input
      return Parts(stable: committed, tail: parts.tail, openFence: parts.openFence)
    }
  }

  // Commit completed Markdown/math/code blocks as soon as their delimiter closes so
  // streaming previews render formulas and rich text live without re-parsing earlier blocks.
  static func split(_ input: String) -> Parts {
    splitWithCursor(input).0
  }

  private static func splitWithCursor(_ input: String) -> (Parts, Int) {
    var stable = [String]()
    var current = [Substring]()
    var fence: (char: Character, count: Int)? = nil
    var mathFence: String? = nil
    var lastCommittedIndex = input.startIndex

    func flushStable(upTo cursor: String.Index) {
      lastCommittedIndex = cursor
      guard !current.isEmpty else { return }
      let text = current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
      if !text.isEmpty { stable.append(text) }
      current.removeAll(keepingCapacity: true)
    }
    func fencePrefix(_ trimmed: Substring, opening: Bool) -> (Character, Int)? {
      guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
      let count = trimmed.prefix { $0 == first }.count
      guard count >= 3 else { return nil }
      if opening && first == "`" && trimmed.dropFirst(count).contains("`") { return nil }
      return (first, count)
    }

    var index = input.startIndex
    while index < input.endIndex {
      let lineStart = index
      let newline = input[index...].firstIndex(where: \.isNewline)
      let hasNewline = newline != nil
      let line = input[index..<(newline ?? input.endIndex)]
      index = newline.map { input.index(after: $0) } ?? input.endIndex
      let trimmed = line.drop { $0 == " " || $0 == "\t" }
      let stripped = trimmed.trimmingCharacters(in: .whitespaces)

      if let open = fence {
        current.append(line)
        if hasNewline, let close = fencePrefix(trimmed, opening: false), close.0 == open.char,
          close.1 >= open.count,
          trimmed.dropFirst(close.1).allSatisfy({ $0 == " " || $0 == "\t" })
        {
          fence = nil
          flushStable(upTo: index)
        }
        continue
      }
      if let closeToken = mathFence {
        current.append(line)
        if stripped.contains(closeToken) {
          mathFence = nil
          flushStable(upTo: index)
        }
        continue
      }
      if stripped.isEmpty {
        flushStable(upTo: index)
        continue
      }
      if let open = fencePrefix(trimmed, opening: true) {
        flushStable(upTo: lineStart)
        fence = open
        current.append(line)
        continue
      }
      let openMath: String? =
        (stripped.hasPrefix("$$") && !stripped.dropFirst(2).contains("$$")) ? "$$"
        : (stripped.hasPrefix("\\[") && !stripped.contains("\\]")) ? "\\]" : nil
      if let openMath {
        flushStable(upTo: lineStart)
        mathFence = openMath
        current.append(line)
        continue
      }
      if (stripped.hasPrefix("$$") && stripped.hasSuffix("$$") && stripped.count > 4)
        || (stripped.hasPrefix("\\[") && stripped.hasSuffix("\\]") && stripped.count > 4)
      {
        flushStable(upTo: lineStart)
        if hasNewline {
          stable.append(line.trimmingCharacters(in: .whitespacesAndNewlines))
          lastCommittedIndex = index
        } else {
          current.append(line)
        }
        continue
      }
      if isHeading(trimmed) {
        flushStable(upTo: lineStart)
        current.append(line)
        if hasNewline { flushStable(upTo: index) }
        continue
      }
      current.append(line)
    }
    let tail = current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    let consumed = input.utf8.distance(from: input.utf8.startIndex, to: lastCommittedIndex)
    return (Parts(stable: stable, tail: tail, openFence: fence != nil || mathFence != nil), consumed)
  }
}

private struct ReplyTextSelection: ViewModifier {
  let enabled: Bool
  func body(content: Content) -> some View {
    if enabled {
      content.textual.textSelection(.enabled)
    } else {
      content.textual.textSelection(.disabled)
    }
  }
}

struct ResponseBody: View, Equatable {
  let text: String
  var sourceID: UUID? = nil
  var streaming = false
  var cache = true

  var body: some View {
    let parts = cache ? ReplyMarkdown.cached(text) : ReplyMarkdown(text).parts
    VStack(alignment: .leading, spacing: 14) {
      ForEach(parts.indices, id: \.self) { i in
        switch parts[i] {
        case let .markdown(markup, parser):
          if streaming {
            if parser.equations.isEmpty {
              StructuredText(markup, parser: parser)
            } else {
              StructuredText(markup, parser: parser).id(parser.equations)
            }
          } else if let sourceID {
            StructuredText(markup, parser: parser).modifier(SelectionSync()).id(sourceID)
          } else {
            StructuredText(markup, parser: parser).modifier(SelectionSync()).id(text)
          }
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
      .modifier(ReplyTextSelection(enabled: !streaming))
      .frame(maxWidth: .infinity, alignment: .leading)
      .background { if let sourceID { ReplySource(id: sourceID) } }
      .contextMenu {
        Button("复制回答原文") {
          copyMessageText(text)
        }
      }
  }
}
