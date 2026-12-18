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
  // First participant to produce visible text (or finish) for a parallel question,
  // locking the vertical display order so later replies grow below what the user is reading.
  var firstReply: Participant?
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
  func turnNumbers() -> [UUID: Int] {
    var turns = [UUID: Int]()
    let linked = Set(lines.compactMap { $0.questionID ?? $0.choiceFor })
    for item in lines where item.speaker == "我" && item.regarding == nil && item.choiceFor == nil {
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
        blocks.append([HistoryEntry(line: item, label: item.speaker, content: reference + content(item))])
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
        parts.append(HistoryEntry(line: item, label: "第 \(turn) 轮 · 我的原问题", content: original))
      }
      for reply in replies {
        let role = reply.choiceFor == nil ? reply.speaker
          : (reply.speaker == "我" ? "我的选择" : "\(reply.speaker) 追问")
        let label = reply.followUpTo == nil ? role : role + " 补充"
        parts.append(HistoryEntry(line: reply, label: "第 \(turn) 轮 · \(label)", content: content(reply)))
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
    catchUp(target, lines: lines.filter { !unconfirmed.contains($0.id) }, turns: turnNumbers())
  }

  static func stripMentions(_ text: String, trimTrailing: Bool = true) -> (recipients: Set<Participant>, body: String) {
    var names = Set<Participant>()
    var remaining = trimTrailing
      ? text.trimmingCharacters(in: .whitespacesAndNewlines)[...]
      : text[...]
    while let first = remaining.first, first.isWhitespace { remaining.removeFirst() }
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
      remaining = remaining.dropFirst(name.rawValue.count + 1)
      while let first = remaining.first, first.isWhitespace { remaining.removeFirst() }
    }
    return (names, String(remaining))
  }

  private static func buildRequest(
    text: String, files: [URL], quotes: [ReplyQuote], inlineImages: Bool
  ) -> (request: String, images: [URL]) {
    let images = inlineImages ? files.filter(isChatImage) : []
    let references = files.filter { !images.contains($0) }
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
    return (request, images)
  }

  private func buildQuestions(
    for targets: [Participant], line: DiscussionLine, text: String, turn: Int,
    useSharing: Bool, historyLines: [DiscussionLine], turns: [UUID: Int],
    parallel: Bool, inlineImages: Bool
  ) -> [Question] {
    let built = Self.buildRequest(
      text: text, files: line.files ?? [], quotes: line.quotes, inlineImages: inlineImages)
    return targets.map { target -> Question in
      let marker = "【讨论 " + UUID().uuidString.prefix(8) + "】"
      let known = delivered[target] ?? []
      let records = catchUp(target, lines: historyLines, turns: turns)
      let history = records.text
      let shared = records.unseen.union([line.id])
      var body = ""
      if useSharing && known.isEmpty {
        body = "这是我和 GPT、Gemini 的群聊。" + (parallel ? "本轮同时问了双方。" : "") + "\n"
      }
      if !history.isEmpty {
        body += "【群聊记录，仅供参考】\n" + history + "\n\n"
      }
      body += line.promptHeading("第 \(turn) 轮 · 我") + "\n"
      return Question(
        target: target, marker: String(marker), text: text, body: body + built.request, shared: shared,
        line: line, parallel: parallel, images: built.images)
    }
  }

  func lastQuestion() -> DiscussionLine? {
    lines.last(where: { $0.speaker == "我" && $0.regarding == nil })
  }

  func canReissue(_ target: Participant, for line: DiscussionLine) -> Bool {
    let explicit = Self.stripMentions(line.text).recipients
    guard explicit.isEmpty || explicit.contains(target) else { return false }
    return !lines.contains {
      $0.speaker == target.rawValue && $0.questionID == line.id && $0.followUpTo == nil
    }
  }

  func reissue(_ targets: [Participant], for line: DiscussionLine, inlineImages: Bool = true) -> [Question] {
    let eligible = targets.filter { canReissue($0, for: line) }
    guard !eligible.isEmpty else { return [] }
    let useSharing = line.sharingAtSend ?? sharing
    let prior = Array(lines.prefix(while: { $0.id != line.id }))
    let turns = turnNumbers()
    let turn = line.turnNumber ?? turns[line.id] ?? ((turns.values.max() ?? 0) + 1)
    let historyLines = useSharing ? prior.filter { !unconfirmed.contains($0.id) } : []
    let cleanText = Self.stripMentions(line.text).body
    return buildQuestions(
      for: eligible, line: line, text: cleanText, turn: turn,
      useSharing: useSharing, historyLines: historyLines, turns: turns,
      parallel: line.doubleQuestion, inlineImages: inlineImages)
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
    let turns = sharing || lastIssuedTurn == nil ? turnNumbers() : [:]
    let turn = (lastIssuedTurn ?? turns.values.max() ?? 0) + 1
    lastIssuedTurn = turn
    line.turnNumber = turn
    line.addedAt = Date()
    line.sharingAtSend = sharing
    line.quotes = quotes
    if !files.isEmpty { line.files = files }
    // Freeze both requests at send time. With sharing off, rely on each model's
    // own session and leave all unseen messages available for a later catch-up.
    let historyLines = sharing ? lines.filter { !unconfirmed.contains($0.id) } : []
    let questions = buildQuestions(
      for: targets, line: line, text: text, turn: turn,
      useSharing: sharing, historyLines: historyLines, turns: turns,
      parallel: targets.count == 2, inlineImages: inlineImages)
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
      guard let original = lines.last(where: { $0.id == anchor }),
        original.speaker == question.target.rawValue, original.questionID == question.line.id,
        original.followUpTo == nil else { return }
      let previous = [original] + lines.filter { $0.followUpTo == anchor }
      let known = Set(previous.flatMap { $0.files ?? [] })
      files.removeAll { known.contains($0) }
      reply = FollowUp.delta(reply, after: previous)
      guard !reply.isEmpty || !files.isEmpty else { return }
    }
    confirm(question)
    if !question.shared.isEmpty {
      let peerName = question.target.peer.rawValue
      var remaining = question.shared.count
      for index in lines.indices.reversed() {
        if lines[index].speaker == peerName && question.shared.contains(lines[index].id) {
          lines[index].sentWith = question.line.id
        }
        if question.shared.contains(lines[index].id) {
          remaining -= 1
          if remaining == 0 { break }
        }
      }
    }
    let late = lastQuestion()?.id != question.line.id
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
    if question.parallel, question.followUpTo == nil,
      let qIndex = lines.lastIndex(where: { $0.id == question.line.id }),
      lines[qIndex].firstReply == nil
    {
      lines[qIndex].firstReply = question.target
    }
    lines.append(answer)
    delivered[question.target, default: []].formUnion(question.shared)
    delivered[question.target, default: []].insert(answer.id)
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

