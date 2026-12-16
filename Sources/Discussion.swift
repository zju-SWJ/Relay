import Cocoa
import SwiftUI

enum Participant: String, CaseIterable, Codable {
  case gpt = "GPT"
  case gemini = "Gemini"
  var peer: Participant { self == .gpt ? .gemini : .gpt }
}

struct ReplyQuote: Codable, Hashable {
  let sourceID: UUID
  let author: Participant
  let text: String

  var reference: String {
    let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    return "【引用 \(author.rawValue) 的回答，仅供参考】\n" + lines.map { "> " + $0 }.joined(separator: "\n")
  }
}

extension Array where Element == ReplyQuote {
  func including(_ question: String) -> String {
    guard !isEmpty else { return question }
    return (map(\.reference) + (question.isEmpty ? [] : [question])).joined(separator: "\n\n")
  }
}

struct DiscussionLine: Identifiable, Codable {
  let id: UUID
  let speaker: String
  let text: String
  let regarding: String?
  let parallelID: UUID?
  var singleQuestionID: UUID?
  var choiceFor: UUID?
  var followUpTo: UUID?
  // Original send/receipt time. Imported excerpts and older records may lack it.
  var addedAt: Date?

  func promptHeading(_ label: String) -> String {
    guard let addedAt else { return "【\(label)】" }
    return "【\(label) · \(Question.timestamp(addedAt))】"
  }

  var questionID: UUID? { parallelID ?? singleQuestionID }
  let doubleQuestion: Bool
  let setting: String?
  var files: [URL]?
  var sharingAtSend: Bool?
  // Keep the first excerpt under the original archive key.
  private var quote: ReplyQuote?
  private var additionalQuotes: [ReplyQuote]?
  var quotes: [ReplyQuote] {
    get {
      guard let quote else { return [] }
      return [quote] + (additionalQuotes ?? [])
    }
    set {
      quote = newValue.first
      additionalQuotes = newValue.count > 1 ? Array(newValue.dropFirst()) : nil
    }
  }
  var includingQuote: String { quotes.including(text) }
  // Only questions actually sent with a round label have this field.
  var turnNumber: Int?
  var report: RunReport?
  // The question that carried this line to the other model and got a matching reply.
  var sentWith: UUID?
  init(
    _ speaker: String, _ text: String, regarding: String? = nil, parallelID: UUID? = nil,
    doubleQuestion: Bool = false, setting: String? = nil
  ) {
    id = UUID()
    self.speaker = speaker
    self.text = text
    self.regarding = regarding
    self.parallelID = parallelID
    self.doubleQuestion = doubleQuestion
    self.setting = setting
  }
}

struct Question {
  static func timestamp(_ date: Date) -> String {
    date.formatted(Date.ISO8601FormatStyle(timeZoneSeparator: .colon, timeZone: .current))
  }

  let target: Participant
  let marker: String
  let text: String
  let body: String
  var prompt: String { marker + "\n" + body }
  let shared: Set<UUID>
  let line: DiscussionLine
  let parallel: Bool
  let images: [URL]
  var followUpTo: UUID?
}

// Each participant sees the messages shared since their last confirmed reply.
// A late reply cannot acknowledge an overlapping question it never saw.
struct Discussion: Codable {
  var lines: [DiscussionLine]
  var unreadFollowUps: [UUID]?
  // A missing preference in an older archive means sharing was on.
  private var sharingEnabled: Bool?
  var sharing: Bool {
    get { sharingEnabled ?? true }
    set { sharingEnabled = newValue }
  }
  private(set) var unconfirmed = Set<UUID>()
  var hasContext: Bool { lines.contains { !unconfirmed.contains($0.id) } }
  func canContinue(_ targets: Set<Participant>) -> Bool {
    sharing ? hasContext : targets.allSatisfy { delivered[$0]?.isEmpty == false }
  }
  mutating func confirm(_ q: Question) { unconfirmed.remove(q.line.id) }
  mutating func discard(_ q: Question) {
    guard unconfirmed.remove(q.line.id) != nil else { return }
    lines.removeAll { $0.id == q.line.id }
  }
  private var delivered = [Participant: Set<UUID>]()
  // A discarded, unconfirmed send may have reached a client. Never reuse its number.
  private var lastIssuedTurn: Int?
  init(_ lines: [DiscussionLine]) { self.lines = lines }

  // Build 27 and earlier sent unnumbered questions. Keep their original ordering,
  // without assigning a round to imported excerpts or clarification answers.
  private func priorTurns() -> [UUID: Int] {
    var turns = [UUID: Int]()
    let linked = Set(lines.compactMap { $0.questionID ?? $0.choiceFor })
    for item in lines where item.speaker == "我" && item.regarding == nil {
      if let number = item.turnNumber {
        turns[item.id] = number
      } else if item.sharingAtSend != nil || item.doubleQuestion || linked.contains(item.id) {
        turns[item.id] = turns.count + 1
      }
    }
    return turns
  }

  struct HistoryEntry: Identifiable {
    let line: DiscussionLine
    let label: String
    let content: String
    var id: UUID { line.id }
    var quoted: String {
      let text = line.quotes.including(content)
      return line.promptHeading(label) + "\n> " + text.replacingOccurrences(of: "\n", with: "\n> ")
    }
  }

