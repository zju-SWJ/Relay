import Foundation

// Only show choices the CLI supports. A model's text never grants permission.
struct ToolPermission {
  let name: String
  let action: String
  let allow: String
  let reject: String?
  var allowTitle = "仅这一次"
  var rejectTitle = "拒绝"
  var sessionChoice: String?

  init(name: String, action: String, turnScope: Bool, session: Bool, cancelOnly: Bool = false) {
    self.name = name
    self.action = action
    allow = "accept"
    reject = cancelOnly ? "cancel" : "decline"
    if cancelOnly { rejectTitle = "拒绝并结束本轮" }
    allowTitle = turnScope ? "仅本轮" : "仅这一次"
    sessionChoice = session ? "acceptForSession" : nil
  }

  init?(_ call: JSON, options: [JSON]) {
    guard let raw = call["rawInput"] as? JSON, !raw.isEmpty,
      let data = try? JSONSerialization.data(withJSONObject: raw,
        options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
      let detail = String(data: data, encoding: .utf8) else { return nil }
    func option(_ kind: String) -> String? {
      let ids = options.filter { $0["kind"] as? String == kind }
      guard ids.count == 1, let id = ids[0]["optionId"] as? String, !id.isEmpty,
        options.filter({ $0["optionId"] as? String == id }).count == 1 else { return nil }
      return id
    }
    guard let once = option("allow_once") else { return nil }
    allow = once
    reject = option("reject_once")
    if let command = raw["CommandLine"] as? String, !command.isEmpty,
      Set(raw.keys).isSubset(of: ["CommandLine", "Cwd"]), raw["Cwd"] == nil || raw["Cwd"] is String
    {
      name = "允许 Gemini 运行这条命令吗？"
      action = command + ((raw["Cwd"] as? String).map { "\n\n目录  " + $0 } ?? "")
    } else {
      name = "允许 Gemini 执行这次操作吗？"
      let title = call["title"] as? String ?? call["kind"] as? String ?? ""
      action = title.isEmpty ? detail : title + "\n" + detail
    }
  }
}

struct ChoicePrompt: Identifiable {
  let receivedAt = Date()
  let id = UUID()
  let question: String
  let options: [String]
  let details: [String]
  let multiple: Bool
  let permission: ToolPermission?
  init(permission: ToolPermission) {
    self.permission = permission
    question = permission.name
    options = []
    details = []
    multiple = false
  }
  init(_ data: JSON) throws {
    guard let text = data["question"] as? String ?? data["title"] as? String,
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      data["isSecret"] as? Bool != true
    else { throw Fail("无法在群聊内显示此问题。") }
    permission = nil
    question = text
    multiple = data["is_multi_select"] as? Bool == true
    let rows = data["options"] as? [JSON] ?? []
    options = data["options"] as? [String] ?? rows.map { $0["label"] as? String ?? "" }
    details = rows.map { $0["description"] as? String ?? "" }
  }
}

// Each request has a unique identity, including repeated questions from one agent.
final class ChoiceWait {
  let arrived = DispatchTime.now().uptimeNanoseconds
  let prompt: ChoicePrompt
  let isAsync: Bool
  private let condition = NSCondition()
  private var answer: [String]?
  private var cancelled = false
  func cancel() {
    condition.lock()
    cancelled = true
    condition.signal()
    condition.unlock()
  }
  init(_ prompt: ChoicePrompt, isAsync: Bool = false) {
    self.prompt = prompt
    self.isAsync = isAsync
  }
  func resolve(_ value: [String]) {
    condition.lock()
    defer { condition.unlock() }
    if answer == nil {
      answer = value
      condition.signal()
    }
  }
  func wait() throws -> [String] {
    condition.lock()
    defer { condition.unlock() }
    while answer == nil && !cancelled { condition.wait() }
    guard let answer, !cancelled else { throw Skip() }
    return answer
  }
}

struct ApprovalStopped: Error {
  let message: String
}

private struct WarmStale: Error {}

final class CLIWarmPool {
  struct Key: Equatable {
    let target: Participant
    let directory: String
    let directoryArgs: [String]
  }
  private struct Ready {
    let key: Key
    let rpc: RPCConnection
    let initInfo: JSON?
    let timer: DispatchWorkItem
  }
  private let lock = NSLock()
  private let queue = DispatchQueue(label: "Relay.warm", qos: .utility, attributes: .concurrent)
  private var ready = [Participant: Ready]()
  private var warming = [Participant: (key: Key, token: UUID, rpc: RPCConnection?)]()
  private var closed = false
  private let idleTTL: TimeInterval = 120