struct AsyncChoiceBatch {
  let questionID: UUID
  var pending: [ChoiceWait]
  var answers: [(prompt: ChoicePrompt, answers: [String])] = []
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

struct MentionQuery: Equatable {
  let range: NSRange
  let options: [Participant]
  var index = 0
  init?(_ text: String) {
    guard let start = text.suffix(7).lastIndex(where: { $0 == "@" || $0 == "＠" }) else {
      return nil
    }
    if start != text.startIndex {
      let before = text[text.index(before: start)]
      if before.isASCII && (before.isLetter || before.isNumber || "._+-/".contains(before)) {
        return nil
      }
    }
    let typed = text[start...].dropFirst().lowercased()
    let matches = Participant.allCases.filter { $0.rawValue.lowercased().hasPrefix(typed) }
    guard !matches.isEmpty else { return nil }
    options = matches
    range = NSRange(start..<text.endIndex, in: text)
  }
}

@Observable final class Room: Identifiable {
  private(set) var independent: IndependentConfig
  var sessions = [Participant: String]()
  var jobs = [Participant: CLIJob]()
  var discussion: Discussion
  var input = "" {
    didSet {
      if oldValue != input {
        let next = Discussion.stripMentions(input)
        parsed = next
        if explicitRecipients != next.recipients { explicitRecipients = next.recipients }
        let nextHasBody = !next.body.isEmpty
        if hasDraftBody != nextHasBody { hasDraftBody = nextHasBody }
        let nextIncomplete = next.body.first == "@" || next.body.first == "＠"
        if incompleteAddress != nextIncomplete { incompleteAddress = nextIncomplete }
        let nextSuggestion = MentionQuery(input)
        if suggestion != nextSuggestion { suggestion = nextSuggestion }
      }
    }
  }
  var attachments = [URL]()
  var loadingFiles = 0
  var fileProblem = ""
  var composing = false
  var searchJump: UUID?
  var searchMatch: UUID?
  var selectedReply = [UUID: Participant]()
  var unseenReplies = [UUID: Set<Participant>]()
  @ObservationIgnored var readingPosition: ReadingPosition?
  var focusDraft = false

