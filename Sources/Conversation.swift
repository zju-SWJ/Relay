import AppKit
import UniformTypeIdentifiers
import SwiftUI

private let conversationInset: CGFloat = 40
private let replySurfaceOutset: CGFloat = 16
private let cardOuterInset: CGFloat = conversationInset - replySurfaceOutset
private let paper = Color(nsColor: .textBackgroundColor)

private extension Participant {
  var accentColor: Color { self == .gpt ? .blue : .purple }
}

private extension View {
  func floatingCapsule() -> some View {
    background(.regularMaterial, in: Capsule())
      .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
      .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
  }
}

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

// Match controls outside the scrollable content to the transcript's usable width.
private struct TranscriptScrollerInset: ViewModifier {
  @State private var style = NSScroller.preferredScrollerStyle

  func body(content: Content) -> some View {
    let width = NSScroller.scrollerWidth(for: .regular, scrollerStyle: style)
    content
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

  private struct IconKey: Hashable {
    let target: Participant
    let delivered: Bool
  }

  private static let icons: [IconKey: NSImage] = {
    var map = [IconKey: NSImage]()
    let size = NSSize(width: 16, height: 17)
    for target in Participant.allCases {
      for delivered in [false, true] {
        let img = NSImage(size: size, flipped: true) { rect in
          guard let cg = NSGraphicsContext.current?.cgContext else { return false }
          cg.translateBy(x: rect.width / 2, y: rect.height / 2)
          let scale = rect.height / 48
          cg.scaleBy(x: scale, y: scale)
          let tint: CGColor? = delivered ? nil : NSColor.black.cgColor
          RelayMark.draw(in: cg, side: target == .gpt ? .left : .right, tint: tint)
          return true
        }
        img.isTemplate = !delivered
        map[IconKey(target: target, delivered: delivered)] = img
      }
    }
    return map
  }()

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
    let icon = Self.icons[IconKey(target: receipt.target, delivered: receipt.delivered)]
    Button {
      showing.toggle()
    } label: {
      Group {
        if let icon {
          Image(nsImage: icon)
            .renderingMode(receipt.delivered ? .original : .template)
            .foregroundStyle(Color.secondary.opacity(0.65))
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
  @State private var hovering = false
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .frame(width: composerButtonSize, height: composerButtonSize)
      .background(Color.primary.opacity(configuration.isPressed ? 0.10 : (hovering ? 0.055 : 0)), in: Circle())
      .contentShape(Circle())
      .onHover { hovering = $0 }
  }
}

private struct ReplyMeta: View {
  let setting: String?
  let regarding: String?
  var body: some View {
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

struct ReplyHeader: View {
  let model: Participant
  let setting: String?
  var regarding: String? = nil

  var body: some View {
    HStack(spacing: 9) {
      Face(model: model)
      Text(model.rawValue).font(.system(size: 15, weight: .semibold))
      ReplyMeta(setting: setting, regarding: regarding)
    }
  }
}

private struct SegmentBoundsKey<ID: Hashable>: PreferenceKey {
  static var defaultValue: [ID: Anchor<CGRect>] { [:] }
  static func reduce(value: inout [ID: Anchor<CGRect>], nextValue: () -> [ID: Anchor<CGRect>]) {
    value.merge(nextValue(), uniquingKeysWith: { _, new in new })
  }
}

private extension View {
  func slidingSegment<ID: Hashable>(_ id: ID) -> some View {
    anchorPreference(key: SegmentBoundsKey<ID>.self, value: .bounds) { [id: $0] }
  }
}

private struct SlidingCapsuleTrack<ID: Hashable, Content: View>: View {
  let selection: ID
  var padding: CGFloat = 3
  var height: CGFloat? = nil
  var floating = false
  var trackFill: Color = Color.primary.opacity(0.055)
  var trackBorder: Color = Color.primary.opacity(0.08)
  var thumbTint: Color? = nil
  var thumbBorder: Color = Color.primary.opacity(0.08)
  var thumbBorderWidth: CGFloat = 1
  @ViewBuilder let content: () -> Content
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private var motion: Animation? {
    reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)
  }

  var body: some View {
    HStack(spacing: 2) {
      content()
    }
    .padding(padding)
    .frame(height: height)
    .backgroundPreferenceValue(SegmentBoundsKey<ID>.self) { anchors in
      GeometryReader { proxy in
        if let anchor = anchors[selection] {
          let rect = proxy[anchor]
          Capsule()
            .fill(paper)
            .overlay {
              Capsule().fill((thumbTint ?? .clear).opacity(thumbTint == nil ? 0 : 0.10))
            }
            .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
            .overlay {
              Capsule().strokeBorder(thumbBorder, lineWidth: thumbBorderWidth)
            }
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
            .animation(motion, value: selection)
            .allowsHitTesting(false)
        }
      }
    }
    .background(trackFill, in: Capsule())
    .background {
      if floating {
        Capsule().fill(.regularMaterial)
          .shadow(color: .black.opacity(0.10), radius: 8, y: 2)
      }
    }
    .overlay(Capsule().strokeBorder(trackBorder))
    .animation(motion, value: selection)
  }
}

private struct DualReplyHeader: View {
  let room: Room
  let group: ResponseGroup
  let questionID: UUID
  let selected: Participant
  let onSelect: (Participant) -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private enum PeerStatus: String {
    case choice = "等你选择"
    case paused = "已暂停"
    case running = "正在回复"
    case unseen = "有新回复"
    case none = ""
  }

  private func status(for candidate: Participant) -> PeerStatus {
    guard candidate != selected else { return .none }
    if let slot = group.waiting[candidate] {
      if slot.choice != nil { return .choice }
      if slot.paused != nil { return .paused }
      return .running
    }
    return room.hasUnseenReply(candidate, for: questionID) ? .unseen : .none
  }

  private func segment(_ candidate: Participant) -> some View {
    let active = candidate == selected
    let state = status(for: candidate)
    let label = state.rawValue
    let tip = active
      ? candidate.rawValue
      : (label.isEmpty
        ? "切换到 \(candidate.rawValue)"
        : "\(candidate.rawValue) · \(label)，点击切换")
    return Button {
      onSelect(candidate)
    } label: {
      HStack(spacing: 6) {
        Face(model: candidate, size: 16)
          .opacity(active ? 1 : 0.72)
        Text(candidate.rawValue)
          .font(.system(size: 13.5, weight: active ? .semibold : .regular))
          .foregroundStyle(active ? Color.primary : Color.secondary)
        switch state {
        case .choice:
          Image(systemName: "questionmark.bubble.fill")
            .font(.system(size: 10)).foregroundStyle(.orange)
        case .paused:
          Image(systemName: "exclamationmark.circle.fill")
            .font(.system(size: 11)).foregroundStyle(.orange)
        case .running:
          PulsingRunningDot(animating: !reduceMotion, size: 6.5)
        case .unseen:
          Circle().fill(Color.accentColor).frame(width: 6.5, height: 6.5)
        case .none:
          EmptyView()
        }
      }
      .padding(.horizontal, 10)
      .frame(height: 28)
      .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .slidingSegment(candidate)
    .accessibilityLabel(label.isEmpty ? candidate.rawValue : "\(candidate.rawValue)，\(label)")
    .accessibilityAddTraits(active ? .isSelected : [])
    .help(tip)
  }

  var body: some View {
    let answer = group.answer(selected)
    let slot = group.waiting[selected]
    HStack(spacing: 10) {
      SlidingCapsuleTrack(
        selection: selected, padding: 2.5,
        thumbBorder: selected.accentColor.opacity(0.45), thumbBorderWidth: 1.2
      ) {
        ForEach(Participant.allCases, id: \.self) { segment($0) }
      }
      ReplyMeta(setting: answer?.setting ?? slot?.setting, regarding: answer?.regarding)
    }
  }
}

// Observe only the pending answer. Full Markdown and formula layout runs once on completion.
struct StreamingBody: View {
  let slot: Pending
  @State private var width: CGFloat = 0
  @State private var splitter = StreamingMarkdown.Incremental()
  var body: some View {
    let text = slot.preview
    if !text.isEmpty {
      let parts = splitter.split(text)
      VStack(alignment: .leading, spacing: 14) {
        ForEach(parts.stable.indices, id: \.self) { i in
          ResponseBody(text: parts.stable[i], streaming: true, cache: false).equatable()
        }
        if !parts.tail.isEmpty {
          if parts.openFence || parts.tail.count >= 1500 || StreamingMarkdown.hasTable(parts.tail) {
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

private struct MessageActions: View {
  let line: DiscussionLine
  var separate = false
  @Environment(\.messageHover) private var hover
  @State private var copied = false
  private var hovered: Bool { hover?.hovered ?? false }

  var body: some View {
    HStack(spacing: 7) {
      if separate { Text("隔离").help("发送时未附带群聊记录") }
      if !line.text.isEmpty || !line.quotes.isEmpty {
        Button {
          copied = copyMessageText(line.includingQuote)
        } label: {
          Image(systemName: copied ? "checkmark" : "square.on.square")
            .frame(width: 22, height: 22).contentShape(Rectangle())
        }.buttonStyle(.plain).help("复制原文").accessibilityLabel("复制原文")
          .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.2))
            copied = false
          }
      }
      MessageTime(date: line.addedAt)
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
            Capsule().fill(quote.author.accentColor).frame(width: 3)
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
  let turnNumber: Int?
  @Environment(\.colorScheme) private var scheme
  @State private var expanded = false
  @State private var measuredFoldable: Bool?

  private var foldable: Bool {
    measuredFoldable ?? QuestionCollapse.likelyLong(line.text)
  }
  private var folded: Bool { foldable && !expanded }

  private var questionText: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(verbatim: line.text).textSelection(.enabled).lineSpacing(4)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: Bool.self) { QuestionCollapse.shouldFold($0.size.height) } action: {
          if measuredFoldable != $0 { measuredFoldable = $0 }
        }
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
  private var isolated: Bool { line.sharingAtSend == false }

  private var questionFooter: some View {
    HStack(spacing: 10) {
      if let turnNumber {
        Text("第 \(turnNumber) 轮").monospacedDigit()
      }
      if turnNumber != nil && line.addedAt != nil {
        Spacer(minLength: 10)
      }
      MessageTime(date: line.addedAt)
    }
    .font(.system(size: 11))
    .foregroundStyle(.secondary.opacity(0.85))
    .lineLimit(1)
    .frame(height: 16)
  }

  var body: some View {
    let hasBubble = !line.text.isEmpty || !line.quotes.isEmpty
    let hasFooter = turnNumber != nil || line.addedAt != nil
    let bubbleFill = isolated
      ? Color.orange.opacity(scheme == .dark ? 0.24 : 0.13)
      : Color.blue.opacity(scheme == .dark ? 0.23 : 0.10)
    VStack(alignment: .trailing, spacing: 6) {
      if let files = line.files, !files.isEmpty {
        AttachmentStrip(files: files)
      }
      if hasBubble {
        let bubble = RoundedRectangle(cornerRadius: 18)
        BubbleWidth {
          VStack(alignment: .leading, spacing: 5) {
            ForEach(line.quotes, id: \.self) { quote in
              QuoteCard(quote: quote, jump: { room.searchJump = quote.sourceID })
            }
            if !line.text.isEmpty { questionText }
            if hasFooter { questionFooter }
          }
        }
        .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, hasFooter ? 8 : 10)
        .background(bubbleFill, in: bubble)
        .overlay {
          if room.searchMatch == line.id {
            bubble.strokeBorder(Color.accentColor, lineWidth: 1.5).allowsHitTesting(false)
          } else if isolated {
            bubble.strokeBorder(Color.orange.opacity(scheme == .dark ? 0.42 : 0.30), lineWidth: 1)
              .allowsHitTesting(false)
          }
        }
        .help(isolated ? "隔离模式发送 · 未共享双方记录" : "")
      } else if hasFooter {
        questionFooter
      }
      if unconfirmed {
        Text("送达未确认 · 暂不共享").font(.caption).foregroundStyle(.secondary)
      }
    }
    .padding(.bottom, 16 + replyBorderInset)
    .accessibilityHint(Text(verbatim: [turnNumber.map { "第 \($0) 轮" }, line.questionMode].compactMap { $0 }.joined(separator: " · ")))
    .containerRelativeFrame(.horizontal, alignment: .trailing) { width, _ in questionWidth(in: width) }
    .frame(maxWidth: .infinity, alignment: .trailing)
    .padding(.trailing, -replySurfaceOutset)
    .onChange(of: room.searchMatch == line.id, initial: true) { _, matched in
      if matched { expanded = true }
    }
  }
}

private struct AnswerRow: View {
  let line: DiscussionLine
  var showHeader = true

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if showHeader, let model = Participant(rawValue: line.speaker) {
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
  var hasTurnNumber = false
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

  func participant(for lineID: UUID) -> Participant? {
    if first?.id == lineID, let first { return Participant(rawValue: first.speaker) }
    if second?.id == lineID, let second { return Participant(rawValue: second.speaker) }
    for (model, lines) in additions where lines.contains(where: { $0.id == lineID }) {
      return model
    }
    return nil
  }

  var isDual: Bool { models.count == 2 }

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
      group.hasTurnNumber = line.turnNumber != nil
      group.firstReply = line.firstReply
      rows.append(group)
    }
    return rows
  }
}

private struct ReplySurface: ViewModifier {
  private static let geminiTint = Color(red: 0.44, green: 0.39, blue: 0.98)
  private static let cardShape = RoundedRectangle(cornerRadius: 16, style: .continuous)
  let model: Participant?
  let receipt: Receipt?
  @Environment(\.colorScheme) private var scheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var fill: Color {
    switch model {
    case .gpt: Color.primary.opacity(scheme == .dark ? 0.048 : 0.030)
    case .gemini: Self.geminiTint.opacity(scheme == .dark ? 0.095 : 0.046)
    case nil: .clear
    }
  }

  private var border: Color {
    guard let receipt else { return .clear }
    return model == .gemini
      ? Self.geminiTint.opacity(receipt.delivered ? 0.16 : 0.32)
      : Color.primary.opacity(receipt.delivered ? 0.105 : 0.24)
  }

  private func surfaceLayer<V: View>(_ view: V) -> some View {
    view
      .padding(.horizontal, -replySurfaceOutset).padding(.vertical, -replyBorderInset)
      .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: model)
      .accessibilityHidden(true).allowsHitTesting(false)
  }

  func body(content: Content) -> some View {
    content
      .background {
        if model != nil { surfaceLayer(Self.cardShape.fill(fill)) }
      }
      .overlay {
        if let receipt {
          surfaceLayer(
            Self.cardShape.strokeBorder(
              border,
              style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: receipt.delivered ? [] : [4, 4])
            ))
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
      || view.host.rootView.scrollState !== content.scrollState {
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
  let scrollState: TranscriptScrollState
  var body: some View {
    // Scroll position and paging change more often than the underlying conversation.
    TranscriptRows(room: room, scrollState: scrollState,
      rows: ResponseGroup.make(room.discussion.lines, pending: room.pending),
      turnNumbers: room.discussion.turnNumbers())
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

private enum TranscriptSpace { case content }

// Keep transient scroll state and static content-space frames out of TranscriptRows.body
// so trackpad flicks never trigger full-transcript SwiftUI diffs or per-row geometry queries.
@Observable final class TranscriptScrollState {
  @ObservationIgnored var scrolling = false
  @ObservationIgnored var visibleMinY: CGFloat = 0
  @ObservationIgnored var rowFrames = [ResponseGroup.ID: CGRect]()
  private(set) var following = true
  private(set) var scrolledDown = false
  private(set) var composerHeight: CGFloat = 0
  private(set) var latestRequest = 0

  var shouldFollowBottom: Bool { following && !scrolling }

  func setFollowing(_ value: Bool) {
    if following != value { following = value }
  }

  func setComposerHeight(_ value: CGFloat) {
    if abs(composerHeight - value) > 0.5 { composerHeight = value }
  }

  func requestLatest() {
    latestRequest &+= 1
  }

  func updateVisibleTop(_ minY: CGFloat) {
    visibleMinY = minY
    let down = minY > 24
    if scrolledDown != down { scrolledDown = down }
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

private struct TranscriptJumpButton: View {
  let icon: String
  let title: String
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    Button(action: action) {
      Image(systemName: icon)
        .font(.system(size: 13.5, weight: .medium))
        .foregroundStyle(Color.primary.opacity(hovering ? 0.95 : 0.78))
        .frame(width: 34, height: 34)
        .background(Color.primary.opacity(hovering ? 0.05 : 0), in: Circle())
        .background(.regularMaterial, in: Circle())
        .overlay(Circle().strokeBorder(Color.primary.opacity(0.08)))
        .shadow(color: .black.opacity(0.10), radius: 8, y: 2)
        .contentShape(Circle())
    }.buttonStyle(.plain)
      .onHover { hovering = $0 }
      .help(title).accessibilityLabel(title)
  }
}

private struct TranscriptTopJumpButton: View {
  let scrollState: TranscriptScrollState
  let hasEarlier: Bool
  let jumpToTop: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let visible = hasEarlier || scrollState.scrolledDown
    Group {
      if visible {
        TranscriptJumpButton(icon: "arrow.up", title: "回到对话顶部", action: jumpToTop)
          .transition(.opacity.combined(with: .scale(scale: 0.9)))
      }
    }
    .padding(.top, 10)
    .modifier(TranscriptScrollerInset())
    .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: visible)
  }
}

private struct TranscriptRows: View {
  let room: Room
  let scrollState: TranscriptScrollState
  let rows: [ResponseGroup]
  let turnNumbers: [UUID: Int]
  @State private var position = ScrollPosition(idType: ResponseGroup.ID.self)
  @State private var historyStart: Int?
  @State private var searchEnd: Int?
  @State private var restoring: ReadingPosition?
  @State private var pendingJump: (id: ResponseGroup.ID, token: UUID)?
  @State private var steppedTo: UUID?
  @State private var stepBadge: (text: String, token: UUID)?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private var composerHeight: CGFloat { scrollState.composerHeight }
  private func jumpClearance(for id: ResponseGroup.ID) -> CGFloat {
    switch id {
    case .message: 8
    case .replies: replyBorderInset + 10
    }
  }
  private struct ScrollSample: Equatable {
    let bucket: Int
    let atTop: Bool
    let atEnd: Bool
  }
  private var updateHeight: CGFloat { room.discussion.unreadFollowUps?.first == nil ? 0 : 24 }
  private var bottomInset: CGFloat { composerHeight + updateHeight }

  @ViewBuilder private func footer(
    _ line: DiscussionLine?, latest: DiscussionLine? = nil, receipt: Receipt?, separate: Bool = false,
    hasTurnNumber: Bool = false
  ) -> some View {
    if let line {
      HStack {
        MessageActions(line: latest ?? line, separate: separate)
        ReplyDetails(context: (latest?.report ?? line.report)?.context, room: room, line: line,
          questionHasTurnNumber: hasTurnNumber)
        Spacer(minLength: 8)
        if let receipt {
          ReceiptButton(receipt: receipt, supplement: latest != nil, room: room)
        }
      }.frame(height: 26)
    } else {
      Color.clear.frame(height: 0)
    }
  }
  @ViewBuilder private func column(_ model: Participant, group: ResponseGroup, showHeader: Bool = true) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      let updates = group.additions[model] ?? []
      if let answer = group.answer(model) {
        AnswerRow(line: answer, showHeader: showHeader)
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
      if let slot = group.waiting[model] {
        LiveActivity(room: room, model: model, slot: slot, showHeader: showHeader)
          .id(slot.token)
      }
    }
  }
  private func switchReply(to target: Participant, for questionID: UUID) {
    guard let group = rows.first(where: { $0.id == .replies(questionID) }), group.isDual else { return }
    let current = room.activeReply(in: group)
    guard current != target else {
      room.clearUnseenReply(target, for: questionID)
      return
    }
    let rowID = ResponseGroup.ID.replies(questionID)
    let frame = scrollState.rowFrames[rowID]
    let scrolledPastTop = frame.map { scrollState.visibleMinY > $0.minY + 4 } ?? false
    // Prevent BottomAnchor from jumping to the end of a tall completed or already-streamed reply.
    let targetHasContent = group.answer(target) != nil || !(group.waiting[target]?.preview.isEmpty ?? true)
    if scrolledPastTop || targetHasContent {
      scrollState.setFollowing(false)
    }
    restoring = nil
    room.selectReply(target, for: questionID)
    if scrolledPastTop, let frame {
      position.scrollTo(y: max(0, frame.minY - jumpClearance(for: rowID)))
    }
  }
  @ViewBuilder private func reply(_ model: Participant, in group: ResponseGroup, dualQuestionID: UUID? = nil) -> some View {
    let answer = group.answer(model)
    let latest = group.additions[model]?.last
    // The outline and mascot always describe the same delivery, including follow-ups.
    let receipt = (latest ?? answer).flatMap { room.receipt(for: $0) }
    VStack(alignment: .leading, spacing: 10) {
      if let dualQuestionID {
        DualReplyHeader(room: room, group: group, questionID: dualQuestionID, selected: model) {
          switchReply(to: $0, for: dualQuestionID)
        }
      }
      column(model, group: group, showHeader: dualQuestionID == nil)
      footer(answer, latest: latest, receipt: receipt, separate: group.separate,
        hasTurnNumber: group.hasTurnNumber)
        .id(model)
    }.replySurface(model, receipt: receipt)
      .modifier(MessageHover())
  }
  @ViewBuilder private func replies(_ group: ResponseGroup) -> some View {
    if case .message = group.id, let line = group.first {
      let receipt = room.receipt(for: line)
      VStack(alignment: .leading, spacing: 10) {
        AnswerRow(line: line).searchHighlight(room.searchMatch == line.id)
        footer(line, receipt: receipt, hasTurnNumber: false)
      }.replySurface(Participant(rawValue: line.speaker), receipt: receipt)
        .modifier(MessageHover())
    } else if case .replies(let questionID) = group.id, let selected = room.activeReply(in: group) {
      reply(selected, in: group, dualQuestionID: group.isDual ? questionID : nil)
    }
  }
  private func earlier(_ start: Int) {
    guard start > 0, start < rows.count else { return }
    scrollState.setFollowing(false)
    let nextStart = ResponseGroup.pageStart(rows, before: start)
    historyStart = nextStart
    let currentEnd = searchEnd ?? rows.count
    let maxWindow = 48
    if currentEnd - nextStart > maxWindow {
      let trimmed = min(rows.count, nextStart + maxWindow)
      searchEnd = trimmed < rows.count ? trimmed : nil
    }
    position.scrollTo(id: rows[start].id, anchor: .top)
  }
  private func clearNavigation() {
    steppedTo = nil
    restoring = nil
    pendingJump = nil
  }

  private func syncFollowing(atEnd: Bool) {
    let nextFollowing = searchEnd == nil && atEnd
    scrollState.setFollowing(nextFollowing)
    if nextFollowing {
      restoring = nil
      room.readingPosition = nil
    }
  }

  private func restoredY(for place: ReadingPosition, in frame: CGRect) -> CGFloat {
    max(0, frame.minY + min(place.offset, max(0, frame.height - 24)))
  }

  private func jumpToTop() {
    guard !rows.isEmpty else { return }
    clearNavigation()
    scrollState.setFollowing(false)
    if (historyStart ?? 0) > 0 {
      let next = ResponseGroup.pageEnd(rows, from: 0)
      searchEnd = next < rows.count ? next : nil
      historyStart = 0
      DispatchQueue.main.async { position.scrollTo(edge: .top) }
    } else {
      position.scrollTo(edge: .top)
    }
  }

  private func latest() {
    clearNavigation()
    room.readingPosition = nil
    scrollState.setFollowing(true)
    if searchEnd != nil {
      searchEnd = nil
      historyStart = ResponseGroup.pageStart(rows, before: rows.count)
    }
    position.scrollTo(edge: .bottom)
  }

  @discardableResult
  private func showPage(at index: Int, backward: Bool = false) -> Bool {
    scrollState.setFollowing(false)
    if let currentStart = historyStart {
      let currentEnd = searchEnd ?? rows.count
      if index >= currentStart && index < currentEnd { return false }
    }
    let nextEnd: Int?
    let nextStart: Int
    if backward {
      let end = min(rows.count, index + 2)
      nextEnd = end < rows.count ? end : nil
      nextStart = min(index, ResponseGroup.pageStart(rows, before: end))
    } else {
      let end = ResponseGroup.pageEnd(rows, from: index)
      nextEnd = end < rows.count ? end : nil
      nextStart = min(max(0, index - 1), ResponseGroup.pageStart(rows, before: end))
    }
    let changed = historyStart != nextStart || searchEnd != nextEnd
    searchEnd = nextEnd
    historyStart = nextStart
    if changed { scrollState.rowFrames.removeAll() }
    return changed
  }

  private func showStepBadge(_ text: String) {
    let token = UUID()
    stepBadge = (text, token)
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) {
      if stepBadge?.token == token { stepBadge = nil }
    }
  }

  private func jumpTo(_ id: UUID, backward: Bool = false, announce: Bool = false, reader: ScrollViewProxy) {
    guard let index = rows.firstIndex(where: { $0.contains(id) }) else { return }
    let row = rows[index]
    var scrollToRow = false
    if case .replies(let questionID) = row.id, let model = row.participant(for: id) {
      if row.isDual { room.selectReply(model, for: questionID) }
      scrollToRow = row.answer(model)?.id == id
    }
    let wasSettling = pendingJump != nil
    restoring = nil
    pendingJump = nil
    steppedTo = row.first?.speaker == "我" ? id : nil
    if announce, let line = row.first, let turn = line.turnNumber ?? turnNumbers[line.id] {
      let total = max(turn, turnNumbers.values.max() ?? turn)
      showStepBadge("第 \(turn) / \(total) 轮")
    }
    let pageChanged = showPage(at: index, backward: backward)
    let destination = row.id
    if scrollToRow || destination == .message(id) {
      let frame = scrollState.rowFrames[destination]
      if let frame {
        position.scrollTo(y: max(0, frame.minY - jumpClearance(for: destination)))
      }
      if pageChanged || wasSettling || frame == nil {
        let token = UUID()
        pendingJump = (destination, token)
        DispatchQueue.main.async { attemptJump() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
          if pendingJump?.token == token { pendingJump = nil }
        }
      }
    } else {
      DispatchQueue.main.async {
        reader.scrollTo(id, anchor: UnitPoint(x: 0.5, y: 0.14))
      }
    }
  }

  @ViewBuilder private func rowView(_ group: ResponseGroup, isLast: Bool) -> some View {
    if case .message = group.id, let line = group.first, line.speaker == "我" {
      let unconfirmed = room.discussion.unconfirmed.contains(line.id)
        && !room.pending.values.contains { $0.question.line.id == line.id && $0.paused == nil }
      QuestionRow(room: room, line: line, unconfirmed: unconfirmed,
        turnNumber: line.turnNumber ?? turnNumbers[line.id])
    } else {
      replies(group).padding(.bottom, isLast ? replyBorderInset + 8 : messageGap)
    }
  }

  private func attemptJump() {
    guard let target = pendingJump, let frame = scrollState.rowFrames[target.id] else { return }
    let targetY = max(0, frame.minY - jumpClearance(for: target.id))
    if abs(scrollState.visibleMinY - targetY) > 1 {
      position.scrollTo(y: targetY)
    }
  }

  private func attemptRestore() {
    guard let place = restoring, composerHeight > 0, let frame = scrollState.rowFrames[place.row] else {
      return
    }
    let targetY = restoredY(for: place, in: frame)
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
          rowView(group, isLast: end == rows.count && group.id == rows.last?.id)
            .onGeometryChange(for: CGRect.self) { proxy in
              proxy.frame(in: .named(TranscriptSpace.content)).integral
            } action: { frame in
              scrollState.rowFrames[group.id] = frame
              if restoring?.row == group.id { attemptRestore() }
              if pendingJump?.id == group.id { attemptJump() }
            }
            .onDisappear { scrollState.rowFrames.removeValue(forKey: group.id) }
            .id(group.id)
        }
        if end < rows.count {
          Button("显示后续消息") {
            let next = ResponseGroup.pageEnd(rows, from: end)
            searchEnd = next < rows.count ? next : nil
            position.scrollTo(id: rows[end].id, anchor: .top)
          }.buttonStyle(.plain).foregroundStyle(.secondary)
            .padding(.bottom, messageGap)
        }
      }.scrollTargetLayout().font(.system(size: 15))
        .frame(maxWidth: .infinity).padding(.horizontal, conversationInset)
        .padding(.top, start > 0 ? 52 : 24)
        .coordinateSpace(name: TranscriptSpace.content)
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
        guard action == .previous || action == .next else { return }
        let forward = action == .next
        let anchor = steppedTo.map(ResponseGroup.ID.message)
          ?? (scrollState.following ? nil : scrollState.readingPosition(at: scrollState.visibleMinY)?.row)
          ?? room.readingPosition?.row
        if let id = ResponseGroup.adjacentQuestion(rows, from: anchor, forward: forward) {
          jumpTo(id, backward: !forward, announce: true, reader: reader)
        } else if forward {
          latest()
          showStepBadge("已到最新消息")
        } else {
          showStepBadge("已是第 1 轮")
        }
      }
      .onChange(of: room.searchJump, initial: true) { _, id in
        guard let id else { return }
        room.searchJump = nil
        jumpTo(id, reader: reader)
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
        if let place = restoring, let frame = scrollState.rowFrames[place.row],
          abs(minY - restoredY(for: place, in: frame)) <= 4
        {
          restoring = nil
        }
        if scrollState.scrolling || sample.atEnd {
          syncFollowing(atEnd: sample.atEnd)
        }
        if sample.atTop && !old.atTop, start > 0, scrollState.scrolling, !scrollState.following,
          restoring == nil, pendingJump == nil, room.searchJump == nil {
          earlier(start)
        }
      }
      .onScrollPhaseChange { _, phase, context in
        let active = phase == .interacting || phase == .decelerating
        scrollState.scrolling = active
        if active { clearNavigation() }
        let atEnd = context.geometry.atTranscriptEnd
        if active || (phase == .idle && atEnd) {
          syncFollowing(atEnd: atEnd)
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
      .overlay(alignment: .top) {
        TranscriptTopJumpButton(scrollState: scrollState, hasEarlier: start > 0, jumpToTop: jumpToTop)
      }
      .overlay(alignment: .topLeading) {
        Group {
          if let badge = stepBadge {
            Text(badge.text)
              .font(.system(size: 12, weight: .medium))
              .monospacedDigit()
              .foregroundStyle(.secondary)
              .padding(.horizontal, 11).frame(height: 28)
              .floatingCapsule()
              .transition(.opacity.combined(with: .scale(scale: 0.94)))
          }
        }
        .padding(.top, 13)
        .padding(.leading, cardOuterInset + 4)
        .allowsHitTesting(false)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: stepBadge?.token)
      }
      .onChange(of: scrollState.latestRequest) { _, _ in
        latest()
      }
      .onChange(of: room.discussion.lines.last?.id) { _, new in
        guard new != nil, let line = room.discussion.lines.last else { return }
        if line.followUpTo != nil && line.regarding != nil { return }
        if line.speaker == "我" && line.regarding == nil {
          clearNavigation()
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
          .modifier(TranscriptScrollerInset())
          .padding(.bottom, composerHeight + 6)
      }
  }
  @ViewBuilder private var updates: some View {
    if let id = room.discussion.unreadFollowUps?.first {
      HStack(spacing: 8) {
        Button("查看原回答的新补充") {
          restoring = nil
          scrollState.setFollowing(false)
          if let latest = room.discussion.lines.last(where: { $0.questionID == id && $0.followUpTo != nil }),
            let model = Participant(rawValue: latest.speaker) {
            room.selectReply(model, for: id)
          }
          let target = ResponseGroup.ID.replies(id)
          if let index = rows.firstIndex(where: { $0.id == target }) {
            if let end = searchEnd, index >= end {
              searchEnd = nil
              historyStart = max(0, index - 1)
            } else {
              historyStart = min(historyStart ?? 0, max(0, index - 1))
            }
          }
          DispatchQueue.main.async { position.scrollTo(id: target, anchor: .bottom) }
          dismissUpdate(id)
        }.buttonStyle(.link)
        Button { dismissUpdate(id) } label: { Image(systemName: "xmark") }
          .buttonStyle(.plain).accessibilityLabel("忽略补充提示")
      }
      .font(.callout)
      .padding(.horizontal, 12).frame(height: 28)
      .floatingCapsule()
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
        SlidingCapsuleTrack(
          selection: target, padding: 2.5,
          thumbBorder: target.accentColor.opacity(0.45), thumbBorderWidth: 1.2
        ) {
          ForEach(Participant.allCases, id: \.self) { model in
            let selected = model == target
            Button {
              target = model
            } label: {
              HStack(spacing: 5) {
                Face(model: model, size: 15).opacity(selected ? 1 : 0.72)
                Text(model.rawValue)
                  .font(.system(size: 13, weight: selected ? .semibold : .regular))
                  .foregroundStyle(selected ? Color.primary : Color.secondary)
              }
              .padding(.horizontal, 10)
              .frame(height: 26)
              .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .slidingSegment(model)
            .accessibilityLabel("查看发给 \(model.rawValue) 的共享记录")
            .accessibilityAddTraits(selected ? .isSelected : [])
          }
        }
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
  let scrollState: TranscriptScrollState
  let onHeight: (CGFloat) -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorScheme) private var scheme
  @State private var dropping = false
  @State private var previewing = false
  @State private var opening = true
  @State private var headerWidth: CGFloat = 0
  @FocusState private var editing: Bool
  private var isolated: Bool { !room.discussion.sharing }

  private var sendHint: String? {
    if room.incompleteAddress && room.suggestion == nil {
      return "请补全 @GPT 或 @Gemini，删除 @ 可问两位。"
    }
    if room.suggestion == nil && !room.input.isEmpty
      && room.recipients.contains(where: { room.pending[$0] != nil })
    {
      return room.pending.count == 1 && room.explicitRecipients.isEmpty
        ? "还有一位正在回复，可以先 @ 另一位。" : "请等本轮回复后再发送。"
    }
    return nil
  }

  private func dismissNotice(_ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: "xmark").font(.system(size: 11, weight: .medium))
        .foregroundStyle(.secondary).frame(width: 20, height: 20).contentShape(Rectangle())
    }.buttonStyle(.plain).help("忽略提示").accessibilityLabel("忽略提示")
  }

  @ViewBuilder private var statusBar: some View {
    if let sendHint {
      floatingPill { Text(sendHint).font(.callout).foregroundStyle(.secondary) }
    } else if !room.interruptedTargets.isEmpty {
      floatingPill {
        HStack(spacing: 8) {
          Text(room.notice).font(.callout).foregroundStyle(.secondary).lineLimit(1)
          if room.interruptedTargets.count == 1, let target = room.interruptedTargets.first {
            Button("重发给 \(target.rawValue)") { room.resendInterrupted([target]) }
              .buttonStyle(.link).font(.callout)
          } else {
            Button("重发给双方") { room.resendInterrupted() }.buttonStyle(.link).font(.callout)
            ForEach(room.interruptedTargets, id: \.self) { target in
              Button("仅 \(target.rawValue)") { room.resendInterrupted([target]) }
                .buttonStyle(.link).font(.callout)
            }
          }
          dismissNotice(room.dismissInterrupted)
        }
      }
    } else if !room.notice.isEmpty {
      floatingPill {
        HStack(spacing: 8) {
          Text(room.notice).font(.callout).foregroundStyle(.secondary)
          dismissNotice { room.notice = "" }
        }
      }
    }
  }
  private func recipientSegment(
    _ target: Participant?, selected: Bool
  ) -> some View {
    let title = target?.rawValue ?? "全部"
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
      .contentShape(Capsule())
    }.buttonStyle(.plain)
      .slidingSegment(target)
      .accessibilityLabel("发送给 " + title)
      .accessibilityAddTraits(selected ? .isSelected : [])
      .help(tip)
  }
  private var recipientPicker: some View {
    let explicit = room.explicitRecipients
    let single = explicit.count == 1 ? explicit.first : nil
    let ring = single?.accentColor
    return SlidingCapsuleTrack(
      selection: single, padding: 3, height: composerHeaderHeight, floating: true,
      thumbBorder: ring.map { $0.opacity(0.45) } ?? Color.primary.opacity(0.08),
      thumbBorderWidth: ring == nil ? 1 : 1.25
    ) {
      recipientSegment(nil, selected: single == nil)
      recipientSegment(.gpt, selected: single == .gpt)
      recipientSegment(.gemini, selected: single == .gemini)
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

  private func sharingSegment(_ title: String, value: Bool, hint: String) -> some View {
    let selected = room.discussion.sharing == value
    return Button {
      setSharing(value)
    } label: {
      Text(title)
        .font(.system(size: 13, weight: selected ? .medium : .regular))
        .foregroundStyle(selected ? Color.primary : Color.secondary)
        .padding(.horizontal, 11)
        .frame(height: 30)
        .contentShape(Capsule())
    }.buttonStyle(.plain)
      .slidingSegment(value)
      .accessibilityLabel(title)
      .accessibilityAddTraits(selected ? .isSelected : [])
      .help(hint)
  }

  private var sharingSwitch: some View {
    let on = room.discussion.sharing
    return SlidingCapsuleTrack(
      selection: on, padding: 3, height: composerHeaderHeight, floating: true,
      trackFill: on ? Color.primary.opacity(0.055) : Color.orange.opacity(0.07),
      trackBorder: on ? Color.primary.opacity(0.08) : Color.orange.opacity(0.20),
      thumbTint: on ? nil : .orange,
      thumbBorder: on ? Color.primary.opacity(0.08) : Color.orange.opacity(0.55),
      thumbBorderWidth: on ? 1 : 1.25
    ) {
      sharingSegment("共享", value: true,
        hint: "共享对话记录，两位模型可以看到彼此的回答。右键可预览共享记录。")
      sharingSegment("隔离", value: false,
        hint: "隔离对话记录，提问时不附带另一方的消息。切回共享后下次提问会补发。")
    }
    .popover(isPresented: $previewing, arrowEdge: .bottom) {
      SharingPreview(discussion: room.discussion,
        target: room.explicitRecipients == [.gemini] ? .gemini : .gpt)
        .modifier(ReplyFileLinks(roots: room.independent.roots))
    }
    .contextMenu {
      Button("共享预览…") { previewing = true }
    }
  }
  private var latestButton: some View {
    TranscriptJumpButton(icon: "arrow.down", title: "回到最新消息") {
      scrollState.requestLatest()
    }
    .transition(.opacity.combined(with: .scale(scale: 0.9)))
  }
  private var composerHeader: some View {
    let centered = headerWidth == 0 || headerWidth >= 520
    return HStack(spacing: 10) {
      sharingSwitch
      recipientPicker
      Spacer(minLength: 0)
      if !centered, !scrollState.following { latestButton }
    }
    .padding(.horizontal, 4)
    .overlay(alignment: .center) {
      if centered, !scrollState.following { latestButton }
    }
    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { headerWidth = $0 }
    .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: scrollState.following)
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

  private func floatingPill<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    content().padding(.horizontal, 12).padding(.vertical, 6).floatingCapsule()
  }

  private var composer: some View {
    let boxShape = RoundedRectangle(cornerRadius: 21, style: .continuous)
    return VStack(alignment: .leading, spacing: 10) {
      statusBar
      if let model = room.waitingForChoice,
        let request = room.activeChoice(for: model)
      {
        ChoiceCard(room: room, model: model, request: request).id(request.prompt.id)
      }
      if !room.fileProblem.isEmpty {
        floatingPill {
          HStack {
            Text(room.fileProblem).font(.callout).foregroundStyle(.red)
            Button { room.fileProblem = "" } label: { Image(systemName: "xmark") }
              .buttonStyle(.plain).accessibilityLabel("关闭附件提示")
          }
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
          boxShape.fill(paper)
            .overlay {
              if isolated {
                boxShape.fill(Color.orange.opacity(scheme == .dark ? 0.065 : 0.032))
              }
            }
            .shadow(
              color: isolated
                ? Color.orange.opacity(scheme == .dark ? 0.20 : 0.15)
                : .black.opacity(0.11),
              radius: 18, y: 4)
            .overlay(
              boxShape.strokeBorder(
                isolated
                  ? Color.orange.opacity(scheme == .dark ? 0.68 : 0.60)
                  : Color.primary.opacity(0.12),
                lineWidth: isolated ? 1.75 : 1
              )
            )
            .onTapGesture { editing = true }
        }
        .contentShape(boxShape)
        .onDrop(of: [UTType.fileURL, .image], isTargeted: $dropping) { providers in
          editing = true
          return room.dropAttachments(providers)
        }
        .overlay {
          if dropping {
            boxShape.stroke(Color.accentColor, lineWidth: 2).allowsHitTesting(false)
          }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isolated)
      }
      .overlay(alignment: .topLeading) { candidates }
    }
    .frame(maxWidth: .infinity)
    .padding(.horizontal, cardOuterInset)
    .padding(.bottom, 16).padding(.top, 6)
    .modifier(TranscriptScrollerInset())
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
  @State private var scrollState = TranscriptScrollState()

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
        empty.padding(.bottom, scrollState.composerHeight)
      } else {
        TranscriptViewport(resizing: resizing,
          content: RoomTranscript(room: room, scrollState: scrollState))
      }
      RoomComposer(room: room, scrollState: scrollState) { height in
        scrollState.setComposerHeight(height)
      }
    }.background(paper)
  }
}
