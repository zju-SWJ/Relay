import AppKit
import UniformTypeIdentifiers
import SwiftUI

private let conversationInset: CGFloat = 40

func questionWidth(in viewport: CGFloat) -> CGFloat {
  let available = max(0, viewport - 2 * conversationInset)
  return min(640, 0.7 * available)
}

enum DraftQuoteLayout {
  static let spacing: CGFloat = 8

  static func cardWidth(in width: CGFloat, count: Int) -> CGFloat {
    guard count > 0 else { return 0 }
    // Fit whole cards so the previous card's remove button never sits alone at the edge.
    let minimum: CGFloat = 160
    let capacity = floor((width + spacing) / (minimum + spacing))
    let visible = min(CGFloat(count), max(1, capacity))
    return max(minimum, (width - (visible - 1) * spacing) / visible)
  }
}

private extension View {
  func conversationWidth() -> some View {
    frame(maxWidth: .infinity).padding(.horizontal, conversationInset)
  }
}

// Match controls outside the scrollable content to the transcript's usable width.
private struct TranscriptScrollerInset: ViewModifier {
  var coversTranscript = false
  @State private var style = NSScroller.preferredScrollerStyle

  func body(content: Content) -> some View {
    let width = NSScroller.scrollerWidth(for: .regular, scrollerStyle: style)
    content
      .background {
        if coversTranscript {
          // Leave room for the transient thumb even when the system hides the track.
          Color(nsColor: .textBackgroundColor).padding(.trailing, style == .overlay ? width : 0)
        }
      }
      .padding(.trailing, style == .legacy ? width : 0)
      .onReceive(NotificationCenter.default.publisher(for: NSScroller.preferredScrollerStyleDidChangeNotification)) { _ in
        style = NSScroller.preferredScrollerStyle
      }
  }
}

struct Face: View {
  let model: Participant
  var size: CGFloat = 21
  private static let icons: [Participant: NSImage] = {
    var icons = [Participant: NSImage]()
    for model in Participant.allCases {
      let name = model == .gpt ? "openai" : "gemini-color"
      if let url = Bundle.main.url(forResource: name, withExtension: "png"),
        let image = NSImage(contentsOf: url)
      {
        image.isTemplate = model == .gpt
        icons[model] = image
      }
    }
    return icons
  }()
  var body: some View {
    Group {
      if let icon = Self.icons[model] {
        Image(nsImage: icon).resizable().renderingMode(model == .gpt ? .template : .original)
          .interpolation(.high)
      } else {
        Image(systemName: model == .gpt ? "circle.hexagongrid.fill" : "sparkle").resizable()
      }
    }.frame(width: size, height: size).accessibilityHidden(true)
  }
}

private struct ReceiptButton: View {
  let receipt: Receipt
  let supplement: Bool
  let room: Room
  @State private var showing = false
  private var name: String { receipt.target.rawValue }
  private var title: String {
    let subject = supplement ? "最新补充" : "这条回答"
    if receipt.confirmed { return "\(name) 已收到\(subject)" }
    if receipt.inFlight { return "已随本轮发给 \(name)，等待回复" }
    if receipt.questionID != nil { return "等待 \(name) 确认收到\(subject)" }
    if !room.discussion.sharing { return "共享已关闭，\(subject)尚未发给 \(name)" }
    return "下次问 \(name) 时会附上\(subject)"
  }
  var body: some View {
    Button {
      showing.toggle()
    } label: {
      Canvas { context, size in
        let gray = Color.secondary.opacity(0.65).resolve(in: context.environment).cgColor
        context.withCGContext { cg in
          cg.translateBy(x: size.width / 2, y: size.height / 2)
          let scale = size.height / 48
          cg.scaleBy(x: scale, y: scale)
          RelayMark.draw(in: cg, progress: 0, tint: receipt.delivered ? nil : gray,
            single: receipt.target == .gpt ? .left : .right)
        }
      }.frame(width: 16, height: 17)
        .frame(width: 38, height: 26, alignment: .trailing).padding(.trailing, 3)
        .contentShape(Rectangle())
    }.buttonStyle(.plain)
      .accessibilityLabel(title)
      .help(title)
      .accessibilityHint("查看同步详情")
      .popover(isPresented: $showing, arrowEdge: .bottom) {
        VStack(alignment: .leading, spacing: 10) {
          Text(title).font(.headline)
          if let id = receipt.questionID,
            let item = room.discussion.lines.first(where: { $0.id == id })
          {
            Divider()
            Text(receipt.confirmed ? "随这次提问送达" : (receipt.inFlight ? "随本次提问发出" : "本次提问"))
              .font(.caption).foregroundStyle(.secondary)
            Text(verbatim: item.text).lineLimit(6).textSelection(.enabled)
          }
        }.frame(width: 270, alignment: .leading).padding(16)
      }
  }
}

private let composerButtonSize: CGFloat = 34
private let composerHeaderHeight: CGFloat = 36

private struct ComposerButtonStyle: ButtonStyle {
  var size: CGFloat = composerButtonSize
  @State private var hovering = false
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .frame(width: size, height: size)
      .background(Color.primary.opacity(configuration.isPressed ? 0.10 : (hovering ? 0.055 : 0)), in: Circle())
      .contentShape(Circle())
      .onHover { hovering = $0 }
  }
}

struct ReplyHeader<Trailing: View>: View {
  let model: Participant
  let setting: String?
  var regarding: String?
  @ViewBuilder let trailing: Trailing

  init(
    model: Participant, setting: String?, regarding: String? = nil,
    @ViewBuilder trailing: () -> Trailing
  ) {
    self.model = model
    self.setting = setting
    self.regarding = regarding
    self.trailing = trailing()
  }

  var body: some View {
    HStack(spacing: 9) {
      Face(model: model)
      Text(model.rawValue).font(.system(size: 15, weight: .semibold))
      if let setting {
        Text(setting).font(.system(size: 13)).foregroundStyle(.secondary)
          .lineLimit(1).help("本轮读取到的模型配置 · " + setting)
      }
      if let regarding {
        Image(systemName: "arrowshape.turn.up.left").font(.caption).foregroundStyle(.secondary)
        Text(regarding).lineLimit(1).font(.callout).foregroundStyle(.secondary).help(regarding)
      }
      Spacer(minLength: 0)
      trailing
    }
  }
}

extension ReplyHeader where Trailing == EmptyView {
  init(model: Participant, setting: String?, regarding: String? = nil) {
    self.init(model: model, setting: setting, regarding: regarding) { EmptyView() }
  }
}

