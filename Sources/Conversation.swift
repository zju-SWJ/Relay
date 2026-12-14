import AppKit
import UniformTypeIdentifiers
import SwiftUI

private let questionMaxWidth: CGFloat = 892

private extension View {
  func conversationWidth() -> some View {
    frame(maxWidth: .infinity).padding(.horizontal, 40)
  }
}

// Match controls outside the scrollable content to the transcript's usable width.
private struct TranscriptScrollerInset: ViewModifier {
  @State private var style = NSScroller.preferredScrollerStyle

  func body(content: Content) -> some View {
    let inset = style == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: style) : 0
    content.padding(.trailing, inset)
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
    receipt.confirmed ? "\(name) 已收到" : "尚未确认 \(name) 收到"
  }
  private var detail: String {
    if supplement {
      return receipt.confirmed ? "\(name) 已回复带有最新补充的提问。" : "尚未确认 \(name) 收到最新补充。已送达的正文不会重复发送。"
    }
    if receipt.confirmed { return "\(name) 已回复包含这条消息全文的提问。" }
    if receipt.questionID != nil { return "提问中附有全文，尚未收到对应回复。" }
    if !room.discussion.sharing { return "共享已关闭。重新开启后，下次问 \(name) 时会附上这条回复。" }
    return "下次在群聊里问 \(name) 时，会附上这条消息的全文。"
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
          RelayMark.draw(in: cg, progress: 0, tint: receipt.confirmed ? nil : gray,
            single: receipt.target == .gpt ? .left : .right)
        }
      }.frame(width: 16, height: 17)
        .frame(width: 38, height: 26, alignment: .trailing).padding(.trailing, 3)
        .contentShape(Rectangle())
    }.buttonStyle(.plain)
      .accessibilityLabel(title)
      .help(title + "。 " + detail)
      .accessibilityHint("查看同步详情")
      .popover(isPresented: $showing, arrowEdge: .bottom) {
        VStack(alignment: .leading, spacing: 10) {
          Text(title).font(.headline)
          Text(detail).fixedSize(horizontal: false, vertical: true)
          if let id = receipt.questionID,
            let item = room.discussion.lines.first(where: { $0.id == id })
          {
            Divider()
            Text(receipt.confirmed ? "随这次提问送达" : "本次提问").font(.caption).foregroundStyle(.secondary)
            Text(verbatim: item.text).lineLimit(6).textSelection(.enabled)
          }
        }.frame(width: 270, alignment: .leading).padding(16)
      }
  }
}

private struct SharingGlyph: View, Animatable {
  var progress: CGFloat
  var animatableData: CGFloat {
    get { progress }
    set { progress = newValue }
  }

  var body: some View {
    Canvas { context, size in
      let ink = Color.primary.opacity(0.62).resolve(in: context.environment).cgColor
      context.withCGContext { cg in
        cg.translateBy(x: size.width / 2, y: size.height / 2)
        let scale = size.width / 86
        cg.scaleBy(x: scale, y: scale)
        RelayMark.draw(in: cg, progress: progress, tint: progress < 0.5 ? ink : nil)
      }
    }.frame(width: 32, height: 32).accessibilityHidden(true)
  }
}

private struct ComposerButtonStyle: ButtonStyle {
  @State private var hovering = false
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.frame(width: 46, height: 46)
      .background(Color.primary.opacity(configuration.isPressed ? 0.10 : (hovering ? 0.05 : 0)), in: Circle())
      .overlay(Circle().strokeBorder(Color.primary.opacity(0.11)))
      .contentShape(Circle())
      .onHover { hovering = $0 }
  }
}

