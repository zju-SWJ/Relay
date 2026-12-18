import Foundation

func terminateProcess(_ process: Process) {
  guard process.isRunning else { return }
  let pid = process.processIdentifier
  process.terminate()
  DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
    if process.isRunning && pid > 0 { kill(pid, SIGKILL) }
  }
}

// One serial reader per process. A request can receive notifications and tool calls
// before the matching response. Keep protocol decisions in the caller.
final class RPCConnection {
  let process = Process()
  private let input = Pipe(), output = Pipe()
  private var buffer = Data()
  private var readOffset = 0
  private let scratchCapacity = 65536
  private let scratch: UnsafeMutablePointer<UInt8>
  private let sendLock = NSLock()
  private var sequence = 0
  private(set) var acp = false

  init() {
    scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: scratchCapacity)
  }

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
  deinit {
    close()
    scratch.deallocate()
  }
  func close() {
    sendLock.withLock {
      try? input.fileHandleForWriting.close()
    }
    terminateProcess(process)
  }
  func initializeCodex(experimental: Bool = false) throws {
    var params: JSON = ["clientInfo": ["name": "relay", "version": "0.10"]]
    if experimental { params["capabilities"] = ["experimentalApi": true] }
    _ = try result("initialize", params)
    try send(["method": "initialized"])
  }
  func reserveID() -> Int {
    sendLock.withLock {
      sequence += 1
      return sequence
    }
  }
  func send(_ obj: JSON) throws {
    var data = obj
    if acp { data["jsonrpc"] = "2.0" }
    var payload = try JSONSerialization.data(withJSONObject: data)
    payload.append(10)
    try sendLock.withLock {
      try input.fileHandleForWriting.write(contentsOf: payload)
    }
  }
  private func readIntoBuffer() throws -> Int {
    let fd = output.fileHandleForReading.fileDescriptor
    while true {
      let n = Darwin.read(fd, scratch, scratchCapacity)
      if n > 0 {
        buffer.append(scratch, count: n)
        return n
      }
      if n == 0 { return 0 }
      if errno == EINTR { continue }
      throw Fail("模型连接已结束，未收到完整回复。")
    }
  }
  func next() throws -> JSON {
    var searchStart = readOffset
    while true {
      if let i = buffer[searchStart...].firstIndex(of: 10) {
        let bytes = buffer[readOffset..<i]
        readOffset = i + 1
        searchStart = readOffset
        let parsed = try? JSONSerialization.jsonObject(with: bytes) as? JSON
        if readOffset == buffer.count {
          readOffset = 0
          searchStart = 0
          buffer.removeAll(keepingCapacity: buffer.count <= 256 * 1024)
        } else if readOffset >= 65536 && readOffset * 2 >= buffer.count {
          buffer = Data(buffer[readOffset...])
          readOffset = 0
          searchStart = 0
        }
        if let msg = parsed { return msg }
      } else {
        searchStart = buffer.count
        let n = try readIntoBuffer()
        guard n > 0 else { throw Fail("模型连接已结束，未收到完整回复。") }
      }
    }
  }
  func result(_ name: String, _ params: JSON, onSent: () -> Void = {}, onEvent: (JSON) throws -> Void = { _ in }) throws
    -> JSON
  {
    let id = reserveID()
    try send(["method": name, "params": params, "id": id])
    onSent()
    while true {
      let msg = try next()
      if msg["method"] != nil {
        try onEvent(msg)
        continue
      }
      guard msg["id"] as? Int == id else { continue }
      if let error = msg["error"] as? JSON {
        throw Fail(String((error["message"] as? String ?? "请求未完成").prefix(200)))
      }
      return msg["result"] as? JSON ?? [:]
    }
  }
}

// Short-lived local app-server to query available Codex models.
struct CodexReader {
  func models() throws -> [ModelOption] {
    let rpc = RPCConnection()
    try rpc.start(URL(fileURLWithPath: cli), ["app-server", "--stdio"], in: base)
    let timeout = DispatchWorkItem { [process = rpc.process] in terminateProcess(process) }
    DispatchQueue.global().asyncAfter(deadline: .now() + 12, execute: timeout)
    defer { timeout.cancel() }
    try rpc.initializeCodex()
    return ModelOption.codex(try rpc.result("model/list", [:]))
  }
}