  func take(for key: Key) -> (rpc: RPCConnection, initInfo: JSON?)? {
    var stale: RPCConnection?
    let result: (RPCConnection, JSON?)? = lock.withLock {
      guard let entry = ready[key.target] else { return nil }
      ready.removeValue(forKey: key.target)
      entry.timer.cancel()
      if entry.key == key && entry.rpc.process.isRunning {
        return (entry.rpc, entry.initInfo)
      }
      stale = entry.rpc
      return nil
    }
    stale?.close()
    return result
  }

  private func setReadyLocked(key: Key, rpc: RPCConnection, initInfo: JSON?) {
    let timer = DispatchWorkItem { [weak self, rpc] in self?.expire(target: key.target, conn: rpc) }
    ready[key.target] = Ready(key: key, rpc: rpc, initInfo: initInfo, timer: timer)
    queue.asyncAfter(deadline: .now() + idleTTL, execute: timer)
  }

  func schedule(
    key: Key, executable: URL, arguments: [String], directory: URL, env: [String: String],
    delay: TimeInterval
  ) {
    var oldReady: RPCConnection?
    var oldWarming: RPCConnection?
    let token = UUID()
    let shouldStart: Bool = lock.withLock {
      guard !closed else { return false }
      if let entry = ready[key.target], entry.key == key, entry.rpc.process.isRunning {
        entry.timer.cancel()
        setReadyLocked(key: entry.key, rpc: entry.rpc, initInfo: entry.initInfo)
        return false
      }
      if warming[key.target]?.key == key { return false }
      if let prev = ready.removeValue(forKey: key.target) {
        prev.timer.cancel()
        oldReady = prev.rpc
      }
      oldWarming = warming.removeValue(forKey: key.target)?.rpc
      warming[key.target] = (key, token, nil)
      return true
    }
    oldReady?.close()
    oldWarming?.close()
    guard shouldStart else { return }
    let work = { [weak self] in
      guard let self else { return }
      let conn = RPCConnection()
      conn.process.environment = env
      let valid: Bool = self.lock.withLock {
        guard !self.closed, self.warming[key.target]?.token == token else { return false }
        self.warming[key.target]?.rpc = conn
        return true
      }
      guard valid else { return }
      do {
        try conn.start(executable, arguments, in: directory)
        let info: JSON?
        if key.target == .gemini {
          info = try conn.result("initialize", CLIJob.acpInitializeParams)
        } else {
          try conn.initializeCodex(experimental: true)
          info = nil
        }
        guard conn.process.isRunning else { throw WarmStale() }
        var discard = false
        self.lock.withLock {
          guard !self.closed, self.warming[key.target]?.token == token else {
            discard = true
            return
          }
          self.warming.removeValue(forKey: key.target)
          self.setReadyLocked(key: key, rpc: conn, initInfo: info)
        }
        if discard { conn.close() }
      } catch {
        conn.close()
        self.lock.withLock {
          if self.warming[key.target]?.token == token { self.warming.removeValue(forKey: key.target) }
        }
      }
    }
    if delay > 0 { queue.asyncAfter(deadline: .now() + delay, execute: work) }
    else { queue.async(execute: work) }
  }

  private func expire(target: Participant, conn: RPCConnection) {
    let removed: RPCConnection? = lock.withLock {
      guard let entry = ready[target], entry.rpc === conn else { return nil }
      ready.removeValue(forKey: target)
      return entry.rpc
    }
    removed?.close()
  }

  func shutdown() {
    let conns: [RPCConnection] = lock.withLock {
      closed = true
      ready.values.forEach { $0.timer.cancel() }
      let list = ready.values.map(\.rpc) + warming.values.compactMap(\.rpc)
      ready.removeAll()
      warming.removeAll()
      return list
    }
    conns.forEach { $0.close() }
  }
}

final class CLIJob {
  fileprivate static let acpInitializeParams: JSON = [
    "protocolVersion": 1, "clientInfo": ["name": "relay", "version": "0.10"],
    "clientCapabilities": ["terminal": false],
  ]
  private static let archiveLock = NSLock()
  private static let archiveQueue = DispatchQueue(
    label: "Relay.archive", qos: .utility, attributes: .concurrent)
  private static var archivedThreads = Set<String>()
  private static var pendingArchives = [String: DispatchGroup]()
  private static var activeArchiveRPCs = [UUID: RPCConnection]()
  private static let warmPool = CLIWarmPool()

  private static func markArchived(_ threadID: String) {
    archiveLock.withLock { _ = archivedThreads.insert(threadID) }
  }