  struct SharedHistory {
    let unseen: Set<UUID>
    let blocks: [[HistoryEntry]]
    var text: String {
      blocks.map { $0.map(\.quoted).joined(separator: "\n") }.joined(separator: "\n\n")
    }
  }

  // Group only the outbound quotation. Keep the log and delivery receipts in arrival order.
  private static func quotedHistory(
    _ history: [DiscussionLine], unseen: Set<UUID>, turns: [UUID: Int]
  ) -> [[HistoryEntry]] {
    guard !unseen.isEmpty else { return [] }
    var children = [UUID: [DiscussionLine]]()
    var roots = [DiscussionLine]()
    for item in history {
      if let parent = item.questionID ?? item.choiceFor, turns[parent] != nil {
        if unseen.contains(item.id) { children[parent, default: []].append(item) }
      } else {
        roots.append(item)
      }
    }

    func quote(_ item: DiscussionLine, _ role: String, _ text: String) -> HistoryEntry {
      HistoryEntry(line: item, label: role, content: text)
    }
    func content(_ item: DiscussionLine) -> String {
      let paths = item.files.map { extraPaths($0, in: item.text) } ?? []
      return ([item.text] + paths).filter { !$0.isEmpty }.joined(separator: "\n")
    }
    var blocks = [[HistoryEntry]]()
    for item in roots {
      let replies = children[item.id] ?? []
      let missing = unseen.contains(item.id)
      guard missing || !replies.isEmpty else { continue }
      guard let turn = turns[item.id] else {
        let reference = item.regarding.map { "（回应" + $0 + "）" } ?? ""
        blocks.append([quote(item, item.speaker, reference + content(item))])
        continue
      }

      var parts = [HistoryEntry]()
      // A number alone is meaningful only if the recipient got the numbered question.
      if missing || item.turnNumber == nil {
        var original = missing ? content(item) : item.text
        if !missing, let files = item.files, !files.isEmpty {
          original += (original.isEmpty ? "" : "\n") + "附件：" + files.map(\.lastPathComponent).joined(separator: "、")
        }
        if original.isEmpty || ["@GPT", "@Gemini", "@GPT @Gemini"].contains(original) {
          original += "（请接着讨论）"
        }
        parts.append(quote(item, "第 \(turn) 轮 · 我的原问题", original))
      }
      for reply in replies {
        let role = reply.choiceFor == nil ? reply.speaker
          : (reply.speaker == "我" ? "我的选择" : "\(reply.speaker) 追问")
        let label = reply.followUpTo == nil ? role : role + " 补充"
        parts.append(quote(reply, "第 \(turn) 轮 · \(label)", content(reply)))
      }
      blocks.append(parts)
    }
    return blocks
  }

  private func catchUp(_ target: Participant, lines: [DiscussionLine], turns: [UUID: Int])
    -> SharedHistory
  {
    let known = delivered[target] ?? []
    let unseen = Set(lines.lazy.map(\.id).filter { !known.contains($0) })
    return SharedHistory(unseen: unseen, blocks: Self.quotedHistory(lines, unseen: unseen, turns: turns))
  }

  // Preview the next shared request without issuing a turn or marking anything delivered.
  func sharingPreview(for target: Participant) -> SharedHistory {
    catchUp(target, lines: lines.filter { !unconfirmed.contains($0.id) }, turns: priorTurns())
  }

  mutating func begin(_ targets: [Participant], _ input: String, explicit: Bool = true, files: [URL] = [], inlineImages: Bool = false, quotes: [ReplyQuote] = [])
    -> [Question]
  {
    let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
    let recipients = targets.map { "@" + $0.rawValue }.joined(separator: " ")
    var line = DiscussionLine(
      "我", explicit ? recipients + (text.isEmpty ? "" : " " + text) : text,
      doubleQuestion: targets.count == 2)
    // Allocate once per send, before splitting into per-model requests.
    let turns = sharing || lastIssuedTurn == nil ? priorTurns() : [:]
    let turn = (lastIssuedTurn ?? turns.values.max() ?? 0) + 1
    lastIssuedTurn = turn
    line.turnNumber = turn
    line.addedAt = Date()
    line.sharingAtSend = sharing
    line.quotes = quotes
    if !files.isEmpty { line.files = files }
    let images = inlineImages ? files.filter(isChatImage) : []
    let references = files.filter { !images.contains($0) }
    // Freeze both requests at send time. With sharing off, rely on each model's
    // own session and leave all unseen messages available for a later catch-up.
    let historyLines = sharing ? lines.filter { !unconfirmed.contains($0.id) } : []
    var request = text
    if text.isEmpty {
      if files.isEmpty {
        request = "你怎么看？请只发表看法，不执行操作。"
      } else {
        request = references.isEmpty ? "请直接看图描述可见内容，无需调用工具。" : "请查看附件。"
      }
    }
    request = quotes.including(request)
    if !references.isEmpty {
      request += "\n\n【本机文件】\n" + references.map(\.path).joined(separator: "\n")
    }
    let questions = targets.map { target -> Question in
      let marker = "【讨论 " + UUID().uuidString.prefix(8) + "】"
      let known = delivered[target] ?? []
      let records = catchUp(target, lines: historyLines, turns: turns)
      let history = records.text
      let shared = records.unseen.union([line.id])
      var body = ""
      if sharing && known.isEmpty {
        body = "这是我和 GPT、Gemini 的群聊。" + (targets.count == 2 ? "本轮同时问了双方。":"") + "\n"
      }
      if !history.isEmpty {
        body += "【群聊记录，仅供参考】\n" + history + "\n\n"
      }
      body += line.promptHeading("第 \(turn) 轮 · 我") + "\n"
      return Question(
        target: target, marker: String(marker), text: text, body: body + request, shared: shared,
        line: line, parallel: targets.count == 2, images: images)
    }
    unconfirmed.insert(line.id)
    lines.append(line)
    return questions
  }

