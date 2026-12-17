import Cocoa
import SwiftUI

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
    guard let text = data["question"] as? String, !text.isEmpty, data["isSecret"] as? Bool != true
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
  private let condition = NSCondition()
  private var answer: [String]?
  private var cancelled = false
  func cancel() {
    condition.lock()
    cancelled = true
    condition.signal()
    condition.unlock()
  }
  init(_ prompt: ChoicePrompt) { self.prompt = prompt }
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

final class CLIJob {
  var activity = ActivityFeed()
  private var outputs = ReplyFiles()
  private(set) var files = [URL]()
  private let roomID: UUID
  init(roomID: UUID = UUID()) { self.roomID = roomID }
  private var rpc = RPCConnection()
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
  // The preview never supplies the final result. Batch deltas before updating the UI.
  private var text = ""
  private var messageID: String?
  private var draft = ""
  private var scheduled = false
  var onPreview: ((String) -> Void)?

  private func preview(_ value: String, replace: Bool = false) {
    guard onPreview != nil else { return }
    let schedule = lock.withLock {
      if replace { draft = value } else { draft += value }
      guard !scheduled else { return false }
      scheduled = true
      return true
    }
    guard schedule else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
      guard let self else { return }
      let snapshot = lock.withLock {
        self.scheduled = false
        return self.draft
      }
      onPreview?(snapshot)
    }
  }

  private var questions = [JSON]()
  private var permissionIssue: String?
  private(set) var autoForked = false
  private var approvals = CodexApprovals()
  private var geminiCalls = [String: JSON]()
  private var choice: ((ChoiceWait) -> Void)?
  func cancel() {
    lock.lock()
    cancelled = true
    let current = rpc.process
    let request = waiting
    lock.broadcast()
    lock.unlock()
    terminateProcess(current)
    request?.cancel()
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
    let text: String
    if let failure = error as? ResumeFailure { text = failure.message }
    else if let fail = error as? Fail { text = fail.description }
    else { text = error.localizedDescription }
    let lower = text.lowercased()
    return lower.contains("authentication required")
      || lower.contains("unauthenticated")
      || lower.contains("auth required")
      || lower.contains("not authenticated")
      || text.contains("需要认证")
      || text.contains("身份验证")
  }
  private func ask(_ raw: JSON) throws -> [String] {
    try ask(ChoicePrompt(raw))
  }
  private func ask(_ prompt: ChoicePrompt) throws -> [String] {
    let request = ChoiceWait(prompt)
    lock.lock()
    if cancelled || !process.isRunning {
      let stopped = cancelled
      lock.unlock()
      throw stopped ? Skip() : Fail("模型连接已结束，未收到完整回复。")
    }
    waiting = request
    lock.unlock()
    choice?(request)
    defer {
      lock.lock()
      waiting = nil
      lock.unlock()
    }
    do {
      return try request.wait()
    } catch is Skip {
      let stopped = lock.withLock { cancelled }
      throw stopped ? Skip() : Fail("模型连接已结束，未收到完整回复。")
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
  private func handle(_ msg: JSON) throws {
    guard let method = msg["method"] as? String else { return }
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
    if method == "item/started", !commentary {
      messageID = id
      preview(item["text"] as? String ?? "", replace: true)
    } else if method == "item/completed" {
      if messageID == id {
        messageID = nil
        if commentary { preview("", replace: true) }
      }
      // The completed item can revise the streamed text. Never append it a second time.
      if !commentary, let value = item["text"] as? String, !value.isEmpty {
        text = value
        preview(value, replace: true)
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
    let method: String
    if previous == nil { method = acp ? "session/new" : "thread/start" }
    else if fork { method = acp ? "session/fork" : "thread/fork" }
    else { method = acp ? "session/resume" : "thread/resume" }
    do {
      if fork && (previous == nil || !canFork) { throw Fail("当前会话无法创建分支。") }
      let result = try request(method, params)
      let id = acp ? result["sessionId"] as? String : (result["thread"] as? JSON)?["id"] as? String
      guard let id, UUID(uuidString: id) != nil,
        previous == nil || (fork ? previous != id : previous == id)
      else { throw Fail("未能确认会话。") }
      session = id
    } catch where previous != nil || (acp && Self.isTransientAuthError(error)) {
      let reason = (error as? Fail)?.description ?? error.localizedDescription
      if !acp, !unarchived, let previous, reason.contains("is archived") {
        do {
          _ = try request("thread/unarchive", ["threadId": previous])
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
          forkParams, previous: previous, fork: true, canFork: canFork, unarchived: unarchived)
        return
      }
      let message = reason.contains("already has an active writer")
        ? "Codex 正在占用这条对话。释放后可重试，或在新分支继续。"
        : (previous == nil ? "无法新建对话。" : (fork ? "无法创建分支。" : "无法恢复原对话。")) + reason
      throw ResumeFailure(message: message, canFork: previous != nil && canFork)
    }
  }

  private func gpt(
    _ config: IndependentConfig, _ q: Question, _ previous: String?, fork: Bool
  ) throws {
    try rpc.initializeCodex(experimental: true)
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
      if !session.isEmpty && !lock.withLock({ cancelled }) && process.isRunning {
        let timeout = DispatchWorkItem { [process] in terminateProcess(process) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: timeout)
        defer { timeout.cancel() }
        _ = try? rpc.result("thread/archive", ["threadId": session])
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
    acknowledge()
    func finishIfCompleted(_ msg: JSON) throws -> Bool {
      try handle(msg)
      guard msg["method"] as? String == "turn/completed", let params = msg["params"] as? JSON,
        params["threadId"] as? String == session,
        let t = params["turn"] as? JSON, t["id"] as? String == turn
      else { return false }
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
    _ config: IndependentConfig, _ q: Question, _ previous: String?, fork: Bool
  ) throws {
    let info = try request(
      "initialize",
      [
        "protocolVersion": 1, "clientInfo": ["name": "relay", "version": "0.10"],
        "clientCapabilities": ["terminal": false],
      ])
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
  private func startProcess(
    _ executable: URL, _ arguments: [String], in directory: URL, env: [String: String], fresh: Bool
  ) throws {
    lock.lock()
    do {
      guard !cancelled else { throw Skip() }
      if fresh { rpc = RPCConnection() }
      rpc.process.environment = env
      rpc.process.terminationHandler = { [weak self] _ in
        guard let self else { return }
        self.lock.lock()
        let outstanding = self.waiting
        self.lock.unlock()
        outstanding?.cancel()
      }
      try rpc.start(executable, arguments, in: directory)
      lock.unlock()
    } catch {
      lock.unlock()
      throw error
    }
  }
  func run(
    _ config: IndependentConfig, _ q: Question, previous: String?, fork: Bool,
    choice: @escaping (ChoiceWait) -> Void, started: @escaping (String) -> Void
  ) throws -> String {
    self.choice = choice
    self.onReceipt = started
    let geminiTarget = q.target == .gemini
    let executable = geminiTarget ? try agyExecutable() : URL(fileURLWithPath: cli)
    let arguments =
      geminiTarget
      ? ["acp"] + config.directoryArgs
      : ["app-server", "--stdio", "--enable", "default_mode_request_user_input"]
    var env = ProcessInfo.processInfo.environment
    env["PATH"] =
      (env["PATH"] ?? "/usr/bin:/bin") + ":/opt/homebrew/bin:/usr/local/bin:" + NSHomeDirectory()
      + "/.local/bin"
    try startProcess(executable, arguments, in: config.directory, env: env, fresh: false)
    defer {
      rpc.close()
      self.choice = nil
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
          try gemini(config, q, previous, fork: fork)
          break
        } catch {
          // Only auto-retry before session/prompt is sent, using a fresh agy acp process.
          guard turn.isEmpty, attempt < delays.count, Self.isTransientAuthError(error) else {
            throw error
          }
          let delay = delays[attempt]
          attempt += 1
          rpc.close()
          try sleepBeforeRetry(delay)
          session = ""
          try startProcess(executable, arguments, in: config.directory, env: env, fresh: true)
        }
      }
      if let sample = activity.context {
        activity.context?.compactionLimit = GeminiContext.limit(session: session, sample: sample, latest: true)
      }
    } else {
      try gpt(config, q, previous, fork: fork)
    }
    guard !lock.withLock({ cancelled }) else { throw Skip() }
    files = outputs.resolve(text, room: roomID, roots: config.roots)
    guard !files.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw Fail(permissionIssue ?? "未收到完整回复。")
    }
    return text
  }
}