// Observe only the pending answer. Full Markdown and formula layout runs once on completion.
struct StreamingBody: View {
  let slot: Pending
  @State private var width: CGFloat = 0
  var body: some View {
    let text = slot.preview
    if !text.isEmpty {
      let parts = StreamingMarkdown.split(text)
      VStack(alignment: .leading, spacing: 14) {
        ForEach(parts.stable.indices, id: \.self) { i in
          ResponseBody(text: parts.stable[i], streaming: true).equatable()
        }
        if !parts.tail.isEmpty {
          if parts.openFence || parts.tail.count >= 1500 {
            StreamingText(text: parts.tail, width: width)
              .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
          } else {
            ResponseBody(text: parts.tail, streaming: true, cache: false).equatable()
          }
        }
      }
      .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
      .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
  }
}

// Compare bytes, not canonically equivalent characters. A model may replace the
// draft, or append a combining mark to the last character of the previous chunk.
func streamingSuffix(_ text: String, after previous: String) -> String? {
  var old = previous
  var new = text
  guard !old.isEmpty else { return new }
  return old.withUTF8 { prefix in
    new.withUTF8 { bytes in
      guard bytes.count >= prefix.count,
        memcmp(bytes.baseAddress!, prefix.baseAddress!, prefix.count) == 0 else { return nil }
      return String(decoding: bytes.dropFirst(prefix.count), as: UTF8.self)
    }
  }
}

// Reuse TextKit's layout for preceding paragraphs while the answer grows.
private struct StreamingText: NSViewRepresentable {
  let text: String
  let width: CGFloat
  final class Coordinator {
    var previous = ""
    var measuredHeight: CGFloat?
    let attributes: [NSAttributedString.Key: Any] = {
      let style = NSMutableParagraphStyle()
      style.lineSpacing = 4
      return [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.labelColor,
              .paragraphStyle: style]
    }()
  }
  func makeCoordinator() -> Coordinator { Coordinator() }
  func makeNSView(context: Context) -> NSTextView {
    let view = NSTextView(usingTextLayoutManager: false)
    view.isEditable = false
    view.isSelectable = true
    view.drawsBackground = false
    view.isVerticallyResizable = false
    view.isHorizontallyResizable = false
    view.textContainerInset = .zero
    view.textContainer?.lineFragmentPadding = 0
    view.textContainer?.widthTracksTextView = false
    view.textContainer?.heightTracksTextView = false
    return view
  }
  func updateNSView(_ view: NSTextView, context: Context) {
    let state = context.coordinator
    guard let storage = view.textStorage else { return }
    if let suffix = streamingSuffix(text, after: state.previous) {
      guard !suffix.isEmpty else { return }
      storage.append(NSAttributedString(string: suffix, attributes: state.attributes))
    } else {
      storage.setAttributedString(NSAttributedString(string: text, attributes: state.attributes))
    }
    state.previous = text
    state.measuredHeight = nil
    view.invalidateIntrinsicContentSize()
  }
  func sizeThatFits(_ proposal: ProposedViewSize, nsView view: NSTextView, context: Context) -> CGSize? {
    guard let container = view.textContainer, let layout = view.layoutManager else { return nil }
    // SwiftUI probes several widths (including zero) for every HStack layout.
    // Typeset only for the measured column, never the probes.
    let offered = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? max(width, 1)
    guard width > 0 else { return CGSize(width: offered, height: 22) }
    if container.containerSize.width == width, let height = context.coordinator.measuredHeight {
      return CGSize(width: offered, height: height)
    }
    if container.containerSize.width != width {
      container.containerSize = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
    }
    layout.ensureLayout(for: container)
    let height = ceil(layout.usedRect(for: container).height)
    context.coordinator.measuredHeight = height
    return CGSize(width: offered, height: height)
  }
}

private let messageGap: CGFloat = 34
private let replyBorderInset: CGFloat = 11

@Observable final class MessageHoverState {
  var hovered = false
}

extension EnvironmentValues {
  @Entry var messageHover: MessageHoverState? = nil
}

private struct MessageHover: ViewModifier {
  @State private var state = MessageHoverState()

  func body(content: Content) -> some View {
    content.environment(\.messageHover, state)
      .contentShape(Rectangle())
      .onHover { state.hovered = $0 }
  }
}

extension DiscussionLine {
  var questionMode: String? {
    sharingAtSend.map { $0 ? "共享" : "隔离" }
  }
}

private struct MessageTime: View {
  let date: Date?
  var body: some View {
    if let date {
      Text(date, format: .verbatim(
        "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)",
        timeZone: .current, calendar: .current))
        .monospacedDigit()
        .help(date.formatted(date: .complete, time: .standard))
    }
  }
}

private struct IsolatedBadge: View {
  @Environment(\.colorScheme) private var scheme
  var body: some View {
    Label("隔离", systemImage: "eye.slash")
      .font(.system(size: 11, weight: .medium))
      .foregroundStyle(Color.orange.opacity(scheme == .dark ? 0.92 : 0.85))
      .padding(.horizontal, 7).padding(.vertical, 2)
      .background(Color.orange.opacity(scheme == .dark ? 0.14 : 0.09), in: Capsule())
      .help("该轮以隔离模式发送，未附带双方记录")
  }
}

private struct MessageActions: View {
  let line: DiscussionLine
  var separate = false
  var hideMode = false
  @Environment(\.messageHover) private var hover
  @State private var copied = false
  private var hovered: Bool { hover?.hovered ?? false }

  var body: some View {
    HStack(spacing: 7) {
      if separate { Text("隔离").help("发送时未附带群聊记录") }
      if line.speaker == "我" {
        if !hideMode, let mode = line.questionMode { Text(verbatim: mode) }
        MessageTime(date: line.addedAt)
      }
      if !line.text.isEmpty || !line.quotes.isEmpty {
        Button {
          copied = copyMessageText(line.includingQuote)
        } label: {
          Image(systemName: copied ? "checkmark" : "square.on.square")
            .frame(width: 24, height: 24).contentShape(Rectangle())
        }.buttonStyle(.plain).help("复制原文").accessibilityLabel("复制原文")
          .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.2))
            copied = false
          }
      }
      if line.speaker != "我" { MessageTime(date: line.addedAt) }
    }
    .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
    .opacity(hovered ? 1 : 0).allowsHitTesting(hovered).accessibilityHidden(!hovered)
  }
}

private struct QuoteCard: View {
  let quote: ReplyQuote
  let jump: () -> Void
  var remove: (() -> Void)? = nil
  var compact = false

  var body: some View {
    HStack(spacing: 10) {
      Button(action: jump) {
        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 5) {
            Face(model: quote.author, size: 14)
            Text(quote.author.rawValue).font(.system(size: 12, weight: .semibold))
            Image(systemName: "arrow.up.left").font(.system(size: 10)).foregroundStyle(.secondary)
          }
          Text(verbatim: String(quote.text.prefix(240))).font(.system(size: 13)).foregroundStyle(.primary.opacity(0.75))
            .lineLimit(compact ? 1 : 2).fixedSize(horizontal: false, vertical: true)
        }.padding(.leading, 10)
          .frame(maxWidth: .infinity, alignment: .leading)
          .overlay(alignment: .leading) {
            Capsule().fill(quote.author == .gpt ? Color.blue : Color.purple).frame(width: 3)
          }.contentShape(Rectangle())
      }.buttonStyle(.plain).help("回到原回答")
      if let remove {
        Button(action: remove) {
          Image(systemName: "xmark").font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary).frame(width: 24, height: 24).contentShape(Rectangle())
        }.buttonStyle(.plain).help("移除引用").accessibilityLabel("移除引用")
      }
    }.padding(.horizontal, 10).padding(.vertical, 8)
      .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
  }
}

// Let quotes fill the bubble without making a short question fill the whole column.
private struct BubbleWidth: Layout {
  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let content = subviews.first else { return .zero }
    let ideal = content.sizeThatFits(.unspecified)
    guard let width = proposal.width, width < ideal.width else { return ideal }
    return content.sizeThatFits(ProposedViewSize(width: width, height: nil))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
  }
}

enum QuestionCollapse {
  static let threshold: CGFloat = 280
  static let previewHeight: CGFloat = 200
  static func shouldFold(_ height: CGFloat) -> Bool { height > threshold }
  static func likelyLong(_ text: String) -> Bool {
    text.count > 260 || text.lazy.filter { $0 == "\n" }.count >= 8
  }
}

private struct FoldFadeMask: ViewModifier {
  let active: Bool
  func body(content: Content) -> some View {
    if active {
      content.mask {
        VStack(spacing: 0) {
          Color.black
          LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
            .frame(height: 44)
        }
      }
    } else {
      content
    }
  }
}

private struct QuestionRow: View {
  let room: Room
  let line: DiscussionLine
  let unconfirmed: Bool
  @Environment(\.colorScheme) private var scheme
  @State private var expanded = false
  @State private var fullHeight: CGFloat = 0

  private var foldable: Bool {
    fullHeight > 0 ? QuestionCollapse.shouldFold(fullHeight) : QuestionCollapse.likelyLong(line.text)
  }
  private var folded: Bool { foldable && !expanded }