  mutating func recordChoice(_ model: Participant, prompt: ChoicePrompt, answers: [String], for questionID: UUID) {
    var question = DiscussionLine(model.rawValue, prompt.question)
    var answer = DiscussionLine(
      "我", answers.isEmpty ? "已跳过" : answers.joined(separator: "、"), regarding: prompt.question)
    question.addedAt = prompt.receivedAt
    answer.addedAt = Date()
    question.choiceFor = questionID
    answer.choiceFor = questionID
    lines.append(contentsOf: [question, answer])
    delivered[model, default: []].formUnion([question.id, answer.id])
  }

  func didReceive(_ id: UUID, _ target: Participant) -> Bool {
    delivered[target]?.contains(id) == true
  }

  mutating func accept(_ question: Question, reply: String, setting: String? = nil, report: RunReport? = nil, files: [URL] = []) {
    var reply = reply
    var files = files
    if let anchor = question.followUpTo {
      guard let original = lines.first(where: { $0.id == anchor }),
        original.speaker == question.target.rawValue, original.questionID == question.line.id,
        original.followUpTo == nil else { return }
      let previous = [original] + lines.filter { $0.followUpTo == anchor }
      let known = Set(previous.flatMap { $0.files ?? [] })
      files.removeAll { known.contains($0) }
      reply = FollowUp.delta(reply, after: previous)
      guard !reply.isEmpty || !files.isEmpty else { return }
    }
    confirm(question)
    for index in lines.indices
    where lines[index].speaker == question.target.peer.rawValue
      && question.shared.contains(lines[index].id)
    {
      lines[index].sentWith = question.line.id
    }
    let late =
      lines.last(where: { $0.speaker == "我" && $0.regarding == nil })?.id != question.line.id
    var answer = DiscussionLine(
      question.target.rawValue, reply, regarding: late ? question.line.text : nil,
      parallelID: question.parallel ? question.line.id : nil, setting: setting)
    if !question.parallel { answer.singleQuestionID = question.line.id }
    answer.followUpTo = question.followUpTo
    answer.addedAt = Date()
    if question.followUpTo != nil && late {
      var unread = unreadFollowUps ?? []
      if !unread.contains(question.line.id) { unread.append(question.line.id) }
      unreadFollowUps = unread
    }
    answer.report = report
    if !files.isEmpty { answer.files = files }
    lines.append(answer)
    delivered[question.target, default: []].formUnion(question.shared)
    delivered[question.target, default: []].insert(answer.id)
  }
}

func hasMarker(_ turn: JSON, _ q: Question) -> Bool {
  (turn["items"] as? [JSON] ?? []).contains { item in
    item["type"] as? String == "userMessage"
      && (item["content"] as? [JSON] ?? []).compactMap { $0["text"] as? String }.joined().hasPrefix(
        q.marker)
  }
}
func codexReply(_ turns: [JSON], question: Question, outputs: ([JSON]) -> Void = { _ in }, activity: (ActivityPhase) -> Void = { _ in }) throws -> String? {
  // Match the submitted turn, not whichever agent message happens to be newest.
  for turn in turns.reversed() {
    let items = turn["items"] as? [JSON] ?? []
    let users = items.filter { $0["type"] as? String == "userMessage" }
    let prompts = users.map { item in
      (item["content"] as? [JSON] ?? []).compactMap { $0["text"] as? String }.joined()
    }
    guard prompts.contains(where: { $0.hasPrefix(question.marker) }) else { continue }
    guard prompts == [question.prompt] else { throw Fail("这轮还有其他输入，请在 Codex 核对回复。") }
    if turn["status"] as? String == "inProgress", let last = items.last {
      activity(last["completedAtMs"] as? Int == nil ? ActivityPhase.codex(last) ?? .waiting : .waiting)
    }
    switch turn["status"] as? String {
    // A separate app-server may report an active desktop turn as interrupted until it is flushed.
    case "failed": throw Fail("GPT 本轮已中断，请在 Codex 查看。")
    case "completed":
      outputs(items)
      return items.last {
        $0["type"] as? String == "agentMessage" && $0["phase"] as? String == "final_answer"
      }?["text"] as? String
    default: return nil
    }
  }
  return nil
}

func queueDiscussion(_ question: Question, pair: Pair) throws {
  guard question.target == .gpt else { throw Skip() }
  let process = Process()
  process.executableURL = URL(fileURLWithPath: cli)
  process.arguments = ["queue", "--thread", pair.thread, "--message", question.prompt]
  process.currentDirectoryURL = base
  process.standardError = FileHandle.nullDevice
  process.standardOutput = FileHandle.nullDevice
  try process.run()
  let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
  DispatchQueue.global().asyncAfter(deadline: .now() + 8, execute: deadline)
  defer { deadline.cancel() }
  process.waitUntilExit()
  guard process.terminationStatus == 0 else { throw Fail("无法确认 GPT 收到问题，请查看 Codex。") }
}

