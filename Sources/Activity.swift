import AppKit
import QuartzCore
import SwiftUI

// Only report events belonging to the current turn. Never retain tool arguments or reasoning text.
enum ActivityPhase: String {
  case sending = "发送中"
  case waiting = "等待回复"
  case thinking = "思考中"
  case writing = "正在回复"
  case running = "正在运行命令"
  case editing = "正在修改文件"
  case reading = "正在读取文件"
  case searching = "正在搜索"
  case tools = "正在使用工具"
  case compacting = "正在整理上下文"
  case asking = "等你选择"

  var activityLabel: String? {
    switch self {
    case .running: return "运行命令"
    case .editing: return "修改文件"
    case .reading: return "读取文件"
    case .searching: return "搜索"
    case .tools: return "使用工具"
    case .compacting: return "整理上下文"
    case .sending, .waiting, .thinking, .writing, .asking: return nil
    }
  }

  static func codex(_ item: JSON) -> Self? {
    switch item["type"] as? String {
    case "reasoning": return .thinking
    case "agentMessage", "plan": return .writing
    case "commandExecution": return .running
    case "fileChange": return .editing
    case "webSearch": return .searching
    case "imageGeneration", "imageView": return .tools
    case "contextCompaction": return .compacting
    case "mcpToolCall", "dynamicToolCall", "collabAgentToolCall", "subAgentActivity": return .tools
    default: return nil
    }
  }
  static func gemini(_ update: JSON) -> Self? {
    switch update["sessionUpdate"] as? String {
    case "agent_thought_chunk": return .thinking
    case "agent_message_chunk": return .writing
    case "tool_call", "tool_call_update":
      if let status = update["status"] as? String, ["completed", "failed"].contains(status) {
        return .waiting
      }
      // ACP may send progress-only deltas without repeating the tool kind.
      if update["sessionUpdate"] as? String == "tool_call_update", update["kind"] == nil { return nil }
      switch update["kind"] as? String {
      case "execute": return .running
      case "edit": return .editing
      case "read": return .reading
      case "search": return .searching
      default: return .tools
      }
    default: return nil
    }
  }
}

struct ContextSample: Codable, Equatable {
  let used: Int
  let capacity: Int
  var compactionLimit: Int?
  let input, cached, output, reasoning: Int?
  init?(used: Int?, capacity: Int?, last: JSON = [:]) {
    guard let used, let capacity, used >= 0, capacity > 0 else { return nil }
    self.used = used
    self.capacity = capacity
    input = last["inputTokens"] as? Int
    cached = last["cachedInputTokens"] as? Int
    output = last["outputTokens"] as? Int
    reasoning = last["reasoningOutputTokens"] as? Int
  }
}

struct RunReport: Codable {
  let seconds: TimeInterval
  let context: ContextSample?

  static func time(_ seconds: TimeInterval) -> String {
    let total = Int(max(0, seconds))
    if total < 60 { return "\(total) 秒" }
    if total >= 3600 { return "\(total / 3600) 小时 \(total / 60 % 60) 分" }
    return "\(total / 60) 分 \(total % 60) 秒"
  }
}

// Process stream events on the job's serial reader, coalescing repeated text deltas
// before they reach the main thread.
struct ActivityFeed {
  var phase: ActivityPhase?
  var context: ContextSample?
  var onChange: ((ActivityPhase) -> Void)?
  mutating func update(_ next: ActivityPhase?) {
    guard let next, phase != next else { return }
    phase = next
    onChange?(next)
  }
  mutating func codex(_ method: String, _ params: JSON) {
    switch method {
    case "item/started":
      if let item = params["item"] as? JSON { update(ActivityPhase.codex(item)) }
    case "item/completed":
      if let item = params["item"] as? JSON, let kind = ActivityPhase.codex(item), kind == phase {
        update(.waiting)
      }
    case "item/agentMessage/delta": update(.writing)
    case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta": update(.thinking)
    case "thread/tokenUsage/updated":
      guard let data = params["tokenUsage"] as? JSON, let last = data["last"] as? JSON,
        let sample = ContextSample(
          used: last["totalTokens"] as? Int,
          capacity: data["modelContextWindow"] as? Int, last: last)
      else { return }
      context = sample
    default: break
    }
  }
  mutating func gemini(_ event: JSON) {
    update(ActivityPhase.gemini(event))
    if event["sessionUpdate"] as? String == "usage_update",
      let sample = ContextSample(used: event["used"] as? Int, capacity: event["size"] as? Int)
    {
      context = sample
    }
  }
}