  private var questionText: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(verbatim: line.text).textSelection(.enabled).lineSpacing(4)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullHeight = $0 }
        .frame(maxHeight: folded ? QuestionCollapse.previewHeight : nil, alignment: .top)
        .clipped()
        .contentShape(Rectangle())
        .modifier(FoldFadeMask(active: folded))
      if foldable {
        Button {
          expanded.toggle()
        } label: {
          HStack(spacing: 4) {
            Text(expanded ? "收起" : "展开全部")
            Image(systemName: expanded ? "chevron.up" : "chevron.down")
              .font(.system(size: 10, weight: .semibold))
          }
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(Color.accentColor)
          .frame(maxWidth: .infinity)
          .padding(.top, folded ? 4 : 8)
          .padding(.bottom, 2)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(expanded ? "收起长消息" : "展开全部消息")
      }
    }
  }
  var body: some View {
    VStack(alignment: .trailing, spacing: 4) {
      if let files = line.files, !files.isEmpty {
        AttachmentStrip(files: files)
      }
      if !line.text.isEmpty || !line.quotes.isEmpty {
        Group {
          if line.quotes.isEmpty {
            questionText
          } else {
            BubbleWidth {
              VStack(alignment: .leading, spacing: 8) {
                ForEach(line.quotes, id: \.self) { quote in
                  QuoteCard(quote: quote, jump: { room.searchJump = quote.sourceID })
                }
                if !line.text.isEmpty { questionText }
              }
            }
          }
        }.padding(.horizontal, 15).padding(.vertical, 11)
          .background(Color.blue.opacity(scheme == .dark ? 0.23 : 0.10), in: RoundedRectangle(cornerRadius: 18))
          .overlay {
            if room.searchMatch == line.id {
              RoundedRectangle(cornerRadius: 18).strokeBorder(Color.accentColor, lineWidth: 1.5)
                .allowsHitTesting(false)
            }
          }
      }
      if unconfirmed {
        Text("送达未确认 · 暂不共享").font(.caption).foregroundStyle(.secondary)
      }
    }
    // Put the actions inside the existing gap so moving onto Copy keeps the row hovered.
    .frame(minWidth: line.sharingAtSend == false ? 154 : (line.sharingAtSend == nil ? 84 : 128), alignment: .trailing)
    .padding(.bottom, messageGap)
    .overlay(alignment: .bottomTrailing) {
      HStack(spacing: 8) {
        MessageActions(line: line, hideMode: line.sharingAtSend == false)
        if line.sharingAtSend == false { IsolatedBadge() }
      }.frame(height: messageGap)
    }
    .modifier(MessageHover())
    .padding(.bottom, replyBorderInset)
    .accessibilityHint(Text(verbatim: line.questionMode ?? ""))
    .containerRelativeFrame(.horizontal, alignment: .trailing) { width, _ in questionWidth(in: width) }
    .frame(maxWidth: .infinity, alignment: .trailing)
    .onChange(of: room.searchMatch == line.id, initial: true) { _, matched in
      if matched { expanded = true }
    }
  }
}

private struct AnswerRow: View {
  let line: DiscussionLine

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let model = Participant(rawValue: line.speaker) {
        ReplyHeader(model: model, setting: line.setting, regarding: line.regarding)
      }
      if !line.text.isEmpty {
        ResponseBody(text: line.text, sourceID: line.id).equatable()
      }
      if let files = line.files, !files.isEmpty { AttachmentStrip(files: files, reply: true) }
    }.frame(maxWidth: .infinity, alignment: .leading)
  }
}

// Only the view groups by question. History and receipts keep their arrival order.
struct ReadingPosition: Equatable {
  let row: ResponseGroup.ID
  let offset: CGFloat
}

struct ResponseGroup: Identifiable {
  enum ID: Hashable {
    case message(UUID), replies(UUID)
  }
  let id: ID
  var separate = false
  var firstReply: Participant?
  var first: DiscussionLine?
  var second: DiscussionLine?
  var additions = [Participant: [DiscussionLine]]()
  var waiting = [Participant: Pending]()
  func answer(_ model: Participant) -> DiscussionLine? {
    if first?.speaker == model.rawValue { return first }
    return second?.speaker == model.rawValue ? second : nil
  }
  func contains(_ lineID: UUID) -> Bool {
    first?.id == lineID || second?.id == lineID
      || additions.values.joined().contains { $0.id == lineID }
  }

  var models: [Participant] {
    let active = Participant.allCases.filter { answer($0) != nil || waiting[$0] != nil }
    guard active.count == 2 else { return active }
    if let lead = firstReply ?? first.flatMap({ Participant(rawValue: $0.speaker) }) {
      return [lead, lead.peer]
    }
    return active
  }

  static func adjacentQuestion(_ rows: [Self], from row: ID?, forward: Bool) -> UUID? {
    guard !forward || row != nil else { return nil }
    let anchor = row.flatMap { id in rows.firstIndex { $0.id == id } } ?? rows.count
    var index = anchor + (forward ? 1 : -1)
    while rows.indices.contains(index) {
      if case .message(let id) = rows[index].id, let line = rows[index].first,
        line.speaker == "我", line.regarding == nil, line.choiceFor == nil { return id }
      index += forward ? 1 : -1
    }
    return nil
  }

  // Bound the initial render by both row count and text volume. Keep a question
  // with its answers even when a single response exceeds the page budget.
  static func pageStart(_ rows: [Self], before end: Int) -> Int {
    var i = end
    var bytes = 0
    while i > 0 && end - i < 24 && bytes < 12_000 {
      i -= 1
      bytes += rows[i].textBytes
    }
    if i < end, case let .replies(id) = rows[i].id {
      while i > 0 && rows[i].id != .message(id) { i -= 1 }
    }
    return i
  }

  // Searching near the beginning must not render the entire remaining archive.
  static func pageEnd(_ rows: [Self], from start: Int) -> Int {
    var end = start
    var bytes = 0
    while end < rows.count && end - start < 24 && bytes < 12_000 {
      bytes += rows[end].textBytes
      end += 1
    }
    if end < rows.count, case .replies = rows[end].id { end += 1 }
    return end
  }

  private var textBytes: Int {
    (first?.text.utf8.count ?? 0) + (second?.text.utf8.count ?? 0)
      + additions.values.joined().reduce(0) { $0 + $1.text.utf8.count }
  }

  static func make(_ lines: [DiscussionLine], pending: [Participant: Pending] = [:]) -> [Self] {
    var replies = [UUID: Self]()
    let questions = Set(lines.lazy.filter { $0.speaker == "我" }.map(\.id))
    var timeline = [DiscussionLine]()
    for line in lines {
      guard let id = line.questionID, questions.contains(id) else {
        timeline.append(line)
        continue
      }
      if let anchor = line.followUpTo, let model = Participant(rawValue: line.speaker),
        replies[id]?.answer(model)?.id == anchor {
        replies[id]?.additions[model, default: []].append(line)
      } else if replies[id] == nil {
        replies[id] = Self(id: .replies(id), first: line)
      } else {
        replies[id]?.second = line
      }
    }
    for (model, slot) in pending {
      let id = slot.question.line.id
      if replies[id]?.answer(model) == nil || slot.question.followUpTo != nil {
        replies[id, default: Self(id: .replies(id))].waiting[model] = slot
      }
    }

    var rows = [Self]()
    var i = 0
    while i < timeline.count {
      let line = timeline[i]
      rows.append(Self(id: .message(line.id), first: line))
      i += 1
      guard var group = replies[line.id] else { continue }
      // Only a clarification and the user's choice belong before the answer.
      // A later import from a paired client must stay after it.
      while i + 1 < timeline.count, timeline[i].speaker != "我",
        timeline[i + 1].speaker == "我", timeline[i + 1].regarding == timeline[i].text
      {
        for item in timeline[i...i + 1] { rows.append(Self(id: .message(item.id), first: item)) }
        i += 2
      }
      group.separate = line.sharingAtSend == false
      group.firstReply = line.firstReply
      rows.append(group)
    }
    return rows
  }
}

private struct ReplySurface: ViewModifier {
  let model: Participant?
  let receipt: Receipt?
  @Environment(\.colorScheme) private var scheme

  private var fill: Color {
    switch model {
    case .gpt:
      Color.primary.opacity(scheme == .dark ? 0.048 : 0.030)
    case .gemini:
      Color(red: 0.44, green: 0.39, blue: 0.98).opacity(scheme == .dark ? 0.095 : 0.046)
    case nil:
      .clear
    }
  }

  private var border: Color {
    guard let receipt else { return .clear }
    switch model {
    case .gemini:
      return Color(red: 0.44, green: 0.39, blue: 0.98).opacity(receipt.delivered ? 0.16 : 0.32)
    default:
      return Color.primary.opacity(receipt.delivered ? 0.105 : 0.24)
    }
  }