func stopButton(_ node: AX) -> Bool {
  role(node) == "AXButton"
    && [
      "Stop generating", "Stop generation", "Stop response", "Stop", "Stop agent",
      "Cancel generation",
    ].contains(label(node))
}

// The composer normally follows the conversation. Stop there while generation is active.
func completedPage(_ page: AX) -> [AX]? {
  var reverse = [AX]()
  func visit(_ node: AX, _ depth: Int) -> Bool {
    if depth > 35 || label(node) == "Sidebar" { return true }
    if stopButton(node) { return false }
    for c in children(node).reversed() {
      if !visit(c, depth + 1) { return false }
    }
    reverse.append(node)
    return true
  }
  return visit(page, 0) ? Array(reverse.reversed()) : nil
}

extension Pair {
  func sendDiscussion(_ q: Question) throws -> String? {
    if q.target == .gpt {
      try queueDiscussion(q, pair: self)
      return nil
    }
    let root = try rootForAG()
    try openTargetAG(root)
    guard let initial = completedPage(try web(root)) else { throw Fail("Gemini 仍在回复，请稍后再问。") }
    try fillDraft(q.prompt, root: root, appID: agID, editor: agEditor, initial: agInput(initial))
    guard let nodes = completedPage(try web(root)) else { throw Fail("Gemini 正在回复，未发送。") }
    let field = try agInput(nodes)
    try requireEmptyAttachments(field, agID)
    let send = nodes.filter { role($0) == "AXButton" && label($0) == "Send message" }
    guard send.count == 1, let button = send.first, attr(button, "AXEnabled") as? Bool == true,
      matchesText(field, q.prompt), isFront(agID),
      try currentAG(root).id == conversation
    else { throw Fail("无法确认是否可以发送，请查看 Gemini 窗口。") }
    let setting = nodes.reversed().lazy.filter(isBtn).compactMap { agSetting(label($0)) }.first
    try press(button)
    return setting
  }

  func geminiResponse(_ q: Question, manual: Bool) throws -> (AX, AX, [String])? {
    let root = try rootForAG()
    // Another pair may be active. Never change the visible conversation while polling.
    let current = try currentAG(root)
    guard current.id == conversation else {
      if manual { throw Fail("请先在 Gemini 打开这组配对的对话，再重新读取。") }
      return nil
    }
    guard let nodes = completedPage(current.page) else { return nil }
    let headings = nodes.indices.filter { role(nodes[$0]) == "AXHeading" }
    let users = headings.filter { label(nodes[$0]) == "You said" }
    guard let user = users.last else { return nil }
    // Don't import an answer to a later private prompt, including an in-flight steer.
    func containsMarker(_ start: Int, _ end: Int) -> Bool {
      for node in nodes[(start + 1)..<end] {
        if role(node) == "AXHeading" { break }
        if role(node) == "AXStaticText" && str(node, "AXValue").hasPrefix(q.marker) { return true }
      }
      return false
    }
    if !containsMarker(user, nodes.count) {
      if users.dropLast().reversed().contains(where: { containsMarker($0, user) }) {
        throw Fail("Gemini 原对话有新的输入，请核对后手动转发。")
      }
      return nil
    }
    guard let agent = headings.last(where: { label(nodes[$0]) == "Agent said" }), agent > user,
      let actions = nodes.indices.last(where: {
        $0 > agent && label(nodes[$0]) == "Response actions"
      }),
      let button = find(nodes[actions], 0, { role($0) == "AXButton" && label($0) == "Copy" })
    else { return nil }
    let snippets = nodes[agent..<actions].filter { role($0) == "AXStaticText" }
      .map { str($0, "AXValue").trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty && $0 != "Agent said" }
    return snippets.isEmpty ? nil : (root, button, snippets)
  }

  func geminiReply(_ q: Question, room: Room, token: UUID, allowFocus: Bool, localOnly: Bool = false) throws -> String? {
    switch NativeGemini.read(conversation, prompt: q.prompt) {
    case .answer(let text): return text
    case .edited: throw Fail("Gemini 原问题有改动，请在原对话核对。")
    case .working(let phase):
      room.report(phase, for: q.target, token: token)
      return nil
    case nil: break
    }
    guard !localOnly, let (root, button, snippets) = try geminiResponse(q, manual: allowFocus) else {
      return nil
    }
    // Clipboard copying may require a focused Chromium document. Only borrow
    // focus from our own discussion, never switch away from another app.
    let canRead = DispatchQueue.main.sync {
      !controls.busy && room.pending[q.target]?.token == token
    }
    guard canRead else { return nil }
    do {
      return try copyAG(root, button, visible: snippets, background: true)
    } catch is BackgroundCopyUnavailable {
      guard allowFocus else { throw Fail("需要切到 Gemini 才能读取回复。") }
      let allowed = DispatchQueue.main.sync {
        NSApp.isActive && room.window?.isKeyWindow == true && !controls.busy
          && room.pending[q.target]?.token == token
      }
      guard allowed else { throw Fail("回到群聊窗口后，点重新读取即可。") }
      _ = try activateAG()
      defer {
        if isFront(agID) {
          DispatchQueue.main.async {
            guard room.window?.isVisible == true, NSWorkspace.shared.frontmostApplication?.bundleIdentifier == agID,
              room.pending[q.target]?.token == token
            else { return }
            app.activate(ignoringOtherApps: true)
            room.window?.makeKeyAndOrderFront(nil)
          }
        }
      }
      // On activation the app briefly hides response actions. The matched
      // button still belongs to this answer. Don't pick a different "latest" turn.
      _ = try web(root)
      guard DispatchQueue.main.sync(execute: { room.pending[q.target]?.token == token })
      else { return nil }
      return try copyAG(root, button, visible: snippets, background: true)
    }
  }
}