private struct ContextUsage: View {
  let sample: ContextSample
  let geminiSession: String?
  @State private var historicalLimit: Int?
  @State private var checked = false

  var body: some View {
    let limit = sample.compactionLimit ?? historicalLimit
    VStack(alignment: .leading, spacing: 9) {
      if let limit {
        HStack {
          Text("上下文 · 自动压缩阈值")
          Spacer()
          Text((Double(sample.used) / Double(limit)).formatted(.percent.precision(.fractionLength(1))))
        }.font(.callout).foregroundStyle(.secondary)
        Text("\(sample.used.formatted()) / \(limit.formatted()) tokens")
      } else if geminiSession != nil && !checked {
        Text("上下文 · 正在读取压缩阈值").font(.callout).foregroundStyle(.secondary)
        Text("\(sample.used.formatted()) tokens")
      } else {
        Text(geminiSession != nil ? "上下文窗口 · 压缩阈值未知" :
          (sample.input == nil ? "上下文窗口 · 最近一次上报" : "上下文 · 按最近一次调用估算"))
          .font(.callout).foregroundStyle(.secondary)
        Text("\(sample.used.formatted()) / \(sample.capacity.formatted()) tokens")
      }
    }.task(id: "\(sample.used)-\(sample.capacity)-\(geminiSession ?? "")") {
      historicalLimit = nil
      checked = false
      guard sample.compactionLimit == nil, let geminiSession else { return }
      let value = await Task.detached(priority: .userInitiated) { [sample] in
        GeminiContext.limit(session: geminiSession, sample: sample, latest: false)
      }.value
      guard !Task.isCancelled else { return }
      historicalLimit = value
      checked = true
    }
  }
}

struct ReplyDetails: View {
  let context: ContextSample?
  let room: Room
  let line: DiscussionLine
  @Environment(\.messageHover) private var hover
  private var hovered: Bool { hover?.hovered ?? false }
  @State private var minutes = "60"
  private var scheduled: FollowUp? { room.followUps.first { $0.answer == line.id } }
  private var canSchedule: Bool {
    guard let model = Participant(rawValue: line.speaker),
      room.sessions[model] != nil, let id = line.questionID,
      room.pending[model]?.question.followUpTo != line.id else { return false }
    return room.discussion.lines.contains { $0.id == id && $0.turnNumber != nil }
  }
  @State private var visible = false
  private var parsedMinutes: Int? {
    let trimmed = minutes.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let n = Int(trimmed), (1...10080).contains(n) else { return nil }
    return n
  }
  private func schedule() {
    guard let n = parsedMinutes else { return }
    room.scheduleFollowUp(line, at: Date().addingTimeInterval(Double(n) * 60))
    visible = false
  }
  private func value(_ label: String, _ amount: Int?) -> some View {
    Group {
      if let amount {
        HStack {
          Text(label).foregroundStyle(.secondary)
          Spacer()
          Text(amount.formatted())
        }
      }
    }
  }
  var body: some View {
    if context != nil || scheduled != nil || canSchedule {
      Button {
        visible.toggle()
      } label: {
        HStack(spacing: 4) {
          if let scheduled {
            Image(systemName: "alarm")
            Text(scheduled.due, style: .time)
          } else {
            Image(systemName: "ellipsis")
          }
        }.font(.system(size: 12)).foregroundStyle(.secondary)
          .frame(minWidth: 24, minHeight: 24).contentShape(Rectangle())
      }.buttonStyle(.plain).fixedSize()
        .help(canSchedule ? "回答详情与定时跟进" : "查看上下文用量")
        .accessibilityLabel("回答详情")
        .opacity(hovered || visible || scheduled != nil ? 1 : 0)
        .allowsHitTesting(hovered || visible || scheduled != nil)
        .popover(isPresented: $visible) {
          VStack(alignment: .leading, spacing: 9) {
            if let c = context {
              ContextUsage(sample: c,
                geminiSession: line.speaker == Participant.gemini.rawValue ? room.sessions[.gemini] : nil)
              if c.input != nil {
                Divider()
                Text("最近一次调用的 token 用量").font(.callout).foregroundStyle(.secondary)
                value("输入", c.input)
                value("其中缓存命中", c.cached)
                value("输出", c.output)
                value("其中推理", c.reasoning)
              }
            }
            if canSchedule || scheduled != nil {
              if context != nil { Divider() }
              if let scheduled {
                Text("将在 " + scheduled.due.formatted(date: .abbreviated, time: .shortened) + " 跟进")
                Button("取消跟进") {
                  room.cancelFollowUp(line.id)
                  visible = false
                }
              } else {
                Text("定时跟进").fontWeight(.medium)
                Text("让 " + line.speaker + " 回原会话检查一次，结果补在这里。会使用模型额度。")
                  .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                  TextField("分钟", text: $minutes).frame(width: 62).onSubmit(schedule)
                  Text("分钟后")
                  Spacer()
                  Button("安排跟进", action: schedule).disabled(parsedMinutes == nil)
                }
              }
            }
          }.monospacedDigit().padding(16).frame(width: 273)
        }
    }
  }
}