  func body(content: Content) -> some View {
    content
      .background {
        if model != nil {
          RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(fill)
            .padding(.horizontal, -16).padding(.vertical, -replyBorderInset)
            .accessibilityHidden(true).allowsHitTesting(false)
        }
      }
      .overlay {
        if let receipt {
          RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(border,
              style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: receipt.delivered ? [] : [4, 4]))
            .padding(.horizontal, -16).padding(.vertical, -replyBorderInset)
            .accessibilityHidden(true).allowsHitTesting(false)
        }
      }
  }
}

private extension View {
  func searchHighlight(_ selected: Bool) -> some View {
    background {
      if selected {
        RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.09)).padding(-6)
      }
    }
  }

  // Draw into the existing gutters. Model tint and receipt never reflow the answer.
  func replySurface(_ model: Participant?, receipt: Receipt?) -> some View {
    modifier(ReplySurface(model: model, receipt: receipt))
  }
}

// A temporary in-memory preview keeps AppKit from laying out offscreen tables and
// text selections at every drag step. Keep the same hosting view and scroll state.
private struct TranscriptViewport: NSViewRepresentable {
  let resizing: Bool
  let content: RoomTranscript

  final class Viewport: NSView {
    let host: NSHostingView<RoomTranscript>
    private var preview: NSImageView?
    var resizing = false {
      didSet {
        guard resizing != oldValue else { return }
        if resizing, !host.bounds.isEmpty,
          let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
          host.cacheDisplay(in: host.bounds, to: bitmap)
          let image = NSImage(size: host.bounds.size)
          image.addRepresentation(bitmap)
          let replica = NSImageView(frame: host.frame)
          replica.image = image
          replica.imageScaling = .scaleProportionallyUpOrDown
          replica.imageAlignment = .alignTop
          replica.autoresizingMask = [.width, .height]
          addSubview(replica)
          preview = replica
          host.removeFromSuperview()
        } else {
          if host.superview == nil { addSubview(host) }
          host.frame = bounds
          preview?.removeFromSuperview()
          preview = nil
        }
      }
    }
    override var isFlipped: Bool { true }
    init(_ root: RoomTranscript) {
      host = NSHostingView(rootView: root)
      super.init(frame: .zero)
      host.sizingOptions = []
      clipsToBounds = true
      addSubview(host)
    }
    required init?(coder: NSCoder) { nil }
    override func layout() {
      super.layout()
      if preview == nil { host.frame = bounds }
    }
  }

  func makeNSView(context: Context) -> Viewport { Viewport(content) }
  func updateNSView(_ view: Viewport, context: Context) {
    if view.host.rootView.room !== content.room
      || view.host.rootView.composerHeight != content.composerHeight {
      view.host.rootView = content
    }
    view.resizing = resizing
  }
  func sizeThatFits(_ proposal: ProposedViewSize, nsView: Viewport, context: Context) -> CGSize? {
    proposal.replacingUnspecifiedDimensions()
  }
}

private struct RoomTranscript: View {
  let composerHeight: CGFloat
  let room: Room
  var body: some View {
    // Scroll position and paging change more often than the underlying conversation.
    TranscriptRows(room: room, composerHeight: composerHeight,
      rows: ResponseGroup.make(room.discussion.lines, pending: room.pending))
      .modifier(ReplyFileLinks(roots: room.independent.roots))
  }
}

extension ScrollGeometry {
  var atTranscriptEnd: Bool {
    contentSize.height + contentInsets.bottom - visibleRect.maxY <= 4
  }
}

// AppKit can finish reflowing the document after SwiftUI applies its bottom anchor.
private struct BottomAnchor: NSViewRepresentable {
  let scrollState: TranscriptScrollState
  let bottomInset: CGFloat
  final class Anchor: NSView {
    var scrollState: TranscriptScrollState?
    var lastInset: CGFloat = 0
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      let center = NotificationCenter.default
      center.removeObserver(self, name: NSView.frameDidChangeNotification, object: nil)
      guard window != nil, let clip = enclosingScrollView?.contentView else { return }
      clip.postsFrameChangedNotifications = true
      center.addObserver(self, selector: #selector(clipResized(_:)),
        name: NSView.frameDidChangeNotification, object: clip)
      followBottom()
    }
    override func setFrameSize(_ newSize: NSSize) {
      let changed = frame.size != newSize
      super.setFrameSize(newSize)
      if changed { followBottom() }
    }
    @objc private func clipResized(_ notification: Notification) { followBottom() }
    func followBottom() {
      guard scrollState?.shouldFollowBottom == true else { return }
      DispatchQueue.main.async { [weak self] in
        guard let self, scrollState?.shouldFollowBottom == true, let scroll = enclosingScrollView,
          let document = scroll.documentView, document.isFlipped else { return }
        let clip = scroll.contentView
        let bottom = document.bounds.maxY + scroll.contentInsets.bottom - clip.bounds.height
        if bottom > clip.bounds.minY + 1 {
          clip.scroll(to: NSPoint(x: clip.bounds.minX, y: bottom))
          scroll.reflectScrolledClipView(clip)
        }
      }
    }
  }
  func makeNSView(context: Context) -> Anchor {
    let view = Anchor()
    view.scrollState = scrollState
    view.lastInset = bottomInset
    return view
  }
  func updateNSView(_ view: Anchor, context: Context) {
    view.scrollState = scrollState
    if abs(view.lastInset - bottomInset) > 0.5 {
      view.lastInset = bottomInset
      view.followBottom()
    }
  }
}

// Only the answer crossing the top edge can offer a jump. Its content-space
// origin stays fixed while scrolling, including when two answers are stacked.
private enum TranscriptSpace { case content }

enum ReplyStart {
  static func canJump(height: CGFloat, visibleTop: CGFloat) -> Bool {
    visibleTop > 24 && height - visibleTop > 48
  }
}

@Observable final class ReplyStartTracker {
  @ObservationIgnored private var active = [UUID: CGFloat]()
  private(set) var target: CGFloat?

  func update(_ id: UUID, value: CGFloat?) {
    if let value {
      if active[id] == value { return }
      active[id] = value
    } else {
      guard active.removeValue(forKey: id) != nil else { return }
    }
    let next = active.values.max()
    if target != next { target = next }
  }

  func setTarget(_ next: CGFloat?) {
    if target != next { target = next }
  }
}

// Keep transient scroll state and static content-space frames out of TranscriptRows.body
// so trackpad flicks never trigger full-transcript SwiftUI diffs or per-row geometry queries.
@Observable final class TranscriptScrollState {
  @ObservationIgnored var scrolling = false
  @ObservationIgnored var visibleMinY: CGFloat = 0
  @ObservationIgnored var rowFrames = [ResponseGroup.ID: CGRect]()
  @ObservationIgnored private var replyFrames = [UUID: CGRect]()
  private(set) var following = true
  let replyStart = ReplyStartTracker()

  var shouldFollowBottom: Bool { following && !scrolling }

  func setFollowing(_ value: Bool) {
    if following != value { following = value }
  }

  func registerReply(_ id: UUID, frame: CGRect) {
    if replyFrames[id] == frame { return }
    replyFrames[id] = frame
    recomputeReplyStart()
  }

  func unregisterReply(_ id: UUID) {
    guard replyFrames.removeValue(forKey: id) != nil else { return }
    recomputeReplyStart()
  }

  func updateVisibleTop(_ minY: CGFloat) {
    visibleMinY = minY
    recomputeReplyStart()
  }

  private func recomputeReplyStart() {
    var best: CGFloat?
    for frame in replyFrames.values {
      let top = visibleMinY - frame.minY
      if ReplyStart.canJump(height: frame.height, visibleTop: top) {
        let origin = frame.minY.rounded()
        if best == nil || origin > best! { best = origin }
      }
    }
    replyStart.setTarget(best)
  }

  func readingPosition(at minY: CGFloat) -> ReadingPosition? {
    var match: (id: ResponseGroup.ID, minY: CGFloat, offset: CGFloat)?
    for (id, frame) in rowFrames {
      let top = minY - frame.minY
      guard top >= -24 && top < frame.height - 24 else { continue }
      if match == nil || frame.minY > match!.minY {
        match = (id, frame.minY, top.rounded())
      }
    }
    return match.map { ReadingPosition(row: $0.id, offset: $0.offset) }
  }
}