struct Receipt {
  let target: Participant
  let confirmed: Bool
  let inFlight: Bool
  let questionID: UUID?
  var delivered: Bool { confirmed || inFlight }
}

// Streaming progress is read by LiveActivity. A phase change should not rewrite the
// pending dictionary and regroup every question in the transcript.
@propertyWrapper @Observable final class LivePhase {
  struct Step: Identifiable {
    let id = UUID()
    let phase: ActivityPhase
    let label: String
    let second: Int
  }

  private let start = ContinuousClock.now
  var elapsed: TimeInterval {
    let duration = start.duration(to: .now).components
    return Double(duration.seconds) + Double(duration.attoseconds) / 1e18
  }

  var preview = ""
  private(set) var past: [Step] = []
  private var current: Step?
  var wrappedValue: ActivityPhase {
    didSet {
      guard oldValue != wrappedValue else { return }
      // Keep the live row separate. These are observed phases, not claims of tool success.
      if let current {
        if past.last?.phase == current.phase { past.removeLast() }
        past.append(current)
        if past.count > 50 { past.removeFirst() }
      }
      current = step(wrappedValue)
    }
  }
  private func step(_ phase: ActivityPhase) -> Step? {
    phase.activityLabel.map { Step(phase: phase, label: $0, second: Int(elapsed)) }
  }
  init(wrappedValue: ActivityPhase) {
    self.wrappedValue = wrappedValue
    current = step(wrappedValue)
  }
  func reset() {
    current = nil
    past.removeAll()
    preview = ""
    wrappedValue = .waiting
  }
}

struct Pending {
  var choice: ChoiceWait?
  let question: Question
  var token = UUID()
  @LivePhase var phase: ActivityPhase = .sending
  var elapsed: TimeInterval { _phase.elapsed }
  var pastActivities: [LivePhase.Step] { _phase.past }
  var preview: String {
    get { _phase.preview }
    nonmutating set { _phase.preview = newValue }
  }
  func resetActivity() { _phase.reset() }
  var received = false
  var paused: String?
  var resumeFailure: CLIJob.ResumeFailure?
  var setting: String?
}

// These labels describe client settings. They are not per-answer telemetry.
func codexSetting(_ thread: JSON) -> String? {
  guard let raw = thread["model"] as? String, !raw.isEmpty else { return nil }
  let name =
    raw.hasPrefix("gpt-")
    ? String(raw.dropFirst(4)).replacingOccurrences(of: "-", with: " ").capitalized : raw
  guard let level = thread["reasoningEffort"] as? String, !level.isEmpty else { return name }
  return name + " · " + (level == "xhigh" ? "XHigh" : level.capitalized)
}
func agSetting(_ label: String) -> String? {
  let prefix = "Select model, current:"
  guard label.hasPrefix(prefix) else { return nil }
  let raw = label.dropFirst(prefix.count).split(whereSeparator: \.isWhitespace).joined(
    separator: " ")
  guard !raw.isEmpty else { return nil }
  var name = raw.hasPrefix("Gemini ") ? String(raw.dropFirst(7)) : raw
  for level in ["Low", "Medium", "High", "XHigh", "Max"] {
    for ending in [" " + level, " (" + level + ")"] where name.hasSuffix(ending) {
      name.removeLast(ending.count)
      return name + " · " + level
    }
  }
  return name
}
struct MentionQuery: Equatable {
  let range: NSRange
  let options: [Participant]
  var index = 0
  init?(_ text: String, caret: Int? = nil) {
    let end = caret ?? text.utf16.count
    guard let prefixRange = Range(NSRange(location: 0, length: end), in: text) else { return nil }
    let prefix = text[prefixRange]
    guard let start = prefix.suffix(7).lastIndex(where: { $0 == "@" || $0 == "＠" }) else {
      return nil
    }
    if start != text.startIndex {
      let before = text[text.index(before: start)]
      if before.isASCII && (before.isLetter || before.isNumber || "._+-/".contains(before)) {
        return nil
      }
    }
    let typed = prefix[start...].dropFirst().lowercased()
    let matches = Participant.allCases.filter { $0.rawValue.lowercased().hasPrefix(typed) }
    guard !matches.isEmpty else { return nil }
    options = matches
    range = NSRange(start..<prefix.endIndex, in: text)
  }
}

@Observable final class Room: Identifiable {
  let pair: Pair?
  private(set) var independent: IndependentConfig?
  var sessions = [Participant: String]()
  var jobs = [Participant: CLIJob]()
  var discussion: Discussion
  var input = "" {
    didSet {
      if oldValue != input {
        parsed = parse(input)
        updateMention()
      }
    }
  }
  var attachments = [URL]()
  var loadingFiles = 0
  var fileProblem = ""
  var composing = false
  var searchJump: UUID?
  var searchMatch: UUID?
  @ObservationIgnored var readingPosition: ReadingPosition?
  var focusDraft = false

  var draftQuotes = [ReplyQuote]()