extension View {
  @ViewBuilder func questionBorder(_ separate: Bool, radius: CGFloat) -> some View {
    if separate {
      self.overlay {
        RoundedRectangle(cornerRadius: radius)
          .strokeBorder(Color.blue.opacity(0.52), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
          .allowsHitTesting(false)
      }.accessibilityHint("分别问，发送时未附带群聊记录。")
        .help("分别问，发送时未附带群聊记录。")
    } else { self }
  }
}

struct ReplyHeader: View {
  let model: Participant
  let setting: String?
  var regarding: String?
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
    }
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

// Reuse TextKit's layout for preceding paragraphs while the answer grows.
private struct StreamingText: NSViewRepresentable {
  let text: String
  let width: CGFloat
  final class Coordinator {
    var previous = ""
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
    guard let storage = view.textStorage, state.previous != text else { return }
    let append = text.utf8.starts(with: state.previous.utf8)
    let suffix = append ? String(decoding: text.utf8.dropFirst(state.previous.utf8.count), as: UTF8.self) : text
    let part = NSAttributedString(string: suffix, attributes: state.attributes)
    if append { storage.append(part) } else { storage.setAttributedString(part) }
    state.previous = text
    view.invalidateIntrinsicContentSize()
  }
  func sizeThatFits(_ proposal: ProposedViewSize, nsView view: NSTextView, context: Context) -> CGSize? {
    guard let container = view.textContainer, let layout = view.layoutManager else { return nil }
    // SwiftUI probes several widths (including zero) for every HStack layout.
    // Typeset only for the measured column, never the probes.
    let offered = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? max(width, 1)
    guard width > 0 else { return CGSize(width: offered, height: 22) }
    if container.containerSize.width != width {
      container.containerSize = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
    }
    layout.ensureLayout(for: container)
    return CGSize(width: offered, height: ceil(layout.usedRect(for: container).height))
  }
}

private let messageGap: CGFloat = 34

extension EnvironmentValues {
  @Entry var messageHovered = false
}

private struct MessageHover: ViewModifier {
  @State private var hovered = false

  func body(content: Content) -> some View {
    content.environment(\.messageHovered, hovered)
      .contentShape(Rectangle())
      .onHover { hovered = $0 }
  }
}

private struct MessageActions: View {
  let line: DiscussionLine
  @Environment(\.messageHovered) private var hovered
  @State private var copied = false

  @ViewBuilder private var timestamp: some View {
    if let date = line.addedAt {
      Text(date, format: .verbatim(
        "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)",
        timeZone: .current, calendar: .current))
        .monospacedDigit()
        .help(date.formatted(date: .complete, time: .standard))
    }
  }

  var body: some View {
    HStack(spacing: 7) {
      if line.speaker == "我" { timestamp }
      if !line.text.isEmpty {
        Button {
          copied = copyMessageText(line.text)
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
      if line.speaker != "我" { timestamp }
    }
    .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
    .opacity(hovered ? 1 : 0).allowsHitTesting(hovered).accessibilityHidden(!hovered)
  }
}

private struct QuestionRow: View {
  let line: DiscussionLine
  let unconfirmed: Bool
  @Environment(\.colorScheme) private var scheme
  var body: some View {
    VStack(alignment: .trailing, spacing: 4) {
      if let files = line.files, !files.isEmpty {
        AttachmentStrip(files: files, independent: line.text.isEmpty && line.sharingAtSend == false)
      }
      if !line.text.isEmpty {
        Text(verbatim: line.text).textSelection(.enabled).lineSpacing(4)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 15).padding(.vertical, 11)
          .background(Color.blue.opacity(scheme == .dark ? 0.23 : 0.10), in: RoundedRectangle(cornerRadius: 18))
          .questionBorder(line.sharingAtSend == false, radius: 18)
          .padding(.leading, 44)
      }
      if unconfirmed {
        Text("送达未确认 · 暂不共享").font(.caption).foregroundStyle(.secondary)
      }
    }
    // Put the actions inside the existing gap so moving onto Copy keeps the row hovered.
    .frame(minWidth: 84, alignment: .trailing)
    .padding(.bottom, messageGap)
    .overlay(alignment: .bottomTrailing) {
      MessageActions(line: line).frame(height: messageGap)
    }
    .modifier(MessageHover())
    .frame(maxWidth: questionMaxWidth, alignment: .trailing)
    .frame(maxWidth: .infinity, alignment: .trailing)
  }
}

private struct AnswerRow: View {
  let line: DiscussionLine
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let model = Participant(rawValue: line.speaker) {
        ReplyHeader(model: model, setting: line.setting, regarding: line.regarding)
      }
      if !line.text.isEmpty { ResponseBody(text: line.text).equatable() }
      if let files = line.files, !files.isEmpty { AttachmentStrip(files: files, reply: true) }
    }.frame(maxWidth: .infinity, alignment: .leading)
  }
}