extension EnvironmentValues {
  @Entry var transcriptScrollState: TranscriptScrollState? = nil
}

private struct TrackReplyStart: ViewModifier {
  @Environment(\.transcriptScrollState) private var scrollState
  @State private var id = UUID()

  func body(content: Content) -> some View {
    content
      .onGeometryChange(for: CGRect.self) { proxy in
        proxy.frame(in: .named(TranscriptSpace.content)).integral
      } action: { frame in
        scrollState?.registerReply(id, frame: frame)
      }
      .onDisappear {
        scrollState?.unregisterReply(id)
      }
  }
}

private struct TranscriptBottomFade: View {
  let scrollState: TranscriptScrollState
  let bottomInset: CGFloat

  var body: some View {
    if !scrollState.following {
      let paper = Color(nsColor: .textBackgroundColor)
      LinearGradient(colors: [paper.opacity(0), paper], startPoint: .top, endPoint: .bottom)
        .frame(height: 36).padding(.bottom, bottomInset)
        .modifier(TranscriptScrollerInset()).allowsHitTesting(false)
    }
  }
}

private struct TranscriptJumpButtons: View {
  let scrollState: TranscriptScrollState
  let bottomInset: CGFloat
  let jumpToReply: (CGFloat) -> Void
  let latest: () -> Void

  private func jumpButton(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: icon).frame(width: 30, height: 30)
        .background(.regularMaterial, in: Circle())
        .shadow(color: .black.opacity(0.12), radius: 4, y: 1)
    }.buttonStyle(.plain).help(title).accessibilityLabel(title)
  }

  var body: some View {
    VStack(spacing: 6) {
      if let start = scrollState.replyStart.target {
        jumpButton("arrow.up", "回到本条回答开头") { jumpToReply(start) }
      }
      if !scrollState.following {
        jumpButton("arrow.down", "回到最新消息", action: latest)
      }
    }.padding(.bottom, bottomInset + 8).modifier(TranscriptScrollerInset())
  }
}

private struct TranscriptRows: View {
  let room: Room
  let composerHeight: CGFloat
  let rows: [ResponseGroup]
  @State private var position = ScrollPosition(idType: ResponseGroup.ID.self)
  @State private var scrollState = TranscriptScrollState()
  @State private var historyStart: Int?
  @State private var searchEnd: Int?
  @State private var restoring: ReadingPosition?
  @State private var steppedTo: UUID?
  private struct ScrollSample: Equatable {
    let bucket: Int
    let atTop: Bool
    let atEnd: Bool
  }
  private var updateHeight: CGFloat { room.discussion.unreadFollowUps?.first == nil ? 0 : 24 }
  private var bottomInset: CGFloat { composerHeight + updateHeight }

