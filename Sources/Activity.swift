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

  static func codex(_ item: JSON) -> Self? {
    switch item["type"] as? String {
    case "reasoning": return .thinking
    case "agentMessage", "plan": return .writing
    case "commandExecution": return .running
    case "fileChange": return .editing
    case "webSearch": return .searching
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

  static func time(_ seconds: TimeInterval, live: Bool = false) -> String {
    let s = max(0, seconds)
    if s < 60 {
      if live { return "\(Int(s)) 秒" }
      return s < 0.1 ? "<0.1 秒" : String(format: "%.1f 秒", s)
    }
    let total = Int(s)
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

struct ReplyTime: View {
  let report: RunReport
  @State private var visible = false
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
    let time = RunReport.time(report.seconds)
    Button {
      visible.toggle()
    } label: {
      HStack(spacing: 4) {
        Image(systemName: "clock").font(.system(size: 11))
        Text(time).monospacedDigit()
      }.font(.system(size: 12)).foregroundStyle(.secondary)
        .frame(minHeight: 24).contentShape(Rectangle())
    }.buttonStyle(.plain).fixedSize().help("回答耗时 " + time + "，点击查看详情").accessibilityLabel("耗时 " + time + "，查看详情")
      .popover(isPresented: $visible) {
        VStack(alignment: .leading, spacing: 9) {
          HStack {
            Text("总耗时")
            Spacer()
            Text(time)
          }.fontWeight(.medium)
          Text("从发送到收到回复，包含中途等待。").font(.callout).foregroundStyle(.secondary)
          if let c = report.context {
            Divider()
            Text(c.input == nil ? "上下文 · 最近一次上报" : "上下文 · 按最近一次调用估算")
              .font(.callout).foregroundStyle(.secondary)
            Text("\(c.used.formatted()) / \(c.capacity.formatted()) tokens")
            if c.input != nil {
              Divider()
              Text("最近一次调用的 token 用量").font(.callout).foregroundStyle(.secondary)
              value("输入", c.input)
              value("其中缓存命中", c.cached)
              value("输出", c.output)
              value("其中推理", c.reasoning)
            }
          }
        }.monospacedDigit().padding(16).frame(width: 273)
      }
  }
}

struct LiveActivity: View {
  let model: Participant
  let slot: Pending
  var body: some View {
    HStack(spacing: 7) {
      Face(model: model, size: 16)
      Text(model.rawValue).fontWeight(.medium)
      Text(slot.phase.rawValue).foregroundStyle(.secondary)
      TimelineView(.periodic(from: .now, by: 1)) { _ in
        Text(RunReport.time(slot.elapsed, live: true)).monospacedDigit().foregroundStyle(.secondary)
      }
    }.font(.system(size: 13)).fixedSize()
  }
}