  func quoteSelection(_ selection: String, from sourceID: UUID) {
    let selection = selection.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !selection.isEmpty, let source = discussion.lines.first(where: { $0.id == sourceID }),
      let author = Participant(rawValue: source.speaker) else { return }
    let quote = ReplyQuote(sourceID: sourceID, author: author, text: selection)
    if !draftQuotes.contains(quote) { draftQuotes.append(quote) }
    focusDraft = true
  }
  var suggestion: MentionQuery?
  let id: UUID
  var lastActivity = Date()
  var customTitle: String?

  var followUps = [FollowUp]()
  var followUpTimer: Timer?
  var pending = [Participant: Pending]() {
    didSet {
      if !followUps.isEmpty && pending.count != oldValue.count { armFollowUps() }
    }
  }
  var sending = false
  var notice = ""
  var window: NSWindow? { groups.active === self ? groups.window : nil }

  init(_ pair: Pair, _ lines: [DiscussionLine]) {
    id = UUID()
    self.pair = pair
    independent = nil
    discussion = Discussion(lines)
    discussion.sharing = pair.sharingEnabled ?? true
  }

  init(independent config: IndependentConfig, id: UUID = UUID()) {
    self.id = id
    pair = nil
    independent = config
    discussion = Discussion([])
  }
  // Jobs already in flight hold their own config and pending label.
  func updateModels(gpt: ModelOption?, gemini: ModelOption?) {
    guard let current = independent else { return }
    independent = IndependentConfig(
      directory: current.directory, gpt: gpt ?? current.gpt, gemini: gemini ?? current.gemini,
      additional: current.additional)
    groups.save(self)
  }

  // Only explicit leading mentions count. A model name in a quotation is not a recipient.
  private var parsed: (recipients: Set<Participant>, body: String) = ([], "")
  private func parse(_ text: String) -> (recipients: Set<Participant>, body: String) {
    var names = Set<Participant>()
    var remaining = text.trimmingCharacters(in: .whitespacesAndNewlines)
    while remaining.first == "@" || remaining.first == "＠" {
      guard
        let name = Participant.allCases.first(where: { model in
          let n = model.rawValue.count + 1
          let following = remaining.dropFirst(n).first
          return remaining.prefix(n).dropFirst().lowercased() == model.rawValue.lowercased()
            && following.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") } != true
        })
      else { break }
      names.insert(name)
      remaining = remaining.dropFirst(name.rawValue.count + 1).trimmingCharacters(
        in: .whitespacesAndNewlines)
    }
    return (names, remaining)
  }
  var explicitRecipients: Set<Participant> { parsed.recipients }
  var recipients: Set<Participant> {
    let explicit = explicitRecipients
    return explicit.isEmpty && (!parsed.body.isEmpty || !attachments.isEmpty || !draftQuotes.isEmpty) ? Set(Participant.allCases) : explicit
  }
  // Set an explicit single @mention (or nil for all) while preserving the rest of the draft.
  func setRecipient(_ target: Participant?) {
    if let target, suggestion != nil {
      complete(target)
      focusDraft = true
      return
    }
    suggestion = nil
    var remaining = input[...]
    while let first = remaining.first, first.isWhitespace { remaining.removeFirst() }
    while remaining.first == "@" || remaining.first == "＠" {
      guard
        let name = Participant.allCases.first(where: { candidate in
          let n = candidate.rawValue.count + 1
          let following = remaining.dropFirst(n).first
          return remaining.prefix(n).dropFirst().lowercased() == candidate.rawValue.lowercased()
            && following.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") } != true
        })
      else { break }
      remaining = remaining.dropFirst(name.rawValue.count + 1)
      while let first = remaining.first, first.isWhitespace { remaining.removeFirst() }
    }
    let body = String(remaining)
    if let target {
      if explicitRecipients != [target] {
        input = "@" + target.rawValue + " " + body
      }
    } else if !explicitRecipients.isEmpty {
      input = body
    }
    focusDraft = true
  }
  var incompleteAddress: Bool { parsed.body.first == "@" || parsed.body.first == "＠" }
  func updateMention(caret: Int? = nil) {
    let value = MentionQuery(input, caret: caret)
    if suggestion != value { suggestion = value }
  }
  func complete(_ model: Participant) {
    guard let query = suggestion, let range = Range(query.range, in: input) else { return }
    var body = input
    body.removeSubrange(range)
    if query.range.location + query.range.length == input.utf16.count && body.last == " " {
      body.removeLast()
    }
    suggestion = nil
    let prefix =
      parse(body).recipients.contains(model)
      ? "" : "@" + model.rawValue + " "
    input = prefix + body
    suggestion = nil
  }
  func mentionKey(_ key: UInt16, marked: Bool = false) -> Bool {
    guard !marked, var q = suggestion else { return false }
    switch key {
    case 125, 126:
      q.index = (q.index + (key == 125 ? 1 : q.options.count - 1)) % q.options.count
      suggestion = q
    case 36, 76, 48: complete(q.options[q.index])
    case 53: suggestion = nil
    default: return false
    }
    return true
  }
  func toggleSharing() {
    discussion.sharing.toggle()
    if let pair {
      do {
        try store.update(pair) { $0.sharingEnabled = discussion.sharing }
        groups.syncPairs()
      } catch {
        notice = "共享设置只在本次对话生效，未能保存到配对。"
      }
    } else {
      groups.save(self)
    }
  }
  func receipt(for line: DiscussionLine) -> Receipt? {
    guard let author = Participant(rawValue: line.speaker) else { return nil }
    let peer = author.peer
    let confirmed = discussion.didReceive(line.id, peer)
    let slot = pending[peer]
    let carrying = slot?.question.shared.contains(line.id) == true
    let currentID = carrying ? slot?.question.line.id : nil
    let inFlight = !confirmed && carrying && slot?.received == true && slot?.paused == nil
    return Receipt(
      target: peer, confirmed: confirmed, inFlight: inFlight,
      questionID: confirmed ? line.sentWith : currentID)
  }