  private static func takeArchived(_ threadID: String) -> Bool {
    archiveLock.withLock { archivedThreads.remove(threadID) != nil }
  }

  private static func waitPendingArchive(for threadID: String) {
    archiveLock.withLock { pendingArchives[threadID] }?.wait()
  }

  private static func archiveThread(_ threadID: String, on rpc: RPCConnection) {
    guard rpc.process.isRunning else { return }
    let timeout = DispatchWorkItem { [proc = rpc.process] in terminateProcess(proc) }
    DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: timeout)
    defer { timeout.cancel() }
    if (try? rpc.result("thread/archive", ["threadId": threadID])) != nil {
      markArchived(threadID)
    }
  }

  private static func archiveInBackground(threadID: String, rpc: RPCConnection) {
    let token = UUID()
    let group = DispatchGroup()
    group.enter()
    archiveLock.withLock {
      pendingArchives[threadID] = group
      activeArchiveRPCs[token] = rpc
    }
    archiveQueue.async {
      defer {
        rpc.close()
        archiveLock.withLock {
          activeArchiveRPCs.removeValue(forKey: token)
          if pendingArchives[threadID] === group { pendingArchives.removeValue(forKey: threadID) }
        }
        group.leave()
      }
      archiveThread(threadID, on: rpc)
    }
  }