  func activeReply(in group: ResponseGroup) -> Participant? {
    guard case .replies(let questionID) = group.id else { return nil }
    let active = group.models
    guard !active.isEmpty else { return nil }
    if active.count == 1 { return active[0] }
    if let chosen = selectedReply[questionID], active.contains(chosen) { return chosen }
    return active.contains(.gpt) ? .gpt : active[0]
  }

  func selectReply(_ model: Participant, for questionID: UUID) {
    if selectedReply[questionID] != model { selectedReply[questionID] = model }
    clearUnseenReply(model, for: questionID)
  }

  func markUnseenReply(_ model: Participant, for questionID: UUID) {
    let shown = selectedReply[questionID] ?? .gpt
    guard shown != model else { return }
    unseenReplies[questionID, default: []].insert(model)
  }

  func clearUnseenReply(_ model: Participant, for questionID: UUID) {
    guard var set = unseenReplies[questionID], set.remove(model) != nil else { return }
    unseenReplies[questionID] = set.isEmpty ? nil : set
  }

  func hasUnseenReply(_ model: Participant, for questionID: UUID) -> Bool {
    unseenReplies[questionID]?.contains(model) == true
  }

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
  var archived = false

  var followUps = [FollowUp]()
  var followUpTimer: Timer?
  var pending = [Participant: Pending]() {
    didSet {
      if !followUps.isEmpty && pending.count != oldValue.count { armFollowUps() }
    }
  }
  var asyncChoices = [Participant: [AsyncChoiceBatch]]()
  @ObservationIgnored var deferredAsyncReplies = [Participant: AsyncChoiceBatch]()
  var notice = ""
  var interruptedTargets = [Participant]()
  @ObservationIgnored var interruptedQuestions = [Participant: UUID]()
  var window: NSWindow? { groups.active === self ? groups.window : nil }

  init(independent config: IndependentConfig, id: UUID = UUID()) {
    self.id = id
    independent = config
    discussion = Discussion([])
  }
  // Jobs already in flight hold their own config and pending label.
  func updateModels(gpt: ModelOption?, gemini: ModelOption?) {
    independent = independent.updating(gpt: gpt, gemini: gemini)
    groups.save(self)
  }

  deinit {
    followUpTimer?.invalidate()
  }