// Only the view groups by question. History and receipts keep their arrival order.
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
  var models: [Participant] {
    Participant.allCases.filter { answer($0) != nil || waiting[$0] != nil }
  }

  // Bound the initial render by both row count and text volume. Keep a question
  // with its answers even when a single response exceeds the page budget.
  static func pageStart(_ rows: [Self], before end: Int) -> Int {
    var i = end
    var bytes = 0
    while i > 0 && end - i < 24 && bytes < 12_000 {
      i -= 1
      let group = rows[i]
      bytes += (group.first?.text.utf8.count ?? 0) + (group.second?.text.utf8.count ?? 0)
      for line in group.additions.values.joined() { bytes += line.text.utf8.count }
    }
    if i < end, case let .replies(id) = rows[i].id {
      while i > 0 && rows[i].id != .message(id) { i -= 1 }
    }
    return i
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

private struct ReplyDivider: View {
  let separate: Bool
  let vertical: Bool
  var body: some View {
    let thickness: CGFloat = separate ? 7 : 1
    Group {
      if separate {
        Canvas { context, size in
          let length = vertical ? size.height : size.width
          var bricks = Path()
          for i in 0..<Int(ceil(length / 6)) {
            let offset: CGFloat = i.isMultiple(of: 2) ? 2 : 5
            for (start, end) in [(0.0, offset - 0.42), (offset + 0.42, thickness)] {
              let brick = CGRect(x: start, y: CGFloat(i) * 6, width: end - start, height: 4.7)
              let rect = vertical ? brick : CGRect(x: brick.minY, y: brick.minX, width: brick.height, height: brick.width)
              bricks.addRoundedRect(in: rect, cornerSize: CGSize(width: 0.8, height: 0.8))
            }
          }
          context.fill(bricks, with: .color(.primary.opacity(0.085)))
        }.clipped().accessibilityLabel("分别问")
      } else {
        Rectangle().fill(Color.primary.opacity(0.09)).accessibilityHidden(true)
      }
    }.frame(width: vertical ? thickness : nil, height: vertical ? nil : thickness)
      .allowsHitTesting(false)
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
    if view.host.rootView.sideBySide != content.sideBySide || view.host.rootView.room !== content.room {
      view.host.rootView = content
    }
    view.resizing = resizing
  }
  func sizeThatFits(_ proposal: ProposedViewSize, nsView: Viewport, context: Context) -> CGSize? {
    proposal.replacingUnspecifiedDimensions()
  }
}

private struct RoomTranscript: View {
  let room: Room
  let sideBySide: Bool
  var body: some View {
    // Scroll position and paging change more often than the underlying conversation.
    TranscriptRows(room: room, sideBySide: sideBySide,
      rows: ResponseGroup.make(room.discussion.lines, pending: room.pending))
  }
}

// During a width change AppKit can finish reflowing the document after SwiftUI
// applies its bottom anchor. Correct the final offset only when already following.
private struct BottomAnchor: NSViewRepresentable {
  let enabled: Bool
  final class Anchor: NSView {
    var enabled = false
    override func setFrameSize(_ newSize: NSSize) {
      let changed = frame.size != newSize
      super.setFrameSize(newSize)
      guard changed && enabled else { return }
      DispatchQueue.main.async { [weak self] in
        guard let self, enabled, frame.size == newSize, let scroll = enclosingScrollView,
          let document = scroll.documentView, document.isFlipped else { return }
        let clip = scroll.contentView
        let bottom = document.bounds.maxY - clip.bounds.height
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

private struct ComparisonColumn<Content: View, Footer: View>: View {
  let rowID: ResponseGroup.ID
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
    .modifier(MessageHover())
    .padding(.bottom, -footerOffset)
  }
}

// Only the answer crossing the top edge can offer a jump. Its content-space
// origin stays fixed while scrolling, including when two answers are stacked.
private enum TranscriptSpace { case content }

struct ReplyStart: PreferenceKey {
  static var defaultValue: CGFloat? { nil }
  static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
    if let next = nextValue() { value = next }
  }

  static func canJump(height: CGFloat, visibleTop: CGFloat) -> Bool {
    visibleTop > 24 && height - visibleTop > 48
  }
}

private struct TrackReplyStart: ViewModifier {
  @State private var start: CGFloat?

  func body(content: Content) -> some View {
    content.onGeometryChange(for: CGFloat?.self) { proxy in
      guard let viewport = proxy.bounds(of: .scrollView),
        ReplyStart.canJump(height: proxy.size.height, visibleTop: viewport.minY)
      else { return nil }
      return proxy.frame(in: .named(TranscriptSpace.content)).minY.rounded()
    } action: { start = $0 }
    .preference(key: ReplyStart.self, value: start)
  }
}

private struct TranscriptRows: View {
  let room: Room
  let sideBySide: Bool
  let rows: [ResponseGroup]
  @State private var position = ScrollPosition(idType: ResponseGroup.ID.self)
  @State private var following = true
  @State private var scrolling = false
  @State private var historyStart: Int?

  @ViewBuilder private func footer(_ line: DiscussionLine?, latest: DiscussionLine? = nil) -> some View {
    if let line {
      HStack {
        MessageActions(line: latest ?? line)
        if let report = latest?.report ?? line.report {
          ReplyDetails(context: report.context, room: room, line: line)
        }
        Spacer(minLength: 8)
        if let receipt = room.receipt(for: latest ?? line) {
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
        ForEach(updates) { update in
          if let date = update.addedAt {
            let setting = update.setting.flatMap { $0 == answer.setting ? nil : " · " + $0 } ?? ""
            Text("补充 · " + date.formatted(date: .abbreviated, time: .shortened) + setting)
              .font(.caption).foregroundStyle(.secondary)
          }
          if !update.text.isEmpty {
            ResponseBody(text: update.text).equatable()
          }
          if let files = update.files { AttachmentStrip(files: files, reply: true) }
        }
      }
      if let slot = group.waiting[model] { LiveActivity(room: room, model: model, slot: slot) }
    }
  }
  @ViewBuilder private func replies(_ group: ResponseGroup) -> some View {
    let models = group.models
    if case .message = group.id, let line = group.first {
      VStack(alignment: .leading, spacing: 10) {
        AnswerRow(line: line)
        footer(line)
      }.modifier(MessageHover()).modifier(TrackReplyStart())
    } else if sideBySide && models.count == 2 {
      HStack(alignment: .top, spacing: 64) {
        ForEach(models, id: \.self) { model in
          ComparisonColumn(rowID: group.id) {
            column(model, group: group)
          } footer: {
            if group.answer(model) != nil {
              footer(group.answer(model), latest: group.additions[model]?.last)
            }
          }
        }
      }
      .coordinateSpace(name: group.id)
      .overlay { ReplyDivider(separate: group.separate, vertical: true) }
      .modifier(TrackReplyStart())
    } else {
      VStack(alignment: .leading, spacing: 20) {
        ForEach(models, id: \.self) { model in
          if model != models.first { ReplyDivider(separate: group.separate, vertical: false) }
          VStack(alignment: .leading, spacing: 10) {
            column(model, group: group)
            footer(group.answer(model), latest: group.additions[model]?.last)
          }.modifier(MessageHover()).modifier(TrackReplyStart())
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
  private func jumpButton(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: icon).frame(width: 30, height: 30)
        .background(.regularMaterial, in: Circle())
        .shadow(color: .black.opacity(0.12), radius: 4, y: 1)
    }.buttonStyle(.plain).help(title).accessibilityLabel(title)
  }
  private var transcript: some View {
    let start = min(historyStart ?? ResponseGroup.pageStart(rows, before: rows.count), rows.count)
    return ScrollView {
      VStack(spacing: 0) {
        if start > 0 {
          Button("显示更早的消息") { earlier(start) }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .padding(.bottom, messageGap)
        }
        ForEach(rows.dropFirst(start)) { group in
          if case .message = group.id, let line = group.first, line.speaker == "我" {
            let unconfirmed = room.discussion.unconfirmed.contains(line.id) && !room.sending
              && !room.pending.values.contains { $0.question.line.id == line.id && $0.paused == nil }
            QuestionRow(line: line, unconfirmed: unconfirmed).id(group.id)
          } else {
            replies(group).padding(.bottom, messageGap).id(group.id)
          }
        }
      }.scrollTargetLayout().font(.system(size: 15))
        .conversationWidth()
        .padding(.top, 24).padding(.bottom, 1)
        .frame(maxWidth: .infinity)
        .coordinateSpace(name: TranscriptSpace.content)
        .background { BottomAnchor(enabled: following && !scrolling).allowsHitTesting(false) }
    }.defaultScrollAnchor(.bottom, for: .initialOffset)
      .defaultScrollAnchor(following ? .bottom : nil, for: .sizeChanges)
      .scrollPosition($position)
      .onAppear { if historyStart == nil { historyStart = start } }
      .onScrollGeometryChange(for: Bool.self) { geo in
        geo.visibleRect.minY <= 0 && geo.visibleRect.height > 0
      } action: { _, atTop in
        guard atTop, start > 0, !following else { return }
        earlier(start)
      }
      .onScrollPhaseChange { _, phase, context in
        scrolling = phase == .interacting || phase == .decelerating
        if scrolling || phase == .idle && context.geometry.contentSize.height - context.geometry.visibleRect.maxY <= 4 {
          following = context.geometry.contentSize.height - context.geometry.visibleRect.maxY <= 4
        }
      }
      .onScrollGeometryChange(for: Bool.self) { geo in
        geo.contentSize.height - geo.visibleRect.maxY <= 4
      } action: { _, atEnd in
        if scrolling || atEnd { following = atEnd }
      }
      .overlayPreferenceValue(ReplyStart.self, alignment: .bottom) { start in
        VStack(spacing: 6) {
          if let start {
            jumpButton("arrow.up", "回到本条回答开头") {
              following = false
              position.scrollTo(y: max(0, start - 12))
            }
          }
          if !following {
            jumpButton("arrow.down", "回到最新消息") {
              following = true
              position.scrollTo(edge: .bottom)
            }
          }
        }.padding(.bottom, 8).modifier(TranscriptScrollerInset())
      }
      .onChange(of: room.discussion.lines.last?.id) { _, new in
        guard new != nil, let line = room.discussion.lines.last else { return }
        if line.followUpTo != nil && line.regarding != nil { return }
        if line.speaker == "我" && line.regarding == nil {
          following = true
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
    VStack(spacing: 0) {
      transcript
      updates
    }
  }
  @ViewBuilder private var updates: some View {
    if let id = room.discussion.unreadFollowUps?.first {
      HStack {
        Button("查看原回答的新补充") {
          following = false
          let target = ResponseGroup.ID.replies(id)
          if let index = rows.firstIndex(where: { $0.id == target }) {
            historyStart = min(historyStart ?? 0, max(0, index - 1))
          }
          position.scrollTo(id: target, anchor: .bottom)
          dismissUpdate(id)
        }.buttonStyle(.link)
        Button { dismissUpdate(id) } label: { Image(systemName: "xmark") }
          .buttonStyle(.plain).accessibilityLabel("忽略补充提示")
      }.font(.callout)
    }
  }
}

struct RoomView: View {
  @Bindable var room: Room
  let sideBySide: Bool
  let resizing: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var dropping = false
  @FocusState var editing: Bool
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
        .foregroundStyle(paper).frame(width: 38, height: 38)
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
  private var sharingButton: some View {
    let on = room.discussion.sharing
    let hint = on
      ? "一起问。点击切换到分别问。"
      : "分别问。重新开启共享后，下次提问会补上此前未共享的消息。"
    return Button {
      room.toggleSharing()
      editing = true
    } label: {
      SharingGlyph(progress: on ? 1 : 0)
        .animation(reduceMotion ? nil : .linear(duration: 0.45), value: on)
    }.buttonStyle(ComposerButtonStyle()).help(hint).accessibilityLabel("共享对话")
      .accessibilityValue(on ? "已开启" : "已关闭").accessibilityHint(hint)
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
      Image(systemName: "paperclip").font(.system(size: 18))
        .foregroundStyle(.secondary)
    }.buttonStyle(ComposerButtonStyle()).accessibilityLabel("添加附件").help("添加图片或文件，也可以粘贴或拖入")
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
      if !room.attachments.isEmpty {
        AttachmentStrip(files: room.attachments, remove: room.removeAttachment)
        if room.pair != nil || room.attachments.contains(where: { !isChatImage($0) }) {
          Text(room.pair != nil ? "配对对话会附上本机文件路径" : "文档会附上本机文件路径")
            .font(.caption).foregroundStyle(.secondary)
        }
      }
      HStack(alignment: .bottom, spacing: 10) {
        attachButton.padding(.bottom, 8)
        sharingButton.padding(.bottom, 8)
        HStack(alignment: .bottom, spacing: 8) {
          TextField(
            room.pending.count == 2
              ? "可以先写下一句，不会自动发送"
              : (room.discussion.sharing ? "一起问，或用 @ 点名" : "分别问，或用 @ 点名"),
            text: $room.input, axis: .vertical
          )
          .font(.system(size: 15)).lineLimit(1...7).textFieldStyle(.plain).focused($editing)
          .padding(.vertical, 9)
          .onSubmit { if !room.mentionKey(36) { room.send() } }
          sendKey
        }.padding(12).padding(.leading, 6)
          .background(paper, in: RoundedRectangle(cornerRadius: 19, style: .continuous))
          .overlay(
            RoundedRectangle(cornerRadius: 19, style: .continuous).stroke(Color.primary.opacity(0.085))
          )
          .shadow(color: .black.opacity(0.055), radius: 12, y: 2)
          .overlay(alignment: .topLeading) { candidates }
      }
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
    .modifier(TranscriptScrollerInset())
    .padding(.bottom, 22).padding(.top, 6)
  }
  var body: some View {
    VStack(spacing: 0) {
      if room.discussion.lines.isEmpty { empty } else {
        TranscriptViewport(resizing: resizing, content: RoomTranscript(room: room, sideBySide: sideBySide))
      }
      composer
    }.frame(minWidth: 490, minHeight: 450).background(paper)
      .onAppear { editing = true }
      .onChange(of: editing, initial: true) { _, value in room.composing = value }
      .onDisappear { room.composing = false }
  }
}