  @ViewBuilder private func footer(
    _ line: DiscussionLine?, latest: DiscussionLine? = nil, receipt: Receipt?, separate: Bool = false
  ) -> some View {
    if let line {
      HStack {
        MessageActions(line: latest ?? line, separate: separate)
        ReplyDetails(context: (latest?.report ?? line.report)?.context, room: room, line: line)
        Spacer(minLength: 8)
        if let receipt {
          ReceiptButton(receipt: receipt, supplement: latest != nil, room: room)
        }
      }.frame(height: 26)
    } else {
      Color.clear.frame(height: 0)
    }
  }
  @ViewBuilder private func column(_ model: Participant, group: ResponseGroup) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      let updates = group.additions[model] ?? []
      if let answer = group.answer(model) {
        AnswerRow(line: answer)
          .searchHighlight(room.searchMatch == answer.id).id(answer.id)
        ForEach(updates) { update in
          if let date = update.addedAt {
            let setting = update.setting.flatMap { $0 == answer.setting ? nil : " · " + $0 } ?? ""
            Text("补充 · " + date.formatted(date: .abbreviated, time: .shortened) + setting)
              .font(.caption).foregroundStyle(.secondary)
          }
          if !update.text.isEmpty {
            ResponseBody(text: update.text, sourceID: update.id).equatable()
              .searchHighlight(room.searchMatch == update.id).id(update.id)
          }
          if let files = update.files { AttachmentStrip(files: files, reply: true) }
        }
      }
      if let slot = group.waiting[model] { LiveActivity(room: room, model: model, slot: slot) }
    }
  }
  @ViewBuilder private func reply(_ model: Participant, in group: ResponseGroup) -> some View {
    let answer = group.answer(model)
    let latest = group.additions[model]?.last
    // The outline and mascot always describe the same delivery, including follow-ups.
    let receipt = (latest ?? answer).flatMap { room.receipt(for: $0) }
    VStack(alignment: .leading, spacing: 10) {
      column(model, group: group)
      footer(answer, latest: latest, receipt: receipt, separate: group.separate)
    }.replySurface(model, receipt: receipt)
      .modifier(MessageHover()).modifier(TrackReplyStart())
  }
  @ViewBuilder private func replies(_ group: ResponseGroup) -> some View {
    let models = group.models
    if case .message = group.id, let line = group.first {
      let receipt = room.receipt(for: line)
      VStack(alignment: .leading, spacing: 10) {
        AnswerRow(line: line).searchHighlight(room.searchMatch == line.id)
        footer(line, receipt: receipt)
      }.replySurface(Participant(rawValue: line.speaker), receipt: receipt)
        .modifier(MessageHover()).modifier(TrackReplyStart())
    } else {
      VStack(alignment: .leading, spacing: 41) {
        ForEach(models, id: \.self) { model in
          reply(model, in: group)
        }
      }
    }
  }
  private func earlier(_ start: Int) {
    guard start > 0, start < rows.count else { return }
    scrollState.setFollowing(false)
    historyStart = ResponseGroup.pageStart(rows, before: start)
    position.scrollTo(id: rows[start].id, anchor: .top)
  }
  private func jumpToReply(_ start: CGFloat) {
    restoring = nil
    scrollState.setFollowing(false)
    position.scrollTo(y: max(0, start - 12))
  }

  private func latest() {
    steppedTo = nil
    restoring = nil
    room.readingPosition = nil
    scrollState.setFollowing(true)
    if searchEnd != nil {
      searchEnd = nil
      historyStart = ResponseGroup.pageStart(rows, before: rows.count)
    }
    position.scrollTo(edge: .bottom)
  }

  private func showPage(at index: Int) {
    scrollState.setFollowing(false)
    if let currentStart = historyStart {
      let currentEnd = searchEnd ?? rows.count
      if index >= currentStart && index < currentEnd { return }
    }
    let next = ResponseGroup.pageEnd(rows, from: index)
    searchEnd = next < rows.count ? next : nil
    historyStart = min(max(0, index - 1), ResponseGroup.pageStart(rows, before: next))
  }

  @ViewBuilder private func rowView(_ group: ResponseGroup) -> some View {
    if case .message = group.id, let line = group.first, line.speaker == "我" {
      let unconfirmed = room.discussion.unconfirmed.contains(line.id)
        && !room.pending.values.contains { $0.question.line.id == line.id && $0.paused == nil }
      QuestionRow(room: room, line: line, unconfirmed: unconfirmed)
    } else {
      replies(group).padding(.bottom, messageGap)
    }
  }

  private func attemptRestore() {
    guard let place = restoring, composerHeight > 0, let frame = scrollState.rowFrames[place.row] else {
      return
    }
    let offset = min(place.offset, max(0, frame.height - 24))
    let targetY = max(0, frame.minY + offset)
    if abs(scrollState.visibleMinY - targetY) > 4 {
      position.scrollTo(y: targetY)
    } else {
      restoring = nil
    }
  }

  private func transcript(_ reader: ScrollViewProxy) -> some View {
    let start = min(historyStart ?? ResponseGroup.pageStart(rows, before: rows.count), rows.count)
    let end = min(searchEnd ?? rows.count, rows.count)
    return ScrollView {
      VStack(spacing: 0) {
        if start > 0 {
          Button("显示更早的消息") { earlier(start) }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .padding(.bottom, messageGap)
        }
        ForEach(rows[min(start, end)..<end]) { group in
          rowView(group)
            .onGeometryChange(for: CGRect.self) { proxy in
              proxy.frame(in: .named(TranscriptSpace.content)).integral
            } action: { frame in
              scrollState.rowFrames[group.id] = frame
              if restoring?.row == group.id { attemptRestore() }
            }
            .onDisappear { scrollState.rowFrames.removeValue(forKey: group.id) }
            .id(group.id)
        }
        if end < rows.count {
          Button("显示后续消息") {
            let next = ResponseGroup.pageEnd(rows, from: end)
            searchEnd = next < rows.count ? next : nil
            position.scrollTo(id: rows[end].id, anchor: .top)
          }.buttonStyle(.plain).padding(.bottom, messageGap)
        }
      }.scrollTargetLayout().font(.system(size: 15))
        .conversationWidth()
        .padding(.top, 24).padding(.bottom, 16)
        .frame(maxWidth: .infinity)
        .coordinateSpace(name: TranscriptSpace.content)
        .environment(\.transcriptScrollState, scrollState)
        .background {
          BottomAnchor(scrollState: scrollState, bottomInset: bottomInset).allowsHitTesting(false)
        }
    }
      // Reserve room for the composer without shortening the native scroller.
      .contentMargins(.bottom, bottomInset, for: .scrollContent)
      .defaultScrollAnchor(.bottom, for: .initialOffset)
      .scrollPosition($position)
      .onAppear {
        guard historyStart == nil else { return }
        historyStart = start
        if room.searchJump == nil, let place = room.readingPosition,
          let index = rows.firstIndex(where: { $0.id == place.row }) {
          restoring = place
          showPage(at: index)
        }
      }
      .onChange(of: composerHeight > 0) { _, ready in
        if ready { attemptRestore() }
      }
      .onRelayCommand { action in
        if action == .replyStart, let target = scrollState.replyStart.target { jumpToReply(target) }
        if action == .latest { latest() }
        guard action == .previous || action == .next else { return }
        let anchor = steppedTo.map(ResponseGroup.ID.message) ?? room.readingPosition?.row
        if let id = ResponseGroup.adjacentQuestion(rows, from: anchor, forward: action == .next) {
          room.searchJump = id
        } else if action == .next { latest() }
      }
      .onChange(of: room.searchJump, initial: true) { _, id in
        guard let id else { return }
        room.searchJump = nil
        guard let index = rows.firstIndex(where: { $0.contains(id) }) else { return }
        restoring = nil
        steppedTo = rows[index].first?.speaker == "我" ? id : nil
        showPage(at: index)
        let destination = rows[index].id
        DispatchQueue.main.async {
          switch destination {
          case .message: position.scrollTo(id: destination, anchor: .top)
          case .replies: reader.scrollTo(id, anchor: .top)
          }
        }
      }
      .onScrollGeometryChange(for: ScrollSample.self) { geo in
        ScrollSample(
          bucket: Int((geo.visibleRect.minY / 4).rounded()),
          atTop: geo.visibleRect.minY <= 0 && geo.visibleRect.height > 0,
          atEnd: geo.atTranscriptEnd
        )
      } action: { old, sample in
        let minY = CGFloat(sample.bucket) * 4
        scrollState.updateVisibleTop(minY)
        if let place = restoring, let frame = scrollState.rowFrames[place.row] {
          let offset = min(place.offset, max(0, frame.height - 24))
          if abs(minY - max(0, frame.minY + offset)) <= 4 { restoring = nil }
        }
        if scrollState.scrolling || sample.atEnd {
          let nextFollowing = searchEnd == nil && sample.atEnd
          scrollState.setFollowing(nextFollowing)
          if nextFollowing {
            restoring = nil
            room.readingPosition = nil
          }
        }
        if sample.atTop && !old.atTop, start > 0, !scrollState.following, restoring == nil, room.searchJump == nil {
          earlier(start)
        }
      }
      .onScrollPhaseChange { _, phase, context in
        let active = phase == .interacting || phase == .decelerating
        scrollState.scrolling = active
        if active {
          steppedTo = nil
          restoring = nil
        }
        let atEnd = context.geometry.atTranscriptEnd
        if active || (phase == .idle && atEnd) {
          let nextFollowing = searchEnd == nil && atEnd
          scrollState.setFollowing(nextFollowing)
          if nextFollowing {
            restoring = nil
            room.readingPosition = nil
          }
        }
        if phase == .idle {
          let exactY = context.geometry.visibleRect.minY
          scrollState.updateVisibleTop(exactY)
          if !scrollState.following && restoring == nil {
            if let next = scrollState.readingPosition(at: exactY), room.readingPosition != next {
              room.readingPosition = next
            }
          }
        }
      }
      .overlay(alignment: .bottom) {
        TranscriptBottomFade(scrollState: scrollState, bottomInset: bottomInset)
      }
      .overlay(alignment: .bottom) {
        TranscriptJumpButtons(
          scrollState: scrollState, bottomInset: bottomInset,
          jumpToReply: jumpToReply, latest: latest)
      }
      .onChange(of: room.discussion.lines.last?.id) { _, new in
        guard new != nil, let line = room.discussion.lines.last else { return }
        if line.followUpTo != nil && line.regarding != nil { return }
        if line.speaker == "我" && line.regarding == nil {
          steppedTo = nil
          restoring = nil
          room.readingPosition = nil
          scrollState.setFollowing(true)
          searchEnd = nil
          historyStart = ResponseGroup.pageStart(rows, before: rows.count)
        }
        if scrollState.following { position.scrollTo(edge: .bottom) }
      }
  }
  private func dismissUpdate(_ id: UUID) {
    room.discussion.unreadFollowUps?.removeAll { $0 == id }
    groups.save(room)
  }
  var body: some View {
    ScrollViewReader { reader in transcript(reader) }
      .overlay(alignment: .bottom) {
        updates
          .frame(maxWidth: .infinity)
          .modifier(TranscriptScrollerInset(coversTranscript: true))
          .padding(.bottom, composerHeight)
      }
  }
  @ViewBuilder private var updates: some View {
    if let id = room.discussion.unreadFollowUps?.first {
      HStack {
        Button("查看原回答的新补充") {
          restoring = nil
          scrollState.setFollowing(false)
          let target = ResponseGroup.ID.replies(id)
          if let index = rows.firstIndex(where: { $0.id == target }) {
            if let end = searchEnd, index >= end {
              searchEnd = nil
              historyStart = max(0, index - 1)
            } else {
              historyStart = min(historyStart ?? 0, max(0, index - 1))
            }
          }
          position.scrollTo(id: target, anchor: .bottom)
          dismissUpdate(id)
        }.buttonStyle(.link)
        Button { dismissUpdate(id) } label: { Image(systemName: "xmark") }
          .buttonStyle(.plain).accessibilityLabel("忽略补充提示")
      }.font(.callout).frame(height: updateHeight)
    }
  }
}

struct SharingPreview: View {
  let discussion: Discussion
  @State var target: Participant

  var body: some View {
    let history = discussion.sharingPreview(for: target)
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("共享预览").font(.headline)
        Spacer()
        Picker("接收方", selection: $target) {
          ForEach(Participant.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }.labelsHidden().pickerStyle(.segmented).frame(width: 174)
      }
      Text(discussion.sharing
        ? "下次问 \(target.rawValue) 时附带的历史消息"
        : "共享已关闭。以下记录仅在开启后提问时附带。")
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      Divider()
      Group {
        if history.blocks.isEmpty {
          Text("没有需要补发的记录").foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
              ForEach(history.blocks.flatMap { $0 }) { entry in
                VStack(alignment: .leading, spacing: 6) {
                  HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(entry.label).font(.callout.weight(.semibold))
                    Spacer(minLength: 0)
                    MessageTime(date: entry.line.addedAt).font(.caption).fixedSize()
                  }.foregroundStyle(.secondary)
                  ForEach(entry.line.quotes, id: \.self) { quote in
                    Text(verbatim: quote.author.rawValue + " · " + quote.text)
                      .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                  }
                  if entry.line.speaker == "我" {
                    Text(verbatim: entry.content).textSelection(.enabled)
                  } else {
                    ResponseBody(text: entry.content).equatable()
                  }
                }.frame(maxWidth: .infinity, alignment: .leading)
              }
            }.padding(.trailing, 10)
          }.id(target)
        }
      }.frame(height: 262)
    }.padding(18).frame(width: 462)
  }
}