  // Only explicit leading mentions count. A model name in a quotation is not a recipient.
  @ObservationIgnored private var parsed: (recipients: Set<Participant>, body: String) = ([], "")
  private(set) var explicitRecipients: Set<Participant> = []
  private var hasDraftBody = false
  private(set) var incompleteAddress = false
  var recipients: Set<Participant> {
    let explicit = explicitRecipients
    return explicit.isEmpty && (hasDraftBody || !attachments.isEmpty || !draftQuotes.isEmpty) ? Set(Participant.allCases) : explicit
  }
  // Set an explicit single @mention (or nil for all) while preserving the rest of the draft.
  func setRecipient(_ target: Participant?) {
    var draft = input
    if let query = suggestion, let range = Range(query.range, in: draft) {
      draft.removeSubrange(range)
      if query.range.location + query.range.length == input.utf16.count && draft.last == " " {
        draft.removeLast()
      }
    }
    suggestion = nil
    let body = Discussion.stripMentions(draft, trimTrailing: false).body
    let updated = target.map { "@" + $0.rawValue + " " + body } ?? body
    if input != updated { input = updated }
    focusDraft = true
  }
  func complete(_ model: Participant) {
    guard let query = suggestion, let range = Range(query.range, in: input) else { return }
    var body = input
    body.removeSubrange(range)
    let stripped = Discussion.stripMentions(body)
    if query.range.location + query.range.length == input.utf16.count && body.last == " "
      && !stripped.body.isEmpty
    {
      body.removeLast()
    }
    let prefix = stripped.recipients.contains(model) ? "" : "@" + model.rawValue + " "
    var result = prefix + body
    if Discussion.stripMentions(result).body.isEmpty && !result.hasSuffix(" ") { result += " " }
    input = result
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
    groups.save(self)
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
    return loadingFiles == 0 && !awaitingReceipt && suggestion == nil && !incompleteAddress && !to.isEmpty
      && to.allSatisfy { pending[$0] == nil }
      && (!draftQuotes.isEmpty || !attachments.isEmpty || hasDraftBody)
  }
  static func interruptedNotice(_ targets: [Participant]) -> String {
    targets.isEmpty
      ? ""
      : "上次未收到 " + targets.map(\.rawValue).joined(separator: " 和 ") + " 的完整回复，未自动重发。"
  }

  private func clearInterrupted() {
    interruptedTargets.removeAll()
    interruptedQuestions.removeAll()
  }

  func send() {
    guard canSend else { return }
    let to = recipients
    let targets = Participant.allCases.filter { to.contains($0) }
    do { try Draft.validateFiles(attachments) }
    catch { fileProblem = (error as? Fail)?.description ?? "附件不可用。"; return }
    let batch = discussion.begin(targets, parsed.body, explicit: !explicitRecipients.isEmpty,
      files: attachments, inlineImages: true, quotes: draftQuotes)
    draftQuotes.removeAll()
    attachments = []
    fileProblem = ""
    lastActivity = Date()
    archived = false
    input = ""
    notice = ""
    clearInterrupted()
    groups.clearUnread(id)
    if batch.count == 2, let questionID = batch.first?.line.id {
      selectedReply[questionID] = .gpt
    }
    for q in batch {
      asyncChoices[q.target] = nil
      deferredAsyncReplies[q.target] = nil
      pending[q.target] = Pending(question: q, setting: independent.option(q.target).detail)
    }
    groups.save(self)
    for q in batch { startJob(q, independent) }
  }

  func dismissInterrupted() {
    clearInterrupted()
    notice = ""
    groups.save(self)
  }

  func resendInterrupted(_ requested: [Participant]? = nil) {
    let desired = (requested ?? interruptedTargets).filter { interruptedTargets.contains($0) }
    let candidates = desired.filter { pending[$0] == nil }
    guard !candidates.isEmpty else {
      if desired.isEmpty && requested == nil { clearInterrupted() }
      return
    }
    guard let line = discussion.lastQuestion() else {
      clearInterrupted()
      return
    }
    do { try Draft.validateFiles(line.files ?? []) }
    catch { fileProblem = (error as? Fail)?.description ?? "原问题的附件已不可用，无法重发。"; return }
    let batch = discussion.reissue(candidates, for: line, inlineImages: true)
    guard !batch.isEmpty else {
      for p in candidates {
        interruptedTargets.removeAll { $0 == p }
        interruptedQuestions.removeValue(forKey: p)
      }
      if interruptedTargets.isEmpty { notice = "" }
      groups.save(self)
      return
    }
    fileProblem = ""
    lastActivity = Date()
    archived = false
    for q in batch {
      interruptedTargets.removeAll { $0 == q.target }
      interruptedQuestions.removeValue(forKey: q.target)
      clearUnseenReply(q.target, for: q.line.id)
      pending[q.target] = Pending(question: q, setting: independent.option(q.target).detail)
    }
    notice = Self.interruptedNotice(interruptedTargets)
    groups.save(self)
    for q in batch { startJob(q, independent) }
  }