  var awaitingReceipt: Bool {
    pending.values.contains {
      $0.paused == nil && discussion.unconfirmed.contains($0.question.line.id)
    }
  }
  var canSend: Bool {
    let to = recipients
    return loadingFiles == 0 && !sending && !awaitingReceipt && suggestion == nil && !incompleteAddress && !to.isEmpty
      && to.allSatisfy { pending[$0] == nil }
      && (!draftQuotes.isEmpty || !attachments.isEmpty || !parsed.body.isEmpty || discussion.canContinue(to))
  }
  func send() {
    guard canSend else { return }
    let to = recipients
    let targets = Participant.allCases.filter { to.contains($0) }
    if let pair {
      guard store.fromCodex(pair.thread)?.sameChats(pair) == true else {
        notice = "配对已更改，请重新打开群聊。"
        return
      }
      guard !controls.busy else {
        notice = "请先完成当前转发。"
        return
      }
    }
    if pair != nil, to.contains(.gemini), !requestNativeAccess() {
      notice = "请在系统设置中允许 Relay 使用辅助功能，再发送给 Antigravity。"
      return
    }
    do { try Draft.validateFiles(attachments) }
    catch { fileProblem = (error as? Fail)?.description ?? "附件不可用。"; return }
    let batch = discussion.begin(targets, parsed.body, explicit: !explicitRecipients.isEmpty,
      files: attachments, inlineImages: independent != nil, quotes: draftQuotes)
    draftQuotes.removeAll()
    attachments = []
    fileProblem = ""
    lastActivity = Date()
    input = ""
    notice = ""
    for q in batch {
      pending[q.target] = Pending(question: q, setting: independent?.option(q.target).detail)
    }
    if let config = independent {
      groups.save(self)
      for q in batch { startJob(q, config) }
    } else if let pair {
      sendNative(batch, pair)
    }
  }

  func report(_ phase: ActivityPhase, for model: Participant, token: UUID) {
    DispatchQueue.main.async { [weak self] in
      guard let self, let slot = pending[model], slot.token == token, slot.paused == nil,
        slot.phase != phase else { return }
      slot.phase = phase
    }
  }

  func received(_ q: Question, session: String? = nil, setting: String? = nil) {
    if let session { sessions[q.target] = session }
    if let setting { pending[q.target]?.setting = setting }
    pending[q.target]?.received = true
    if pending[q.target]?.phase == .sending { pending[q.target]?.phase = .waiting }
    discussion.confirm(q)
    groups.save(self)
  }
  func finish(_ q: Question, reply: String, setting: String? = nil, context: ContextSample? = nil, files: [URL] = []) {
    let report = pending[q.target].map { RunReport(seconds: $0.elapsed, context: context) }
    let count = discussion.lines.count
    discussion.accept(q, reply: reply, setting: setting ?? pending[q.target]?.setting, report: report, files: files)
    if q.followUpTo != nil {
      if discussion.lines.count > count { lastActivity = Date() }
      else { notice = "\(q.target.rawValue) 已检查，暂无新进展。" }
    }
    pending[q.target] = nil
    groups.save(self)
  }
  func pause(_ target: Participant, _ message: String) {
    pending[target]?.choice = nil
    pending[target]?.resetActivity()
    pending[target]?.paused = message
    groups.save(self)
  }

  private func sendNative(_ batch: [Question], _ pair: Pair) {
    sending = true
    controls.busy = true
    let source = pair
    let group = DispatchGroup()
    for q in batch {
      group.enter()
      let queue = q.target == .gemini ? nativeQueue : DispatchQueue.global(qos: .userInitiated)
      queue.async { [self] in
        let outcome = Result { try source.sendDiscussion(q) }
        let bringBack = q.target == .gemini && isFront(agID)
        DispatchQueue.main.async { [self] in
          defer { group.leave() }
          switch outcome {
          case .success(let setting):
            received(q, setting: setting)
            listen(q.target, manual: false)
          case .failure(let error):
            pause(q.target, (error as? Fail)?.description ?? "发送未确认，请检查原对话。")
          }
          if bringBack && window?.isVisible == true && NSWorkspace.shared.frontmostApplication?.bundleIdentifier == agID {
            app.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
          }
        }
      }
    }
    group.notify(queue: .main) { [self] in
      controls.busy = false
      sending = false
      if batch.contains(where: { !discussion.unconfirmed.contains($0.line.id) }) {
        try? controls.markUsed(pair)
      }
    }
  }

  func pauseReading(_ target: Participant) {
    pending[target]?.token = UUID()
    pause(target, "已暂停接收，模型仍可在原客户端运行。")
  }