private struct RoomComposer: View {
  @Bindable var room: Room
  let onHeight: (CGFloat) -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorScheme) private var scheme
  @State private var dropping = false
  @State private var previewing = false
  @State private var opening = true
  @FocusState private var editing: Bool
  private var paper: Color { Color(nsColor: .textBackgroundColor) }
  private var isolated: Bool { !room.discussion.sharing }

  @ViewBuilder private var statusBar: some View {
    if room.incompleteAddress && room.suggestion == nil {
      Text("请补全 @GPT 或 @Gemini，删除 @ 可问两位。").font(.callout).foregroundStyle(.secondary)
    } else if room.suggestion == nil && !room.input.isEmpty
      && room.recipients.contains(where: { room.pending[$0] != nil })
    {
      Text(
        room.pending.count == 1 && room.explicitRecipients.isEmpty
          ? "还有一位正在回复，可以先 @ 另一位。" : "请等本轮回复后再发送。"
      ).font(.callout).foregroundStyle(.secondary)
    } else if !room.interruptedTargets.isEmpty {
      HStack(spacing: 8) {
        Text(room.notice).font(.callout).foregroundStyle(.secondary).lineLimit(1)
        if room.interruptedTargets.count == 1, let target = room.interruptedTargets.first {
          Button("重发给 \(target.rawValue)") { room.resendInterrupted([target]) }
            .buttonStyle(.link).font(.callout)
        } else {
          Button("重发给双方") { room.resendInterrupted() }
            .buttonStyle(.link).font(.callout)
          ForEach(room.interruptedTargets, id: \.self) { target in
            Button("仅 \(target.rawValue)") { room.resendInterrupted([target]) }
              .buttonStyle(.link).font(.callout)
          }
        }
        Button {
          room.dismissInterrupted()
        } label: {
          Image(systemName: "xmark").font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary).frame(width: 20, height: 20).contentShape(Rectangle())
        }.buttonStyle(.plain).help("忽略提示").accessibilityLabel("忽略提示")
      }
    } else if !room.notice.isEmpty {
      HStack(spacing: 8) {
        Text(room.notice).font(.callout).foregroundStyle(.secondary)
        Button {
          room.notice = ""
        } label: {
          Image(systemName: "xmark").font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary).frame(width: 20, height: 20).contentShape(Rectangle())
        }.buttonStyle(.plain).help("忽略提示").accessibilityLabel("忽略提示")
      }
    }
  }
  private func recipientSegment(
    _ target: Participant?, selected: Bool
  ) -> some View {
    let title = target?.rawValue ?? "全部"
    let ring: Color? =
      target == .gpt ? .blue : (target == .gemini ? .purple : nil)
    let tip =
      target.map { model in
        "仅发给 \(model.rawValue)" + (room.pending[model] != nil ? "（正在回复）" : "")
      } ?? "同时发给 GPT 和 Gemini"
    return Button {
      room.setRecipient(target)
      editing = true
    } label: {
      Group {
        if let target {
          Face(model: target, size: 17)
            .saturation(selected ? 1 : 0)
            .opacity(selected ? 1 : 0.45)
            .frame(width: 30, height: 30)
        } else {
          Text(title)
            .font(.system(size: 13, weight: selected ? .medium : .regular))
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .padding(.horizontal, 11)
            .frame(height: 30)
        }
      }
      .background {
        if selected {
          Capsule().fill(paper)
            .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
            .overlay(
              Capsule().strokeBorder(
                ring.map { $0.opacity(0.45) } ?? Color.primary.opacity(0.08),
                lineWidth: ring == nil ? 1 : 1.25
              )
            )
        }
      }
      .contentShape(Capsule())
    }.buttonStyle(.plain)
      .accessibilityLabel("发送给 " + title)
      .accessibilityAddTraits(selected ? .isSelected : [])
      .help(tip)
  }
  private var recipientPicker: some View {
    let explicit = room.explicitRecipients
    let single = explicit.count == 1 ? explicit.first : nil
    return HStack(spacing: 2) {
      recipientSegment(nil, selected: single == nil)
      recipientSegment(.gpt, selected: single == .gpt)
      recipientSegment(.gemini, selected: single == .gemini)
    }
    .padding(3)
    .frame(height: composerHeaderHeight)
    .background(Color.primary.opacity(0.055), in: Capsule())
    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
    .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: single)
  }
  private var sendKey: some View {
    let enabled = room.canSend
    let selected = Participant.allCases.filter { room.recipients.contains($0) }
    let title =
      selected.isEmpty
      ? "输入问题，默认问两位"
      : selected.contains(where: { room.pending[$0] != nil })
        ? "点名的模型还在回复" : "发送给 " + selected.map(\.rawValue).joined(separator: " 和 ")
    return Button {
      room.send()
      editing = true
    } label: {
      Image(systemName: "arrow.up").font(.system(size: 17, weight: .semibold))
        .foregroundStyle(paper).frame(width: composerButtonSize, height: composerButtonSize)
        .background(
          (enabled ? (isolated ? Color.orange : Color.accentColor) : Color.primary.opacity(0.3)),
          in: Circle())
        .contentShape(Circle())
    }.buttonStyle(.plain).disabled(!enabled).accessibilityLabel(title).help(title)
  }
  @ViewBuilder private var candidates: some View {
    if let q = room.suggestion {
      VStack(alignment: .leading, spacing: 3) {
        ForEach(q.options.indices, id: \.self) { i in
          let model = q.options[i]
          Button {
            room.complete(model)
            editing = true
          } label: {
            HStack(spacing: 10) {
              Face(model: model, size: 20)
              Text(model.rawValue).font(.system(size: 15, weight: .medium))
              Spacer()
              if room.pending[model] != nil {
                Text("忙碌中").font(.caption).foregroundStyle(.secondary)
              }
              if q.index == i { Image(systemName: "return").foregroundStyle(.secondary) }
            }.padding(.horizontal, 12).frame(height: 38)
              .background(
                q.index == i ? Color.accentColor.opacity(0.13) : Color.clear,
                in: RoundedRectangle(cornerRadius: 9)
              )
              .contentShape(Rectangle())
          }.buttonStyle(.plain).onHover {
            if $0 && room.suggestion?.options == q.options && room.suggestion?.index != i {
              room.suggestion?.index = i
            }
          }
        }
      }.padding(6).frame(width: 215)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.1)))
        .shadow(color: .black.opacity(0.14), radius: 12, y: 3)
        .fixedSize().offset(x: 13, y: -CGFloat(19 + 41 * q.options.count))
    }
  }
  private func setSharing(_ enabled: Bool) {
    if room.discussion.sharing != enabled { room.toggleSharing() }
    editing = true
  }

  private func sharingSegment(
    _ title: String, selected: Bool, accent: Color? = nil, hint: String, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Text(title)
        .font(.system(size: 13, weight: selected ? .medium : .regular))
        .foregroundStyle(selected ? Color.primary : Color.secondary)
        .padding(.horizontal, 11)
        .frame(height: 30)
        .background {
          if selected {
            Capsule().fill(paper)
              .overlay {
                if let accent { Capsule().fill(accent.opacity(0.10)) }
              }
              .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
              .overlay(
                Capsule().strokeBorder(
                  accent.map { $0.opacity(0.55) } ?? Color.primary.opacity(0.08),
                  lineWidth: accent == nil ? 1 : 1.25
                )
              )
          }
        }
        .contentShape(Capsule())
    }.buttonStyle(.plain)
      .accessibilityLabel(title)
      .accessibilityAddTraits(selected ? .isSelected : [])
      .help(hint)
  }

  private var sharingSwitch: some View {
    let on = room.discussion.sharing
    return HStack(spacing: 2) {
      sharingSegment("共享", selected: on,
        hint: "共享对话记录，两位模型可以看到彼此的回答。右键可预览共享记录。") { setSharing(true) }
      sharingSegment("隔离", selected: !on, accent: .orange,
        hint: "隔离对话记录，提问时不附带另一方的消息。切回共享后下次提问会补发。") { setSharing(false) }
    }
    .padding(3)
    .frame(height: composerHeaderHeight)
    .background(on ? Color.primary.opacity(0.055) : Color.orange.opacity(0.07), in: Capsule())
    .overlay(
      Capsule().strokeBorder(on ? Color.primary.opacity(0.08) : Color.orange.opacity(0.20))
    )
    .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: on)
    .popover(isPresented: $previewing, arrowEdge: .bottom) {
      SharingPreview(discussion: room.discussion,
        target: room.explicitRecipients == [.gemini] ? .gemini : .gpt)
        .modifier(ReplyFileLinks(roots: room.independent.roots))
    }
    .contextMenu {
      Button("共享预览…") { previewing = true }
    }
  }
  private var composerHeader: some View {
    HStack(spacing: 10) {
      sharingSwitch
      recipientPicker
      Spacer(minLength: 0)
    }.padding(.horizontal, 4)
  }
  private var attachButton: some View {
    Button {
      let panel = NSOpenPanel()
      panel.allowsMultipleSelection = true
      panel.canChooseDirectories = false
      panel.prompt = "添加"
      guard let window = room.window else { return }
      panel.beginSheetModal(for: window) { result in
        if result == .OK { room.addFiles(panel.urls) }
        editing = true
      }
    } label: {
      Image(systemName: "paperclip").font(.system(size: 17))
        .foregroundStyle(Color.primary.opacity(0.75))
    }.buttonStyle(ComposerButtonStyle()).accessibilityLabel("添加附件").help("添加图片或文件，也可以粘贴或拖入")
  }
  private func referenceCard(_ quote: ReplyQuote, compact: Bool = false) -> some View {
    QuoteCard(quote: quote, jump: { room.searchJump = quote.sourceID }, remove: {
      room.draftQuotes.removeAll { $0 == quote }
      room.focusDraft = true
    }, compact: compact)
  }

  @ViewBuilder private var draftReferences: some View {
    if room.draftQuotes.count == 1, let quote = room.draftQuotes.first {
      referenceCard(quote)
    } else if !room.draftQuotes.isEmpty {
      let quotes = room.draftQuotes
      ScrollView(.horizontal) {
        HStack(spacing: DraftQuoteLayout.spacing) {
          ForEach(quotes, id: \.self) { quote in
            referenceCard(quote, compact: true)
              .containerRelativeFrame(.horizontal) { width, _ in
                DraftQuoteLayout.cardWidth(in: width, count: quotes.count)
              }
          }
        }
      }.scrollIndicators(.hidden)
        .defaultScrollAnchor(.trailing, for: .initialOffset)
        .defaultScrollAnchor(.trailing, for: .sizeChanges)
        .defaultScrollAnchor(.leading, for: .alignment)
    }
  }

  private var composer: some View {
    VStack(alignment: .leading, spacing: 10) {
      statusBar.padding(.horizontal, 5)
      if let model = room.waitingForChoice,
        let request = room.pending[model]?.choice
      {
        ChoiceCard(room: room, model: model, request: request).id(request.prompt.id)
      }
      if !room.fileProblem.isEmpty {
        HStack {
          Text(room.fileProblem).font(.callout).foregroundStyle(.red)
          Button { room.fileProblem = "" } label: { Image(systemName: "xmark") }
            .buttonStyle(.plain).accessibilityLabel("关闭附件提示")
        }
      }
      if room.loadingFiles > 0 { ProgressView().controlSize(.small) }
      VStack(alignment: .leading, spacing: 10) {
        composerHeader
        VStack(alignment: .leading, spacing: 10) {
          if !room.attachments.isEmpty {
            AttachmentStrip(files: room.attachments, remove: room.removeAttachment)
          }
          draftReferences
          TextField(
            room.pending.count == 2
              ? "可以先写下一句，不会自动发送"
              : (isolated ? "隔离模式 · 提问不共享双方记录，或用 @ 点名" : "输入问题，或用 @ 点名"),
            text: $room.input, axis: .vertical
          )
          .font(.system(size: 15)).lineLimit(2...7).textFieldStyle(.plain).focused($editing)
          .padding(.horizontal, 6)
          .onSubmit { if !room.mentionKey(36) { room.send() } }
          HStack(spacing: 8) {
            attachButton
            if isolated {
              Label("隔离中 · 互不共享记录", systemImage: "eye.slash")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.orange.opacity(scheme == .dark ? 0.92 : 0.85))
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(Color.orange.opacity(scheme == .dark ? 0.14 : 0.09), in: Capsule())
                .transition(.opacity)
            }
            Spacer(minLength: 0)
            sendKey
          }
        }
        .padding(10).padding(.top, 4)
        .background {
          let shape = RoundedRectangle(cornerRadius: 21, style: .continuous)
          shape.fill(paper)
            .overlay {
              if isolated {
                shape.fill(Color.orange.opacity(scheme == .dark ? 0.065 : 0.032))
              }
            }
            .shadow(
              color: isolated
                ? Color.orange.opacity(scheme == .dark ? 0.16 : 0.12)
                : .black.opacity(0.065),
              radius: 14, y: 2)
            .overlay(
              shape.strokeBorder(
                isolated
                  ? Color.orange.opacity(scheme == .dark ? 0.68 : 0.60)
                  : Color.primary.opacity(0.10),
                lineWidth: isolated ? 1.75 : 1
              )
            )
            .onTapGesture { editing = true }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isolated)
      }
      .overlay(alignment: .topLeading) { candidates }
    }
    .contentShape(Rectangle())
    .onDrop(of: [UTType.fileURL, .image], isTargeted: $dropping) { providers in
      editing = true
      return room.dropAttachments(providers)
    }
    .overlay {
      if dropping {
        RoundedRectangle(cornerRadius: 19).stroke(Color.accentColor, lineWidth: 2)
          .allowsHitTesting(false)
      }
    }
    .conversationWidth()
    .padding(.bottom, 16).padding(.top, 6)
    .modifier(TranscriptScrollerInset(coversTranscript: true))
  }
  private func focusComposer() {
    editing = true
    guard !room.input.isEmpty else { return }
    DispatchQueue.main.async {
      guard let editor = room.window?.firstResponder as? NSTextView, !editor.hasMarkedText(),
        editor.string == room.input else { return }
      let end = NSRange(location: editor.string.utf16.count, length: 0)
      editor.setSelectedRange(end)
      editor.scrollRangeToVisible(end)
    }
  }

  var body: some View {
    composer
      .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeight($0) }
      .onAppear { editing = true }
      .onRelayCommand { action in
        if action == .sharing { setSharing(!room.discussion.sharing) }
        if action == .preview { previewing.toggle() }
      }
      .onChange(of: room.focusDraft) { _, requested in
        if requested {
          room.focusDraft = false
          focusComposer()
        }
      }
      .onChange(of: editing, initial: true) { _, value in
        room.composing = value
        if !value { room.suggestion = nil }
        // AppKit selects a restored draft as the field gains focus. Only
        // adjust the initial selection, leaving later clicks and Cmd-A alone.
        if value && opening {
          opening = false
          focusComposer()
        }
      }
      .onDisappear { room.composing = false }
  }
}

struct RoomView: View {
  let room: Room
  let resizing: Bool
  @State private var composerHeight: CGFloat = 0
  private var paper: Color { Color(nsColor: .textBackgroundColor) }

  private var empty: some View {
    VStack(spacing: 16) {
      HStack(spacing: 15) {
        Face(model: .gpt, size: 32)
        Image(systemName: "arrow.left.arrow.right").font(.system(size: 16, weight: .medium))
          .foregroundStyle(.tertiary)
        Face(model: .gemini, size: 34)
      }.padding(.bottom, 5)
      Text("从一个问题开始").font(.system(size: 23, weight: .semibold))
    }.frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  var body: some View {
    ZStack(alignment: .bottom) {
      if room.discussion.lines.isEmpty {
        empty.padding(.bottom, composerHeight)
      } else {
        TranscriptViewport(resizing: resizing,
          content: RoomTranscript(composerHeight: composerHeight, room: room))
      }
      RoomComposer(room: room) { height in
        if abs(composerHeight - height) > 0.5 { composerHeight = height }
      }
    }.background(paper)
  }
}