private extension ActivityPhase {
  var icon: String {
    switch self {
    case .sending: return "arrow.up"
    case .waiting, .thinking: return "ellipsis"
    case .writing: return "text.alignleft"
    case .running: return "terminal"
    case .editing: return "pencil"
    case .reading: return "doc.text"
    case .searching: return "magnifyingglass"
    case .tools: return "wrench.and.screwdriver"
    case .compacting: return "text.justify"
    case .asking: return "questionmark.bubble"
    }
  }
}

private struct RecentActivities: View {
  let steps: [LivePhase.Step]
  @State private var expanded = false
  private let visibleCount = 4

  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      if steps.count > visibleCount {
        Button {
          expanded.toggle()
        } label: {
          HStack(spacing: 8) {
            Image(systemName: expanded ? "chevron.up" : "chevron.down").frame(width: 18)
            Text(expanded ? "收起" : "更早的动态（\(steps.count - visibleCount)）")
          }
        }.buttonStyle(.plain)
      }
      Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 7) {
        ForEach(steps.suffix(expanded ? steps.count : visibleCount)) { step in
          GridRow {
            Image(systemName: step.phase.icon).frame(width: 18).accessibilityHidden(true)
            Text(step.label)
            Text(String(format: "+%d:%02d", step.second / 60, step.second % 60))
              .monospacedDigit().font(.system(size: 12))
              .help("从本轮发送到观察到该动作的时间")
          }
        }
      }
    }.font(.system(size: 13)).foregroundStyle(.secondary)
  }
}

// Drive the pulse in Core Animation so a live reply never ticks SwiftUI's
// full-transcript ViewGraph at display refresh rate.
private struct PulsingPhaseIcon: NSViewRepresentable {
  let symbolName: String
  let animating: Bool

  final class IconView: NSImageView {
    private static let pulseKey = "relay.activity.pulse"
    private static let symbolConfig = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
    private var currentSymbol = ""
    private var shouldAnimate = false

    override init(frame frameRect: NSRect) {
      super.init(frame: frameRect)
      wantsLayer = true
      imageScaling = .scaleProportionallyDown
      imageAlignment = .alignCenter
      contentTintColor = .secondaryLabelColor
      setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }

    func configure(symbolName: String, animating: Bool) {
      if currentSymbol != symbolName {
        currentSymbol = symbolName
        image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
          .withSymbolConfiguration(Self.symbolConfig)
      }
      if shouldAnimate != animating {
        shouldAnimate = animating
        syncAnimation()
      }
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      syncAnimation()
    }

    private func syncAnimation() {
      wantsLayer = true
      guard let layer else { return }
      if shouldAnimate, window != nil {
        if layer.animation(forKey: Self.pulseKey) == nil {
          let pulse = CABasicAnimation(keyPath: "opacity")
          pulse.fromValue = 1.0
          pulse.toValue = 0.28
          pulse.duration = 0.75
          pulse.autoreverses = true
          pulse.repeatCount = .infinity
          pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
          pulse.isRemovedOnCompletion = false
          layer.add(pulse, forKey: Self.pulseKey)
        }
      } else {
        layer.removeAnimation(forKey: Self.pulseKey)
      }
    }
  }

  func makeNSView(context: Context) -> IconView {
    let view = IconView()
    view.configure(symbolName: symbolName, animating: animating)
    return view
  }

  func updateNSView(_ view: IconView, context: Context) {
    view.configure(symbolName: symbolName, animating: animating)
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView view: IconView, context: Context) -> CGSize? {
    CGSize(width: 18, height: 18)
  }

  static func dismantleNSView(_ view: IconView, coordinator: ()) {
    view.layer?.removeAllAnimations()
  }
}

// Update the elapsed-time text directly in AppKit so the 1 Hz counter does not
// invalidate the surrounding transcript's SwiftUI AttributeGraph every second.
private struct ElapsedTimeLabel: NSViewRepresentable {
  let token: UUID
  let elapsed: () -> TimeInterval

  private final class StaticField: NSTextField {
    override func invalidateIntrinsicContentSize() {}
  }

