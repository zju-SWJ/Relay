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
      StreamingText(text: text, width: width)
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

private struct MessageActions: View {
  let line: DiscussionLine
  var separate = false
  @Environment(\.messageHover) private var hover
  @State private var copied = false
  private var hovered: Bool { hover?.hovered ?? false }

  var body: some View {
    HStack(spacing: 7) {
      if separate { Text("隔离").help("发送时未附带群聊记录") }
      if line.speaker == "我" {
        if let mode = line.questionMode { Text(verbatim: mode) }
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

private struct QuestionRow: View {
  let room: Room
  let line: DiscussionLine
  let unconfirmed: Bool
  @Environment(\.colorScheme) private var scheme

  private var questionText: some View {
    Text(verbatim: line.text).textSelection(.enabled).lineSpacing(4)
      .fixedSize(horizontal: false, vertical: true)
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
    .frame(minWidth: line.sharingAtSend == nil ? 84 : 128, alignment: .trailing)
    .padding(.bottom, messageGap)
    .overlay(alignment: .bottomTrailing) {
      MessageActions(line: line).frame(height: messageGap)
    }
    .modifier(MessageHover())
    .padding(.bottom, replyBorderInset)
    .accessibilityHint(Text(verbatim: line.questionMode ?? ""))
    .containerRelativeFrame(.horizontal, alignment: .trailing) { width, _ in questionWidth(in: width) }
    .frame(maxWidth: .infinity, alignment: .trailing)
  }
}

private struct AnswerRow: View {
  let line: DiscussionLine
  var align: AlignControl? = nil

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let model = Participant(rawValue: line.speaker) {
        ReplyHeader(model: model, setting: line.setting, regarding: line.regarding) {
          if let header = align?.headerAction {
            AlignButton(title: header.title, expanded: align?.collapsed == nil, action: header.action)
          }
        }
      }
      if let c = align?.collapsed {
        ResponseBody(text: c.head, sourceID: line.id).equatable()
        Button {
          align?.toggle?()
        } label: {
          HStack(spacing: 8) {
            Rectangle().fill(Color.primary.opacity(0.10)).frame(height: 1)
            HStack(spacing: 5) {
              Image(systemName: "rectangle.expand.vertical").font(.system(size: 11))
              Text("已收起 \(c.hiddenCount) 段 · 展开").font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Color.primary.opacity(0.045), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
            .fixedSize()
            Rectangle().fill(Color.primary.opacity(0.10)).frame(height: 1)
          }
          .padding(.vertical, 4)
          .contentShape(Rectangle())
        }.buttonStyle(.plain).help("展开中间被收起的内容")
        ResponseBody(text: c.tail, sourceID: line.id).equatable()
      } else if !line.text.isEmpty {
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
    Participant.allCases.filter { answer($0) != nil || waiting[$0] != nil }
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
      rows.append(group)
    }
    return rows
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

  // Draw into the existing gutters. A receipt must never reflow the answer.
  func replyOutline(_ receipt: Receipt?) -> some View {
    overlay {
      if let receipt {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
          .strokeBorder(Color.primary.opacity(receipt.delivered ? 0.105 : 0.24),
            style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: receipt.delivered ? [] : [4, 4]))
          .padding(.horizontal, -16).padding(.vertical, -replyBorderInset)
          .accessibilityHidden(true).allowsHitTesting(false)
      }
    }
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
          if host.superview == nil {
            host.frame = bounds
            addSubview(host)
          }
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
      if !resizing || host.frame.isEmpty { host.frame = bounds }
    }
  }

  func makeNSView(context: Context) -> Viewport { Viewport(content) }
  func updateNSView(_ view: Viewport, context: Context) {
    if view.host.rootView.sideBySide != content.sideBySide || view.host.rootView.room !== content.room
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
  let sideBySide: Bool
  var body: some View {
    // Scroll position and paging change more often than the underlying conversation.
    TranscriptRows(room: room, sideBySide: sideBySide, composerHeight: composerHeight,
      rows: ResponseGroup.make(room.discussion.lines, pending: room.pending))
      .modifier(ReplyFileLinks(roots: room.independent?.roots ?? []))
  }
}

extension ScrollGeometry {
  var atTranscriptEnd: Bool {
    contentSize.height + contentInsets.bottom - visibleRect.maxY <= 4
  }
}

// AppKit can finish reflowing the document after SwiftUI applies its bottom anchor.
private struct BottomAnchor: NSViewRepresentable {
  let enabled: Bool
  final class Anchor: NSView {
    var enabled = false
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      let center = NotificationCenter.default
      center.removeObserver(self, name: NSView.frameDidChangeNotification, object: nil)
      guard window != nil, let clip = enclosingScrollView?.contentView else { return }
      clip.postsFrameChangedNotifications = true
      center.addObserver(self, selector: #selector(clipResized(_:)),
        name: NSView.frameDidChangeNotification, object: clip)
    }
    override func setFrameSize(_ newSize: NSSize) {
      let changed = frame.size != newSize
      super.setFrameSize(newSize)
      if changed { followBottom() }
    }
    @objc private func clipResized(_ notification: Notification) { followBottom() }
    private func followBottom() {
      guard enabled else { return }
      DispatchQueue.main.async { [weak self] in
        guard let self, enabled, let scroll = enclosingScrollView,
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
  func makeNSView(context: Context) -> Anchor { Anchor() }
  func updateNSView(_ view: Anchor, context: Context) { view.enabled = enabled }
}

// Keep controls close to the answer when the other column is much longer.
func replyFooterOffset(rowHeight: CGFloat, columnHeight: CGFloat) -> CGFloat {
  let gap = max(0, rowHeight - columnHeight)
  return gap <= 112 ? gap : 0
}

private struct AlignControl {
  let collapsed: CollapsedReply?
  let headerAction: (title: String, action: () -> Void)?
  let toggle: (() -> Void)?
}

private struct AlignButton: View {
  let title: String
  let expanded: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: 4) {
        Image(systemName: expanded ? "rectangle.compress.vertical" : "rectangle.expand.vertical")
          .font(.system(size: 11))
        Text(title).font(.system(size: 12))
      }
      .foregroundStyle(Color.secondary)
      .padding(.horizontal, 8).padding(.vertical, 3)
      .background(Color.primary.opacity(0.045), in: Capsule())
      .contentShape(Capsule())
    }.buttonStyle(.plain).fixedSize()
      .help(expanded ? "按另一栏高度收起中间段落，便于同屏对照首尾" : "展开中间收起的内容")
  }
}

private struct PairedReplies<Column: View>: View {
  let group: ResponseGroup
  let models: [Participant]
  let searchMatch: UUID?
  @ViewBuilder let column: (
    Participant, AlignControl, @escaping (CGFloat) -> Void
  ) -> Column

  @State private var heights = [Participant: CGFloat]()
  @State private var collapsed = [Participant: CollapsedReply]()

  private func canAlign(_ model: Participant) -> Bool {
    guard group.waiting.isEmpty,
      let mine = group.answer(model), group.answer(model.peer) != nil,
      let myH = heights[model], let peerH = heights[model.peer],
      myH - peerH >= 240
    else { return false }
    return ReplyCollapse.canCollapse(mine.text)
  }

  private func toggle(_ model: Participant) {
    if collapsed[model] != nil {
      collapsed[model] = nil
      return
    }
    guard let answer = group.answer(model),
      let myH = heights[model], let peerH = heights[model.peer],
      let folded = ReplyCollapse.make(text: answer.text, longHeight: myH, shortHeight: peerH)
    else { return }
    collapsed[model] = folded
  }

  private func control(for model: Participant) -> AlignControl {
    let folded = collapsed[model]
    let selfAlign = canAlign(model)
    let header: (String, () -> Void)? =
      folded != nil ? ("展开全文", { toggle(model) })
      : (selfAlign ? ("收起中间", { toggle(model) }) : nil)
    return AlignControl(
      collapsed: folded, headerAction: header,
      toggle: (folded != nil || selfAlign) ? { toggle(model) } : nil)
  }

  var body: some View {
    HStack(alignment: .top, spacing: 64) {
      ForEach(models, id: \.self) { model in
        column(model, control(for: model)) { h in
          if collapsed[model] == nil, abs((heights[model] ?? 0) - h) > 1 {
            heights[model] = h
          }
        }
      }
    }
    .coordinateSpace(name: group.id)
    .modifier(TrackReplyStart())
    .onChange(of: searchMatch) { _, hit in
      guard let hit else { return }
      for model in models where group.answer(model)?.id == hit {
        collapsed[model] = nil
      }
    }
  }
}

private struct ComparisonColumn<Content: View, Footer: View>: View {
  let rowID: ResponseGroup.ID
  let receipt: Receipt?
  @ViewBuilder let content: Content
  @ViewBuilder let footer: Footer
  @State private var footerOffset: CGFloat = 0

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      content
      footer.offset(y: footerOffset)
    }
    .frame(minWidth: 0, maxWidth: .infinity, alignment: .topLeading)
    .onGeometryChange(for: CGFloat.self) { proxy in
      guard let row = proxy.bounds(of: .named(rowID)) else { return 0 }
      return replyFooterOffset(rowHeight: row.height, columnHeight: proxy.size.height)
    } action: { footerOffset = $0 }
    // Include the shifted footer in the hover area without feeding its offset back into row height.
    .padding(.bottom, footerOffset)
    .replyOutline(receipt)
    .modifier(MessageHover())
    .padding(.bottom, -footerOffset)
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
}

extension EnvironmentValues {
  @Entry var replyStartTracker: ReplyStartTracker? = nil
}

private struct TrackReplyStart: ViewModifier {
  @Environment(\.replyStartTracker) private var tracker
  @State private var id = UUID()

  func body(content: Content) -> some View {
    content
      .onGeometryChange(for: CGFloat?.self) { proxy in
        let top = proxy.bounds(of: .scrollView)?.minY ?? 0
        return ReplyStart.canJump(height: proxy.size.height, visibleTop: top)
          ? proxy.frame(in: .named(TranscriptSpace.content)).minY.rounded() : nil
      } action: { value in
        tracker?.update(id, value: value)
      }
      .onDisappear {
        tracker?.update(id, value: nil)
      }
  }
}

private struct TranscriptJumpButtons: View {
  let tracker: ReplyStartTracker
  let following: Bool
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
      if let start = tracker.target {
        jumpButton("arrow.up", "回到本条回答开头") { jumpToReply(start) }
      }
      if !following {
        jumpButton("arrow.down", "回到最新消息", action: latest)
      }
    }.padding(.bottom, bottomInset + 8).modifier(TranscriptScrollerInset())
  }
}