  func skip(_ target: Participant) {
    guard !sending, let q = pending.removeValue(forKey: target)?.question else { return }
    defer { groups.save(self) }
    if discussion.unconfirmed.contains(q.line.id) {
      guard !pending.values.contains(where: { $0.question.line.id == q.line.id }) else { return }
      if input.isEmpty && attachments.isEmpty && draftQuotes.isEmpty {
        draftQuotes = q.line.quotes
        discussion.discard(q)
        attachments = q.line.files ?? []
        input = q.parallel ? q.text : "@" + target.rawValue + " " + q.text
        notice = "问题已放回输入框，未共享。"
      } else {
        notice = "上一个问题仅留在本窗口，未共享。"
      }
    } else {
      notice = independent == nil ? "已跳过 " + target.rawValue + " 的回复，原对话会保留。" : ""
    }
  }

  private var codexTimer: Timer?
  private var codexWake: Date?

  func listen(_ target: Participant, manual: Bool = true) {
    guard pair != nil, var slot = pending[target] else { return }
    if target == .gpt {
      codexTimer?.invalidate()
      codexTimer = nil
      codexWake = nil
    }
    let q = slot.question
    slot.token = UUID()
    slot.paused = nil
    slot.phase = .waiting
    pending[target] = slot
    notice = ""
    poll(
      q, token: slot.token, start: ProcessInfo.processInfo.systemUptime, delay: manual ? 0 : 0.75,
      reader: target == .gpt ? CodexReader() : nil, allowFocus: manual)
  }

  // A hook is just a hint. It cannot supply a message, operate a window, or start another poll loop.
  func checkCodexUpdate() {
    guard pair != nil, let slot = pending[.gpt], slot.paused == nil, slot.phase != .sending,
      !discussion.unconfirmed.contains(slot.question.line.id) else { return }
    // Move the next read forward. If a read is in flight, apply the hint when it returns.
    let wake = Date(timeIntervalSinceNow: 0.25)
    if let timer = codexTimer {
      timer.fireDate = min(timer.fireDate, wake)
    } else if codexWake == nil {
      codexWake = wake
    }
  }

  func checkGeminiUpdate() {
    guard pair != nil, !sending, let slot = pending[.gemini], slot.paused == nil,
      !discussion.unconfirmed.contains(slot.question.line.id) else { return }
    poll(slot.question, token: slot.token, start: ProcessInfo.processInfo.systemUptime,
      delay: 0.25, reader: nil, allowFocus: false, localOnly: true)
  }

  private func poll(
    _ q: Question, token: UUID, start: Double, delay: Double, reader: CodexReader?, allowFocus: Bool,
    localOnly: Bool = false
  ) {
    let read = { [weak self] in
      guard let self, pending[q.target]?.token == token, pending[q.target]?.paused == nil else { return }
      if !localOnly && q.target == .gemini && (controls.busy || NSApp.modalWindow != nil) {
        poll(q, token: token, start: start, delay: 2, reader: reader, allowFocus: false)
        return
      }
      guard let source = pair else { return }
      let queue = q.target == .gemini ? nativeQueue : DispatchQueue.global(qos: .userInitiated)
      queue.async { [weak self] in
        guard let self else { return }
        var outputs = ReplyFiles()
        let result = Result { () throws -> String? in
          if let reader {
            let reply = try reader.reply(source.thread, question: q, outputs: { items in
              for item in items { outputs.codex(item) }
            }) { phase in
              self.report(phase, for: q.target, token: token)
            }
            return reply
          }
          return try source.geminiReply(q, room: self, token: token, allowFocus: allowFocus, localOnly: localOnly)
        }
        var codexLabel: String?
        if case .success(.some) = result, let reader {
          codexLabel = (try? reader.info(source.thread, turns: false)).flatMap(codexSetting)
        }
        let setting = codexLabel
        let files = outputs.resolve((try? result.get()) ?? "", room: self.id)
        DispatchQueue.main.async { [weak self] in
          guard let self, pending[q.target]?.token == token, pending[q.target]?.paused == nil else { return }
          let elapsed = ProcessInfo.processInfo.systemUptime - start
          switch result {
          case .success(let reply)
          where !files.isEmpty || reply?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false:
            finish(q, reply: reply ?? "", setting: setting, files: files)
          case .failure(let error):
            pause(q.target, (error as? Fail)?.description ?? "请到原对话检查回复，再重新读取。")
          default:
            if localOnly { return }
            if elapsed > 180 {
              pause(q.target, "还没收到最终回复，请检查原对话是否需要批准或补充。")
            } else {
              poll(
                q, token: token, start: start, delay: elapsed > 20 ? 5 : 1.8, reader: reader,
                allowFocus: false)
            }
          }
        }
      }
    }
    if reader != nil {
      let next = Date(timeIntervalSinceNow: delay)
      let timer = Timer(fire: min(next, codexWake ?? next), interval: 0, repeats: false) { [weak self] _ in
        self?.codexTimer = nil
        read()
      }
      codexWake = nil
      codexTimer = timer
      RunLoop.main.add(timer, forMode: .common)
    } else {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: read)
    }
  }
}

func showRoom(_ pair: Pair, lines: [DiscussionLine]) {
  groups.present()
  if let current = groups.room(for: pair) {
    if !lines.isEmpty {
      guard current.pending.isEmpty else { return }
      current.discussion.lines.append(contentsOf: lines)
    }
    groups.select(current)
    return
  }
  groups.select(Room(pair, lines))
}