  final class ClockView: NSView {
    private let label = StaticField(labelWithString: "")
    private var timer: Timer?
    private var token: UUID?
    private var elapsed: (() -> TimeInterval)?
    private var cachedSize: CGSize = .zero

    override init(frame frameRect: NSRect) {
      super.init(frame: frameRect)
      label.font = .monospacedDigitSystemFont(ofSize: 14, weight: .regular)
      label.textColor = .secondaryLabelColor
      label.isBordered = false
      label.drawsBackground = false
      label.isEditable = false
      label.isSelectable = false
      label.lineBreakMode = .byClipping
      label.usesSingleLineMode = true
      addSubview(label)
    }
    required init?(coder: NSCoder) { nil }
    deinit { stop() }

    override var intrinsicContentSize: NSSize { cachedSize }

    override func layout() {
      super.layout()
      label.frame = bounds
    }

    func configure(token: UUID, elapsed: @escaping () -> TimeInterval) {
      self.elapsed = elapsed
      if self.token != token || label.stringValue.isEmpty {
        self.token = token
        refresh()
      }
      if window != nil && timer == nil { start() }
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if window != nil {
        refresh()
        start()
      } else {
        stop()
      }
    }

    func stop() {
      timer?.invalidate()
      timer = nil
    }

    private func start() {
      guard timer == nil else { return }
      let next = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
        self?.refresh()
      }
      next.tolerance = 0.2
      RunLoop.main.add(next, forMode: .common)
      timer = next
    }

    private func refresh() {
      guard let elapsed else { return }
      let text = RunReport.time(elapsed())
      guard label.stringValue != text else { return }
      label.stringValue = text
      let measured = label.cell?.cellSize(
        forBounds: NSRect(x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
      ) ?? label.fittingSize
      let size = CGSize(width: ceil(measured.width), height: ceil(measured.height))
      if size != cachedSize {
        cachedSize = size
        invalidateIntrinsicContentSize()
      }
    }
  }

  func makeNSView(context: Context) -> ClockView {
    let view = ClockView()
    view.configure(token: token, elapsed: elapsed)
    return view
  }

  func updateNSView(_ view: ClockView, context: Context) {
    view.configure(token: token, elapsed: elapsed)
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView view: ClockView, context: Context) -> CGSize? {
    view.intrinsicContentSize
  }

  static func dismantleNSView(_ view: ClockView, coordinator: ()) {
    view.stop()
  }
}

struct LiveActivity: View {
  let room: Room
  let model: Participant
  let slot: Pending
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var active: Bool { room.pending[model]?.token == slot.token }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if slot.question.followUpTo == nil {
        ReplyHeader(model: model, setting: slot.setting)
      } else {
        Label("定时跟进", systemImage: "alarm").font(.callout).foregroundStyle(.secondary)
      }
      if slot.paused == nil, !slot.pastActivities.isEmpty {
        RecentActivities(steps: slot.pastActivities).id(slot.token)
      }
      if slot.paused == nil {
        StreamingBody(slot: slot)
      }
      Group {
        if let message = slot.paused {
          Text(message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          HStack(spacing: 16) {
            if let failure = slot.resumeFailure {
              Button("重试 " + model.rawValue) { if active { room.retry(model) } }
                .help("仅向原会话重新发送这条问题")
              if failure.canFork {
                Button("从这里分支") { if active { room.retry(model, fork: true) } }
                  .help("带上已有记录，在新分支发送原问题。后续消息留在分支中，工作文件夹不变。")
              }
            }
            Button("关闭提示") { if active { room.skip(model) } }
          }.buttonStyle(.link)
        } else if let choice = slot.choice {
          Label(choice.prompt.permission == nil ? "等你选择" : "等你授权", systemImage: "hand.raised")
            .foregroundStyle(.secondary)
        } else {
          HStack(spacing: 8) {
            PulsingPhaseIcon(symbolName: slot.phase.icon, animating: !reduceMotion)
              .frame(width: 18, height: 18).accessibilityHidden(true)
            Text(slot.phase.rawValue)
            ElapsedTimeLabel(token: slot.token) { slot.elapsed }
            Button {
              guard active, room.pending[model]?.choice == nil else { return }
              room.stopJob(model)
            } label: {
              Image(systemName: "stop.circle")
                .font(.system(size: 16)).frame(width: 26, height: 26).contentShape(Rectangle())
            }.buttonStyle(.plain)
              .accessibilityLabel("停止 " + model.rawValue)
              .help("停止 " + model.rawValue + " 本轮回复")
          }.foregroundStyle(.secondary)
        }
      }.font(.system(size: 14))
    }.frame(maxWidth: .infinity, alignment: .leading)
  }
}