private struct TranscriptRows: View {
  let room: Room
  let sideBySide: Bool
  let composerHeight: CGFloat
  let rows: [ResponseGroup]
  @State private var position = ScrollPosition(idType: ResponseGroup.ID.self)
  @State private var following = true
  @State private var scrolling = false
  @State private var historyStart: Int?
  @State private var searchEnd: Int?
  private enum RowLocation: Equatable {
    case restore(CGFloat), remember(CGFloat)
  }
  @State private var restoring: ReadingPosition?
  @State private var steppedTo: UUID?
  @State private var replyStart = ReplyStartTracker()
  private var updateHeight: CGFloat { room.discussion.unreadFollowUps?.first == nil ? 0 : 24 }
  private var bottomInset: CGFloat { composerHeight + updateHeight }

  @ViewBuilder private func footer(
    _ line: DiscussionLine?, latest: DiscussionLine? = nil, receipt: Receipt?, separate: Bool = false
  ) -> some View {
    if let line {
      HStack {
        MessageActions(line: latest ?? line, separate: separate)
        if let report = latest?.report ?? line.report {
          ReplyDetails(context: report.context, room: room, line: line)
        }
        Spacer(minLength: 8)
        if let receipt {
          ReceiptButton(receipt: receipt, supplement: latest != nil, room: room)
        }
      }.frame(height: 26)
    } else {
      Color.clear.frame(height: 0)
    }
  }
  @ViewBuilder private func column(
    _ model: Participant, group: ResponseGroup, align: AlignControl? = nil
  ) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      let updates = group.additions[model] ?? []
      if let answer = group.answer(model) {
        AnswerRow(line: answer, align: align)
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
  @ViewBuilder private func reply(
    _ model: Participant, in group: ResponseGroup, paired: Bool, align: AlignControl? = nil,
    onHeight: ((CGFloat) -> Void)? = nil
  ) -> some View {
    let answer = group.answer(model)
    let latest = group.additions[model]?.last
    // The outline and mascot always describe the same delivery, including follow-ups.
    let receipt = (latest ?? answer).flatMap { room.receipt(for: $0) }
    if paired {
      ComparisonColumn(rowID: group.id, receipt: receipt) {
        column(model, group: group, align: align)
          .onGeometryChange(for: CGFloat.self, of: \.size.height) { _, h in onHeight?(h) }
      } footer: {
        if let answer {
          footer(answer, latest: latest, receipt: receipt, separate: group.separate)
        }
      }
    } else {
      VStack(alignment: .leading, spacing: 10) {
        column(model, group: group)
        footer(answer, latest: latest, receipt: receipt, separate: group.separate)
      }.replyOutline(receipt)
        .modifier(MessageHover()).modifier(TrackReplyStart())
    }
  }
  @ViewBuilder private func replies(_ group: ResponseGroup) -> some View {
    let models = group.models
    if case .message = group.id, let line = group.first {
      let receipt = room.receipt(for: line)
      VStack(alignment: .leading, spacing: 10) {
        AnswerRow(line: line).searchHighlight(room.searchMatch == line.id)
        footer(line, receipt: receipt)
      }.replyOutline(receipt).modifier(MessageHover()).modifier(TrackReplyStart())
    } else if sideBySide && models.count == 2 {
      PairedReplies(group: group, models: models, searchMatch: room.searchMatch) { model, align, onHeight in
        reply(model, in: group, paired: true, align: align, onHeight: onHeight)
      }
    } else {
      VStack(alignment: .leading, spacing: 41) {
        ForEach(models, id: \.self) { model in
          reply(model, in: group, paired: false)
        }
      }
    }
  }
  private func earlier(_ start: Int) {
    guard start > 0, start < rows.count else { return }
    following = false
    historyStart = ResponseGroup.pageStart(rows, before: start)
    position.scrollTo(id: rows[start].id, anchor: .top)
  }
  private func jumpToReply(_ start: CGFloat) {
    following = false
    position.scrollTo(y: max(0, start - 12))
  }

  private func latest() {
    steppedTo = nil
    following = true
    if searchEnd != nil {
      searchEnd = nil
      historyStart = ResponseGroup.pageStart(rows, before: rows.count)
    }
    position.scrollTo(edge: .bottom)
  }

  private func showPage(at index: Int) {
    following = false
    let next = ResponseGroup.pageEnd(rows, from: index)
    searchEnd = next < rows.count ? next : nil
    historyStart = max(0, index - 1)
  }

  @ViewBuilder private func rowView(_ group: ResponseGroup) -> some View {
    if case .message = group.id, let line = group.first, line.speaker == "我" {
      let unconfirmed = room.discussion.unconfirmed.contains(line.id) && !room.sending
        && !room.pending.values.contains { $0.question.line.id == line.id && $0.paused == nil }
      QuestionRow(room: room, line: line, unconfirmed: unconfirmed)
    } else {
      replies(group).padding(.bottom, messageGap)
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
            .onGeometryChange(for: RowLocation?.self) { proxy in
              guard !following, !scrolling || restoring != nil,
                let top = proxy.bounds(of: .scrollView)?.minY else { return nil }
              if let restoring {
                guard restoring.row == group.id, composerHeight > 0 else { return nil }
                // Earlier rows can still be reflowing. Keep the anchor until it lands.
                let offset = min(restoring.offset, max(0, proxy.size.height - 24))
                if abs(top - offset) > 0.5 {
                  return .restore(proxy.frame(in: .named(TranscriptSpace.content)).minY + offset)
                }
              } else if top < -24 || top >= proxy.size.height - 24 { return nil }
              return .remember(top.rounded())
            } action: { location in
              guard !following, let location else { return }
              switch location {
              case .restore(let y):
                if restoring?.row == group.id { position.scrollTo(y: max(0, y)) }
              case .remember(let offset):
                if restoring != nil { restoring = nil }
                let next = ReadingPosition(row: group.id, offset: offset)
                if room.readingPosition != next { room.readingPosition = next }
              }
            }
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
        .environment(\.replyStartTracker, replyStart)
        .background { BottomAnchor(enabled: following && !scrolling).allowsHitTesting(false) }
    }
      // Reserve room for the composer without shortening the native scroller.
      .contentMargins(.bottom, bottomInset, for: .scrollContent)
      .defaultScrollAnchor(.bottom, for: .initialOffset)
      .defaultScrollAnchor(following ? .bottom : nil, for: .sizeChanges)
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
      .onChange(of: following) { _, enabled in
        if enabled { restoring = nil; room.readingPosition = nil }
      }
      .onRelayCommand { action in
        if action == .replyStart, let target = replyStart.target { jumpToReply(target) }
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
      .onScrollGeometryChange(for: Bool.self) { geo in
        geo.visibleRect.minY <= 0 && geo.visibleRect.height > 0
      } action: { _, atTop in
        guard atTop, start > 0, !following, restoring == nil, room.searchJump == nil else { return }
        earlier(start)
      }
      .onScrollPhaseChange { _, phase, context in
        scrolling = phase == .interacting || phase == .decelerating
        if scrolling { steppedTo = nil; restoring = nil }
        if scrolling || phase == .idle && context.geometry.atTranscriptEnd {
          following = searchEnd == nil && context.geometry.atTranscriptEnd
        }
      }
      .onScrollGeometryChange(for: Bool.self) { geo in
        geo.atTranscriptEnd
      } action: { _, atEnd in
        if scrolling || atEnd { following = searchEnd == nil && atEnd }
      }
      .overlay(alignment: .bottom) {
        if !following {
          let paper = Color(nsColor: .textBackgroundColor)
          LinearGradient(colors: [paper.opacity(0), paper], startPoint: .top, endPoint: .bottom)
            .frame(height: 36).padding(.bottom, bottomInset)
            .modifier(TranscriptScrollerInset()).allowsHitTesting(false)
        }
      }
      .overlay(alignment: .bottom) {
        TranscriptJumpButtons(
          tracker: replyStart, following: following, bottomInset: bottomInset,
          jumpToReply: jumpToReply, latest: latest)
      }
      .onChange(of: room.discussion.lines.last?.id) { _, new in
        guard new != nil, let line = room.discussion.lines.last else { return }
        if line.followUpTo != nil && line.regarding != nil { return }
        if line.speaker == "我" && line.regarding == nil {
          steppedTo = nil
          restoring = nil
          following = true
          searchEnd = nil
          historyStart = ResponseGroup.pageStart(rows, before: rows.count)
        }
        if following { position.scrollTo(edge: .bottom) }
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
          following = false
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
  @State private var dropping = false
  @State private var previewing = false
  @State private var opening = true
  @FocusState private var editing: Bool
  private var paper: Color { Color(nsColor: .textBackgroundColor) }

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
    } else if !room.notice.isEmpty {
      Text(room.notice).font(.callout).foregroundStyle(.secondary)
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
        .background((enabled ? Color.accentColor : Color.primary.opacity(0.3)), in: Circle())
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
        .modifier(ReplyFileLinks(roots: room.independent?.roots ?? []))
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
              : "输入问题，或用 @ 点名",
            text: $room.input, axis: .vertical
          )
          .font(.system(size: 15)).lineLimit(2...7).textFieldStyle(.plain).focused($editing)
          .padding(.horizontal, 6)
          .onSubmit { if !room.mentionKey(36) { room.send() } }
          HStack(spacing: 6) {
            attachButton
            Spacer(minLength: 0)
            sendKey
          }
        }
        .padding(10).padding(.top, 4)
        .background {
          let shape = RoundedRectangle(cornerRadius: 21, style: .continuous)
          shape.fill(paper)
            .shadow(color: .black.opacity(0.065), radius: 14, y: 2)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.10)))
            .onTapGesture { editing = true }
        }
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
  let sideBySide: Bool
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
      if room.pair != nil {
        Text("接着两边的对话聊").font(.system(size: 23, weight: .semibold))
        VStack(spacing: 7) {
          Text(room.discussion.sharing
            ? "两边各自保留原对话。问其中一方时，会带上另一方在这里的新回复。"
            : "两边各自保留原对话。共享已关闭，新的问答不会互传。")
          if room.discussion.sharing {
            Text("要分享旧消息，回到原对话按 \(shortcut.title)，选好后点「添加到群聊」。")
          }
        }.font(.system(size: 14)).multilineTextAlignment(.center).lineSpacing(4)
          .foregroundStyle(.secondary).padding(.horizontal, 24)
      } else {
        Text("从一个问题开始").font(.system(size: 23, weight: .semibold))
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  var body: some View {
    ZStack(alignment: .bottom) {
      if room.discussion.lines.isEmpty {
        empty.padding(.bottom, composerHeight)
      } else {
        TranscriptViewport(resizing: resizing,
          content: RoomTranscript(composerHeight: composerHeight, room: room, sideBySide: sideBySide))
      }
      RoomComposer(room: room) { height in
        if abs(composerHeight - height) > 0.5 { composerHeight = height }
      }
    }.background(paper)
  }
}