  func report(_ phase: ActivityPhase, for model: Participant, token: UUID) {
    DispatchQueue.main.async { [weak self] in
      guard let self, let slot = pending[model], slot.token == token, slot.paused == nil,
        slot.phase != phase else { return }
      slot.phase = phase
    }
  }

  func recordFirstReply(_ model: Participant, for questionID: UUID) {
    guard let index = discussion.lines.lastIndex(where: { $0.id == questionID }),
      discussion.lines[index].doubleQuestion,
      discussion.lines[index].firstReply == nil
    else { return }
    discussion.lines[index].firstReply = model
    groups.save(self)
  }

  func received(_ q: Question, session: String? = nil) {
    if let session { sessions[q.target] = session }
    pending[q.target]?.received = true
    if pending[q.target]?.phase == .sending { pending[q.target]?.phase = .waiting }
    discussion.confirm(q)
    groups.save(self)
  }
  func finish(_ q: Question, reply: String, context: ContextSample? = nil, files: [URL] = []) {
    let report = pending[q.target].map { RunReport(seconds: $0.elapsed, context: context) }
    let count = discussion.lines.count
    discussion.accept(q, reply: reply, setting: pending[q.target]?.setting, report: report, files: files)
    let added = discussion.lines.count > count
    if q.followUpTo != nil {
      if added { lastActivity = Date() }
      else { notice = "\(q.target.rawValue) 已检查，暂无新进展。" }
    }
    pending[q.target] = nil
    if q.followUpTo == nil || added {
      let peer = q.target.peer
      let hasPeer = pending[peer]?.question.line.id == q.line.id
        || discussion.lines.reversed().contains { $0.questionID == q.line.id && $0.speaker == peer.rawValue }
      if hasPeer { markUnseenReply(q.target, for: q.line.id) }
    }
    groups.save(self)
    if let deferred = deferredAsyncReplies.removeValue(forKey: q.target) {
      sendAsyncChoiceReply(q.target, deferred)
      return
    }
    // Only mark unread once every running reply in this room has finished.
    if pending.values.allSatisfy({ $0.paused != nil }), q.followUpTo == nil || added {
      groups.markUnread(self)
    }
  }
  func setCompactionLimit(_ limit: Int, for lineID: UUID) {
    guard let index = discussion.lines.lastIndex(where: { $0.id == lineID }),
      discussion.lines[index].report?.context?.compactionLimit == nil
    else { return }
    discussion.lines[index].report?.context?.compactionLimit = limit
    groups.save(self)
  }
  func pause(_ target: Participant, _ message: String) {
    pending[target]?.choice = nil
    deferredAsyncReplies[target] = nil
    pending[target]?.resetActivity()
    pending[target]?.paused = message
    groups.save(self)
    groups.markUnread(self)
  }

  func skip(_ target: Participant) {
    guard let q = pending.removeValue(forKey: target)?.question else { return }
    clearUnseenReply(target, for: q.line.id)
    defer { groups.save(self) }
    if discussion.unconfirmed.contains(q.line.id) {
      guard !pending.values.contains(where: { $0.question.line.id == q.line.id }) else { return }
      if input.isEmpty && attachments.isEmpty && draftQuotes.isEmpty {
        draftQuotes = q.line.quotes
        discussion.discard(q)
        interruptedTargets.removeAll { interruptedQuestions[$0] == q.line.id }
        interruptedQuestions = interruptedQuestions.filter { $0.value != q.line.id }
        attachments = q.line.files ?? []
        input = q.parallel ? q.text : "@" + target.rawValue + " " + q.text
        notice = "问题已放回输入框，未共享。"
      } else {
        notice = "上一个问题仅留在本窗口，未共享。"
      }
    } else {
      notice = ""
    }
  }
}
