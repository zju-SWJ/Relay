import Foundation

// One serial reader per process. A request can receive notifications and tool calls
// before the matching response. Keep protocol decisions in the caller.
final class RPCConnection {
  let process = Process()
  private let input = Pipe(), output = Pipe()
  private var buffer = Data()
  private var sequence = 0
  private(set) var acp = false

  func start(_ executable: URL, _ arguments: [String], in directory: URL) throws {
    acp = arguments.first == "acp"
    process.executableURL = executable
    process.arguments = arguments
    process.currentDirectoryURL = directory
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
  }
  deinit { close() }
  func close() {
    try? input.fileHandleForWriting.close()
    if process.isRunning { process.terminate() }
  }
  func initializeCodex(experimental: Bool = false) throws {
    var params: JSON = ["clientInfo": ["name": "relay", "version": "0.10"]]
    if experimental { params["capabilities"] = ["experimentalApi": true] }
    _ = try result("initialize", params)
    try send(["method": "initialized"])
  }
  func send(_ obj: JSON) throws {
    var data = obj
    if acp { data["jsonrpc"] = "2.0" }
    try input.fileHandleForWriting.write(
      contentsOf: JSONSerialization.data(withJSONObject: data) + Data([10]))
  }
  func next() throws -> JSON {
    while true {
      if let i = buffer.firstIndex(of: 10) {
        let bytes = buffer[..<i]
        buffer = buffer[buffer.index(after: i)...]
        if let msg = try? JSONSerialization.jsonObject(with: bytes) as? JSON { return msg }
      } else {
        while true {
          let bytes = output.fileHandleForReading.availableData
          guard !bytes.isEmpty else { throw Fail("模型连接已结束，未收到完整回复。") }
          buffer.append(bytes)
          if bytes.contains(10) { break }
        }
      }
    }
  }
  func request(_ name: String, _ params: JSON, onSent: () -> Void = {}, onEvent: (JSON) throws -> Void = { _ in }) throws
    -> JSON
  {
    sequence += 1
    try send(["method": name, "params": params, "id": sequence])
    onSent()
    while true {
      let msg = try next()
      if msg["method"] != nil {
        try onEvent(msg)
        continue
      }
      guard msg["id"] as? Int == sequence else { continue }
      return msg
    }
  }
  func result(_ name: String, _ params: JSON, onSent: () -> Void = {}, onEvent: (JSON) throws -> Void = { _ in }) throws
    -> JSON
  {
    let msg = try request(name, params, onSent: onSent, onEvent: onEvent)
    if let error = msg["error"] as? JSON {
      throw Fail(String((error["message"] as? String ?? "请求未完成").prefix(200)))
    }
    return msg["result"] as? JSON ?? [:]
  }
}

// One local app-server per active GPT question. No polling process while idle.
final class CodexReader {
  private var connection: RPCConnection?
  private var paged = true
  private var lastSearch = Date.distantPast

  private func request(_ method: String, _ params: JSON) throws -> JSON {
    let fresh = connection?.process.isRunning != true
    if fresh {
      let rpc = RPCConnection()
      try rpc.start(URL(fileURLWithPath: cli), ["app-server", "--stdio"], in: base)
      connection = rpc
    }
    guard let rpc = connection else { throw Fail("无法启动 Codex") }
    let timeout = DispatchWorkItem { [process = rpc.process] in
      if process.isRunning { process.terminate() }
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + 12, execute: timeout)
    defer { timeout.cancel() }
    do {
      if fresh { try rpc.initializeCodex() }
      return try rpc.request(method, params)
    } catch {
      connection = nil
      throw error
    }
  }
  func models() throws -> [ModelOption] {
    let msg = try request("model/list", [:])
    return ModelOption.codex(msg["result"] as? JSON ?? [:])
  }
  func info(_ thread: String, turns: Bool) throws -> JSON {
    let msg = try request("thread/read", ["threadId": thread, "includeTurns": turns])
    guard let result = msg["result"] as? JSON, let t = result["thread"] as? JSON,
      t["id"] as? String == thread
    else { throw Fail("无法读取 Codex 对话") }
    return t
  }
  func reply(_ thread: String, question: Question, outputs: ([JSON]) -> Void, activity: (ActivityPhase) -> Void) throws -> String? {
    if paged {
      let msg = try request(
        "thread/turns/list",
        ["threadId": thread, "itemsView": "full", "sortDirection": "desc", "limit": 4])
      if let result = msg["result"] as? JSON, let newest = result["data"] as? [JSON] {
        let turns = Array(newest.reversed())
        if turns.contains(where: { hasMarker($0, question) }) || !(result["nextCursor"] is String) {
          return try codexReply(turns, question: question, outputs: outputs, activity: activity)
        }
        // A long queue or a late manual re-read can put this turn outside the last page.
        if Date().timeIntervalSince(lastSearch) < 20 { return nil }
        lastSearch = Date()
      } else {
        paged = false
      }
    }
    return try codexReply(info(thread, turns: true)["turns"] as? [JSON] ?? [], question: question, outputs: outputs, activity: activity)
  }
}
func codexInfo(_ thread: String, turns: Bool) throws -> JSON {
  try CodexReader().info(thread, turns: turns)
}