  private static func processEnvironment() -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    env["PATH"] =
      (env["PATH"] ?? "/usr/bin:/bin") + ":/opt/homebrew/bin:/usr/local/bin:" + NSHomeDirectory()
      + "/.local/bin"
    return env
  }

  private static func launchSpec(
    for target: Participant, config: IndependentConfig
  ) throws -> (key: CLIWarmPool.Key, executable: URL, arguments: [String]) {
    let geminiTarget = target == .gemini
    let executable = geminiTarget ? try agyExecutable() : URL(fileURLWithPath: cli)
    let arguments =
      geminiTarget
      ? ["acp"] + config.directoryArgs
      : ["app-server", "--stdio", "--enable", "default_mode_request_user_input"]
    let key = CLIWarmPool.Key(
      target: target, directory: config.directory.path,
      directoryArgs: geminiTarget ? config.directoryArgs : [])
    return (key, executable, arguments)
  }

  static func prewarm(for target: Participant, config: IndependentConfig) {
    #if !RELAY_TESTS
      guard let spec = try? launchSpec(for: target, config: config) else { return }
      warmPool.schedule(
        key: spec.key, executable: spec.executable, arguments: spec.arguments,
        directory: config.directory, env: processEnvironment(),
        delay: target == .gemini ? 0.25 : 0.1)
    #endif
  }

  static func shutdown() {
    warmPool.shutdown()
    let groups = archiveLock.withLock { Array(pendingArchives.values) }
    let deadline = DispatchTime.now() + 0.5
    for group in groups { _ = group.wait(timeout: deadline) }
    let remaining = archiveLock.withLock { Array(activeArchiveRPCs.values) }
    for conn in remaining { conn.close() }
  }

  var activity = ActivityFeed()
  private var outputs = ReplyFiles()
  private(set) var files = [URL]()
  private let roomID: UUID
  init(roomID: UUID = UUID()) { self.roomID = roomID }
  private var rpc = RPCConnection()
  private var usingWarm = false
  private var process: Process { rpc.process }
  private var acp: Bool { rpc.acp }
  private let lock = NSCondition()
  private var cancelled = false
  private var waiting: ChoiceWait?
  private var onReceipt: ((String) -> Void)?
  private func acknowledge() {
    onReceipt?(session)
    onReceipt = nil
  }
  private var session = ""
  private var turn = ""
  enum SteerOutcome { case accepted, rejected, cancelled }
  private var activeTurn: (threadId: String, turnId: String)?
  private var pendingSteers = [Int: (SteerOutcome) -> Void]()
  // The preview never supplies the final result. Batch deltas before updating the UI.
  private var text = ""
  private var asyncMessages = [String]()
  private var asyncFallbackText = ""
  private var messageID: String?
  private var pendingDelta = ""
  private var pendingReplace = false
  private var previewAccumulated = ""
  private var scheduled = false
  var onPreview: ((String) -> Void)?

  private func preview(_ value: String, replace: Bool = false) {
    guard onPreview != nil else { return }
    let schedule = lock.withLock {
      if replace {
        pendingDelta = value
        pendingReplace = true
      } else {
        pendingDelta += value
      }
      guard !scheduled else { return false }
      scheduled = true
      return true
    }
    guard schedule else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
      guard let self else { return }
      let (delta, replace) = lock.withLock {
        self.scheduled = false
        let d = self.pendingDelta
        let r = self.pendingReplace
        self.pendingDelta = ""
        self.pendingReplace = false
        return (d, r)
      }
      if replace { self.previewAccumulated = delta }
      else if !delta.isEmpty { self.previewAccumulated += delta }
      onPreview?(self.previewAccumulated)
    }
  }

  private var questions = [JSON]()
  private var permissionIssue: String?
  private(set) var autoForked = false
  private var approvals = CodexApprovals()
  private var geminiCalls = [String: JSON]()
  private var choice: ((ChoiceWait) -> Void)?
  private var onAsyncQuestions: (([ChoicePrompt]) -> Void)?
  private func failPendingSteers(_ outcome: SteerOutcome = .rejected) {
    let callbacks: [(SteerOutcome) -> Void] = lock.withLock {
      activeTurn = nil
      let list = Array(pendingSteers.values)
      pendingSteers.removeAll()
      return list
    }
    for cb in callbacks { cb(outcome) }
  }
  func steer(_ text: String, completion: @escaping (SteerOutcome) -> Void) {
    let target: (conn: RPCConnection, threadId: String, turnId: String, id: Int)? = lock.withLock {
      guard !cancelled, !rpc.acp, rpc.process.isRunning, let active = activeTurn else { return nil }
      let id = rpc.reserveID()
      pendingSteers[id] = completion
      return (rpc, active.threadId, active.turnId, id)
    }
    guard let target else {
      completion(lock.withLock { cancelled } ? .cancelled : .rejected)
      return
    }
    let params: JSON = [
      "threadId": target.threadId,
      "expectedTurnId": target.turnId,
      "input": [["type": "text", "text": text] as JSON],
    ]
    do {
      try target.conn.send(["method": "turn/steer", "params": params, "id": target.id])
    } catch {
      let cb = lock.withLock { pendingSteers.removeValue(forKey: target.id) }
      cb?(.rejected)
    }
  }
  func cancel() {
    lock.lock()
    cancelled = true
    activeTurn = nil
    let current = rpc.process
    let request = waiting
    let steers = Array(pendingSteers.values)
    pendingSteers.removeAll()
    lock.broadcast()
    lock.unlock()
    terminateProcess(current)
    request?.cancel()
    for cb in steers { cb(.cancelled) }
  }
  private func sleepBeforeRetry(_ seconds: TimeInterval) throws {
    let deadline = Date().addingTimeInterval(seconds)
    lock.lock()
    defer { lock.unlock() }
    while !cancelled && Date() < deadline {
      lock.wait(until: deadline)
    }
    if cancelled { throw Skip() }
  }
  static func isTransientAuthError(_ error: Error) -> Bool {
    let text = (error as? ResumeFailure)?.message ?? error.localizedDescription
    let lower = text.lowercased()
    return ["authentication required", "unauthenticated", "auth required", "not authenticated",
      "需要认证", "身份验证"].contains(where: lower.contains)
  }
  private func ask(_ raw: JSON) throws -> [String] { try ask(ChoicePrompt(raw)) }
  private func ask(_ prompt: ChoicePrompt) throws -> [String] {
    let request = ChoiceWait(prompt)
    try lock.withLock {
      guard !cancelled, process.isRunning else {
        throw cancelled ? Skip() : Fail("模型连接已结束，未收到完整回复。")
      }
      waiting = request
    }
    choice?(request)
    defer { lock.withLock { waiting = nil } }
    do {
      return try request.wait()
    } catch is Skip {
      throw lock.withLock { cancelled } ? Skip() : Fail("模型连接已结束，未收到完整回复。")
    }
  }
  private func askText(_ data: JSON) throws -> String {
    let selected = try ask(data)
    return selected.isEmpty
      ? "User skipped this question. No option was selected or authorized. Continue only where no decision is required."
      : selected.joined(separator: "、")
  }
  private func request(_ name: String, _ params: JSON) throws -> JSON {
    try rpc.result(name, params, onSent: {
      // A successful pipe write ends sending, but cannot confirm delivery.
      if name == "session/prompt" || name == "turn/start" { activity.update(.waiting) }
    }, onEvent: handle)
  }
  private static func isMeaningful(_ value: Any) -> Bool {
    if value is NSNull { return false }
    if let text = value as? String { return !text.isEmpty }
    if let dict = value as? JSON { return !dict.isEmpty }
    return true
  }
  private func permissionOutcome(_ params: JSON) throws -> JSON {
    let cancel: JSON = ["outcome": "cancelled"]
    guard !turn.isEmpty, params["sessionId"] as? String == session else { return cancel }
    acknowledge()
    var call = params["toolCall"] as? JSON ?? [:]
    guard let id = call["toolCallId"] as? String, !id.isEmpty else {
      permissionIssue = "无法确认 Gemini 请求的操作，未授权。"
      return cancel
    }
    if let matching = geminiCalls[id] {
      call.merge(matching) { current, cached in Self.isMeaningful(current) ? current : cached }
    }
    guard let permission = ToolPermission(call, options: params["options"] as? [JSON] ?? []) else {
      permissionIssue = "Gemini 未提供操作详情或单次授权选项，未授权。"
      return cancel
    }
    let decision = try ask(ChoicePrompt(permission: permission))
    if decision == [permission.allow] {
      permissionIssue = nil
      return ["outcome": "selected", "optionId": permission.allow]
    }
    permissionIssue = "已拒绝这次操作，Gemini 没有继续回复。"
    guard let reject = permission.reject else { return cancel }
    return ["outcome": "selected", "optionId": reject]
  }
  private func combinedReplyText() -> String {
    let main = text.trimmingCharacters(in: .newlines)
    let updates = asyncMessages.filter { msg in
      let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
      return !trimmed.isEmpty && (main.isEmpty || !main.contains(trimmed))
    }
    if !updates.isEmpty {
      return (updates + (main.isEmpty ? [] : [main])).joined(separator: "\n\n")
    }
    if !main.isEmpty { return text }
    return asyncFallbackText
  }
  private func handle(_ msg: JSON) throws {
    guard let method = msg["method"] as? String else {
      if let id = msg["id"] as? Int,
        let cb = lock.withLock({ pendingSteers.removeValue(forKey: id) })
      {
        cb(msg["error"] == nil ? .accepted : .rejected)
      }
      return
    }
    let p = msg["params"] as? JSON ?? [:]
    if let id = msg["id"], !(id is NSNull) {
      if acp && method == "session/request_permission" {
        let outcome = try permissionOutcome(p)
        try rpc.send(["id": id, "result": ["outcome": outcome]])
        return
      }
      guard !acp, !turn.isEmpty, p["threadId"] as? String == session, p["turnId"] as? String == turn
      else {
        try rpc.send(["id": id, "error": ["code": -32601, "message": "Unsupported request"]])
        return
      }
      if let kind = CodexApprovals.Request(rawValue: method) {
        var presented = false
        let reply = try approvals.respond(kind, p) { permission in
          presented = true
          return try ask(ChoicePrompt(permission: permission))
        }
        if !presented {
          permissionIssue = "无法核对 GPT 请求的操作，未授权。"
        } else if reply["decision"] as? String == "cancel" {
          permissionIssue = "已拒绝操作，GPT 本轮已结束。"
        } else {
          permissionIssue = nil
        }
        try rpc.send(["id": id, "result": reply])
      } else if method == "item/tool/call", p["tool"] as? String == "relay_ask",
        let args = p["arguments"] as? JSON
      {
        let answer = try askText(args)
        try rpc.send([
          "id": id,
          "result": ["success": true, "contentItems": [["type": "inputText", "text": answer]]]
            as JSON,
        ])
      } else if method == "item/tool/requestUserInput", let list = p["questions"] as? [JSON] {
        var answers = JSON()
        for raw in list {
          guard let key = raw["id"] as? String else { throw Fail("缺少问题编号。") }
          answers[key] = ["answers": try ask(raw)]
        }
        try rpc.send(["id": id, "result": ["answers": answers]])
      } else {
        try rpc.send(["id": id, "error": ["code": -32601, "message": "Unsupported request"]])
      }
      return
    }
    if acp {
      guard method == "session/update", !session.isEmpty, p["sessionId"] as? String == session,
        let update = p["update"] as? JSON
      else { return }
      if update["sessionUpdate"] as? String == "usage_update" {
        activity.gemini(update)
        return
      }
      guard !turn.isEmpty else { return }
      activity.gemini(update)
      // ACP's session/prompt response marks completion. Only new turn events
      // count as delivery, never session metadata or restored history.
      let kind = update["sessionUpdate"] as? String
      if (kind == "tool_call" || kind == "tool_call_update"), let id = update["toolCallId"] as? String {
        let status = update["status"] as? String
        if status == "completed" || status == "failed" {
          geminiCalls[id] = nil
        } else {
          let details = update.filter {
            ["rawInput", "kind", "title"].contains($0.key) && Self.isMeaningful($0.value)
          }
          geminiCalls[id, default: [:]].merge(details) { _, next in next }
        }
      }
      if kind == "agent_message_chunk" || kind == "agent_thought_chunk" || kind == "tool_call" {
        acknowledge()
      }
      if kind == "agent_message_chunk", let content = update["content"] as? JSON {
        if let value = content["text"] as? String, !value.isEmpty {
          text += value
          preview(value)
        }
        outputs.gemini(content)
      }
      if update["name"] as? String == "ask_question", update["status"] as? String == "pending",
        let args = update["rawInput"] as? JSON, let list = args["questions"] as? [JSON]
      {
        questions = list
      }
      return
    }
    guard !turn.isEmpty, p["threadId"] as? String == session,
      p["turnId"] as? String == turn else { return }
    approvals.observe(method, p)
    activity.codex(method, p)
    if method == "item/agentMessage/delta" {
      if let messageID, p["itemId"] as? String == messageID, let delta = p["delta"] as? String {
        preview(delta)
      }
      return
    }
    guard let item = p["item"] as? JSON else { return }
    if method == "item/completed" { outputs.codex(item) }
    guard item["type"] as? String == "agentMessage" else { return }
    let id = item["id"] as? String
    let commentary = item["phase"] as? String == "commentary"
    let asyncDelivery = item["delivery"] as? String == "async"
    if method == "item/started", !commentary, !asyncDelivery {
      messageID = id
      let initial = item["text"] as? String ?? ""
      let prefix = asyncMessages.isEmpty ? "" : asyncMessages.joined(separator: "\n\n") + "\n\n"
      preview(prefix + initial, replace: true)
    } else if method == "item/completed" {
      if messageID == id {
        messageID = nil
        if commentary { preview(combinedReplyText(), replace: true) }
      }
      if asyncDelivery {
        if let list = item["questions"] as? [JSON], !list.isEmpty {
          let prompts = list.compactMap { try? ChoicePrompt($0) }
          if !prompts.isEmpty {
            if let fallback = item["text"] as? String,
              !fallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
              asyncFallbackText = fallback
            }
            onAsyncQuestions?(prompts)
            return
          }
        }
        if let value = item["text"] as? String,
          !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
          asyncMessages.append(value)
          preview(combinedReplyText(), replace: true)
        }
        return
      }
      // The completed item can revise the streamed text. Never append it a second time.
      if !commentary, let value = item["text"] as? String, !value.isEmpty {
        text = value
        preview(combinedReplyText(), replace: true)
      }
    }
  }
  static let tool: JSON = [
    "type": "function", "name": "relay_ask",
    "description":
      "Ask the user to choose between options or give a custom answer in Relay. When the user needs to make a choice, use this tool and wait for the real answer. Never use it for permissions or secrets.",
    "inputSchema": [
      "type": "object",
      "properties": [
        "question": ["type": "string"],
        "options": ["type": "array", "items": ["type": "string"]] as JSON,
      ], "required": ["question", "options"], "additionalProperties": false,
    ] as JSON,
  ]
  struct ResumeFailure: Error {
    let message: String
    let canFork: Bool
  }

  // Retry is offered only before turn/start or session/prompt. Once a question
  // may have reached the model, a second send could repeat an action.
  private func openSession(
    _ params: JSON, previous: String?, fork: Bool, canFork: Bool, unarchived: Bool = false
  ) throws {
    var didUnarchive = unarchived
    if !acp, !didUnarchive, let previous {
      Self.waitPendingArchive(for: previous)
      if Self.takeArchived(previous) {
        do {
          _ = try request("thread/unarchive", ["threadId": previous])
          didUnarchive = true
        } catch is Skip {
          throw Skip()
        } catch {
          if usingWarm && !process.isRunning && !lock.withLock({ cancelled }) {
            Self.markArchived(previous)
            throw WarmStale()
          }
          // Thread may have been unarchived externally; continue to resume/fork.
        }
      }
    }
    let prefix = acp ? "session/" : "thread/"
    let method = prefix + (previous == nil ? (acp ? "new" : "start") : (fork ? "fork" : "resume"))
    do {
      if fork && (previous == nil || !canFork) { throw Fail("当前会话无法创建分支。") }
      let result = try request(method, params)
      let id = acp ? result["sessionId"] as? String : (result["thread"] as? JSON)?["id"] as? String
      guard let id, UUID(uuidString: id) != nil,
        previous == nil || (fork ? previous != id : previous == id)
      else { throw Fail("未能确认会话。") }
      session = id
    } catch {
      if usingWarm && !process.isRunning && !lock.withLock({ cancelled }) { throw WarmStale() }
      guard previous != nil || (acp && Self.isTransientAuthError(error)) else { throw error }
      let reason = (error as? Fail)?.description ?? error.localizedDescription
      if !acp, !didUnarchive, let previous, reason.contains("is archived") {
        do {
          _ = try request("thread/unarchive", ["threadId": previous])
          _ = Self.takeArchived(previous)
        } catch {
          let detail = (error as? Fail)?.description ?? error.localizedDescription
          throw ResumeFailure(message: "无法取消归档原对话。" + detail, canFork: canFork)
        }
        try openSession(params, previous: previous, fork: fork, canFork: canFork, unarchived: true)
        return
      }
      if !fork, previous != nil, canFork, reason.contains("already has an active writer") {
        var forkParams = params
        if !acp { forkParams["deferGoalContinuation"] = true }
        autoForked = true
        try openSession(
          forkParams, previous: previous, fork: true, canFork: canFork, unarchived: didUnarchive)
        return
      }
      let message = reason.contains("already has an active writer")
        ? "Codex 正在占用这条对话。释放后可重试，或在新分支继续。"
        : (previous == nil ? "无法新建对话。" : (fork ? "无法创建分支。" : "无法恢复原对话。")) + reason
      throw ResumeFailure(message: message, canFork: previous != nil && canFork)
    }
  }

  private func detachRPC() -> RPCConnection? {
    lock.withLock {
      guard !cancelled, rpc.process.isRunning else { return nil }
      let current = rpc
      current.process.terminationHandler = nil
      rpc = RPCConnection()
      return current
    }
  }

  private func gpt(
    _ config: IndependentConfig, _ q: Question, _ previous: String?, fork: Bool,
    initialized: Bool = false
  ) throws {
    if !initialized {
      try rpc.initializeCodex(experimental: true)
    }
    var p: JSON = [
      "model": config.gpt.id, "cwd": config.directory.path,
      "runtimeWorkspaceRoots": config.roots.map { $0.path },
    ]
    if let previous {
      p["threadId"] = previous
      p["excludeTurns"] = true
    } else {
      p["dynamicTools"] = [Self.tool]
    }
    if fork { p["deferGoalContinuation"] = true }
    try openSession(p, previous: previous, fork: fork, canFork: true)
    // Archive Relay's Codex thread when the turn ends so it stays out of Codex Desktop's sidebar.
    defer {
      turn = ""
      failPendingSteers()
      if !session.isEmpty && !lock.withLock({ cancelled }) && process.isRunning {
        #if RELAY_TESTS
          Self.archiveThread(session, on: rpc)
        #else
          if let detached = detachRPC() {
            Self.archiveInBackground(threadID: session, rpc: detached)
          }
        #endif
      }
    }
    var args: JSON = ["threadId": session, "model": config.gpt.id, "input": try q.inputParts(gemini: false)]
    if !config.gpt.effort.isEmpty { args["effort"] = config.gpt.effort }
    var early = [JSON]()
    let response = try rpc.result("turn/start", args, onSent: {
      activity.update(.waiting)
    }, onEvent: { msg in
      early.append(msg)
    })
    guard let id = (response["turn"] as? JSON)?["id"] as? String else { throw Fail("GPT 未开始回复。") }
    turn = id
    lock.withLock { activeTurn = (session, id) }
    acknowledge()
    func finishIfCompleted(_ msg: JSON) throws -> Bool {
      try handle(msg)
      guard msg["method"] as? String == "turn/completed", let params = msg["params"] as? JSON,
        params["threadId"] as? String == session,
        let t = params["turn"] as? JSON, t["id"] as? String == turn
      else { return false }
      failPendingSteers()
      if let permissionIssue, t["status"] as? String == "interrupted" {
        throw ApprovalStopped(message: permissionIssue)
      }
      guard t["status"] as? String == "completed" else {
        throw Fail((t["error"] as? JSON)?["message"] as? String ?? "GPT 本轮未完成。")
      }
      return true
    }
    for msg in early {
      if try finishIfCompleted(msg) { return }
    }
    while true {
      if try finishIfCompleted(try rpc.next()) { return }
    }
  }
  private func gemini(
    _ config: IndependentConfig, _ q: Question, _ previous: String?, fork: Bool,
    initInfo: JSON? = nil
  ) throws {
    let info = try initInfo ?? request("initialize", Self.acpInitializeParams)
    var p: JSON = ["cwd": config.directory.path, "mcpServers": []]
    if let previous { p["sessionId"] = previous }
    let capabilities = info["agentCapabilities"] as? JSON
    let sessions = capabilities?["sessionCapabilities"] as? JSON
    try openSession(p, previous: previous, fork: fork, canFork: sessions?["fork"] is JSON)
    _ = try request("session/set_model", ["sessionId": session, "modelId": config.gemini.id])
    turn = q.marker
    var parts = try q.inputParts(gemini: true)
    while true {
      text = ""
      outputs = ReplyFiles()
      questions = []
      geminiCalls.removeAll()
      permissionIssue = nil
      let response = try request(
        "session/prompt", ["sessionId": session, "prompt": parts])
      if let permissionIssue, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        throw Fail(permissionIssue)
      }
      guard response["stopReason"] as? String == "end_turn" else {
        throw Fail(permissionIssue ?? "Gemini 本轮未完成。")
      }
      acknowledge()
      if questions.isEmpty { return }
      preview("", replace: true)
      var replies = [String]()
      for (index, raw) in questions.enumerated() {
        let answer = try askText(raw)
        replies.append("A" + String(index + 1) + ": " + answer)
      }
      parts = [["type": "text", "text": replies.joined(separator: "\n")]]
    }
  }
  private func installTerminationHandler(on connection: RPCConnection) {
    connection.process.terminationHandler = { [weak self] _ in
      self?.lock.withLock { self?.waiting }?.cancel()
    }
  }
  private func adoptWarm(_ key: CLIWarmPool.Key) throws -> JSON? {
    try lock.withLock {
      guard !cancelled else { throw Skip() }
      guard let warm = Self.warmPool.take(for: key) else { return nil }
      rpc = warm.rpc
      usingWarm = true
      installTerminationHandler(on: rpc)
      return warm.initInfo
    }
  }
  private func startProcess(
    _ executable: URL, _ arguments: [String], in directory: URL, env: [String: String], fresh: Bool
  ) throws {
    let target: RPCConnection = try lock.withLock {
      guard !cancelled else { throw Skip() }
      if fresh { rpc = RPCConnection() }
      usingWarm = false
      rpc.process.environment = env
      installTerminationHandler(on: rpc)
      return rpc
    }
    try target.start(executable, arguments, in: directory)
    if lock.withLock({ cancelled }) {
      target.close()
      throw Skip()
    }
  }
  func run(
    _ config: IndependentConfig, _ q: Question, previous: String?, fork: Bool,
    choice: @escaping (ChoiceWait) -> Void,
    asyncQuestions: @escaping ([ChoicePrompt]) -> Void = { _ in },
    started: @escaping (String) -> Void
  ) throws -> String {
    self.choice = choice
    self.onAsyncQuestions = asyncQuestions
    self.onReceipt = started
    let spec = try Self.launchSpec(for: q.target, config: config)
    let env = Self.processEnvironment()
    var warmInitInfo = try adoptWarm(spec.key)
    if !usingWarm {
      try startProcess(spec.executable, spec.arguments, in: config.directory, env: env, fresh: false)
    }
    func restartFresh(after delay: TimeInterval = 0) throws {
      rpc.close()
      if delay > 0 { try sleepBeforeRetry(delay) }
      session = ""
      warmInitInfo = nil
      try startProcess(spec.executable, spec.arguments, in: config.directory, env: env, fresh: true)
    }
    defer {
      rpc.close()
      self.choice = nil
      self.onAsyncQuestions = nil
      self.onReceipt = nil
    }
    if acp {
      let delays: [TimeInterval] = {
        #if RELAY_TESTS
          [0.02, 0.04]
        #else
          [0.8, 1.6]
        #endif
      }()
      var attempt = 0
      while true {
        do {
          try gemini(config, q, previous, fork: fork, initInfo: warmInitInfo)
          break
        } catch {
          // Only auto-retry before session/prompt is sent, using a fresh agy acp process.
          guard turn.isEmpty, usingWarm || (attempt < delays.count && Self.isTransientAuthError(error)) else {
            throw error
          }
          if usingWarm {
            try restartFresh()
          } else {
            let delay = delays[attempt]
            attempt += 1
            try restartFresh(after: delay)
          }
        }
      }
    } else {
      do {
        try gpt(config, q, previous, fork: fork, initialized: usingWarm)
      } catch is WarmStale {
        try restartFresh()
        try gpt(config, q, previous, fork: fork, initialized: false)
      }
    }
    guard !lock.withLock({ cancelled }) else { throw Skip() }
    let finalReply = combinedReplyText()
    files = outputs.resolve(finalReply, room: roomID, roots: config.roots)
    guard !files.isEmpty || !finalReply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw Fail(permissionIssue ?? "未收到完整回复。")
    }
    return finalReply
  }
}
