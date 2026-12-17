import Foundation

// One instance per CLI job. The caller matches thread and turn before entering.
// A patch can change between item/started and the approval callback.
struct CodexApprovals {
  private var changes = [String: [JSON]]()
  private var commands = [String: JSON]()

  mutating func observe(_ method: String, _ params: JSON) {
    if method == "item/fileChange/patchUpdated", let id = params["itemId"] as? String {
      changes[id] = params["changes"] as? [JSON]
      return
    }
    guard let item = params["item"] as? JSON, let id = item["id"] as? String else { return }
    if method == "item/completed" {
      changes[id] = nil
      commands[id] = nil
    } else if method == "item/started" {
      if item["type"] as? String == "fileChange" { changes[id] = item["changes"] as? [JSON] }
      if item["type"] as? String == "commandExecution" {
        commands[id] = item.filter { ["command", "cwd"].contains($0.key) }
      }
    }
  }

  enum Request: String {
    case command = "item/commandExecution/requestApproval"
    case patch = "item/fileChange/requestApproval"
    case permissions = "item/permissions/requestApproval"
  }

  func respond(_ kind: Request, _ p: JSON, ask: (ToolPermission) throws -> [String]) rethrows -> JSON {
    let offered = (p["availableDecisions"] as? [Any])?.compactMap { $0 as? String }
    let cancelOnly = kind == .command && offered?.contains("cancel") == true
      && offered?.contains("decline") == false
    let denial: JSON = kind == .permissions
      ? ["permissions": JSON(), "scope": "turn"]
      : ["decision": cancelOnly ? "cancel" : "decline"]
    guard let id = p["itemId"] as? String, !id.isEmpty else { return denial }
    var details = [String]()
    let title: String
    var session = false
    var requestedRights = JSON()
    switch kind {
    case .command:
      let operation = p["kind"] as? String ?? "command"
      guard ["command", "writeStdin", "humanCommand"].contains(operation),
        p["availableDecisions"] == nil || p["availableDecisions"] is NSNull
          || offered?.contains("accept") == true else { return denial }
      session = operation != "humanCommand" && offered?.contains("acceptForSession") == true
      let parent = operation == "command" && p["approvalId"] as? String == nil ? commands[id] : nil
      if let command = p["command"] as? String ?? parent?["command"] as? String, !command.isEmpty {
        details.append(command)
      }
      if let network = p["networkApprovalContext"] as? JSON,
        let host = network["host"] as? String, !host.isEmpty {
        details.append("网络  " + (network["protocol"] as? String ?? "") + "  " + host)
        title = "允许 GPT 访问这个地址吗？"
      } else {
        title = operation == "writeStdin" ? "允许 GPT 向终端输入以下内容吗？" : "允许 GPT 运行这条命令吗？"
      }
      guard !details.isEmpty else { return denial }
      if let cwd = p["cwd"] as? String ?? parent?["cwd"] as? String { details.append("目录  " + cwd) }
      if let rawExtra = p["additionalPermissions"], !(rawExtra is NSNull) {
        guard let extra = rawExtra as? JSON, let info = Self.describe(extra) else { return denial }
        if !info.isEmpty { details.append(info) }
      }
    case .patch:
      guard let files = changes[id], !files.isEmpty else { return denial }
      title = "允许 GPT 修改这些文件吗？"
      session = true
      for file in files {
        guard let path = file["path"] as? String, !path.isEmpty,
          let edit = file["kind"] as? JSON, let type = edit["type"] as? String,
          let label = ["add": "新建", "update": "修改", "delete": "删除"][type],
          let diff = file["diff"] as? String else { return denial }
        let move = (edit["move_path"] as? String).map { " → " + $0 } ?? ""
        details.append(label + "  " + path + move + (diff.isEmpty ? "" : "\n" + diff))
      }
      if let root = p["grantRoot"] as? String {
        details.insert("本次会话授权将允许写入目录  " + root, at: 0)
      }
    case .permissions:
      guard let requested = p["permissions"] as? JSON,
        let info = Self.describe(requested), !info.isEmpty else { return denial }
      requestedRights = requested
      title = "允许 GPT 使用以下权限吗？"
      details.append(info)
      if let cwd = p["cwd"] as? String { details.append("目录  " + cwd) }
      session = true
    }
    if let reason = p["reason"] as? String, !reason.isEmpty { details.append("原因  " + reason) }
    let prompt = ToolPermission(name: title, action: details.joined(separator: "\n\n"),
      turnScope: kind == .permissions, session: session, cancelOnly: cancelOnly)
    let selection = try ask(prompt)
    let extended = session && selection == ["acceptForSession"]
    guard selection == [prompt.allow] || extended else { return denial }
    if kind == .permissions {
      return ["permissions": requestedRights, "scope": extended ? "session" : "turn"]
    }
    return ["decision": extended ? "acceptForSession" : "accept"]
  }

  private static func describe(_ permissions: JSON) -> String? {
    guard Set(permissions.keys).isSubset(of: ["network", "fileSystem"]) else { return nil }
    var lines = [String]()
    for (key, value) in permissions where !(value is NSNull) {
      guard let group = value as? JSON else { return nil }
      if key == "fileSystem" {
        for (field, data) in group where !(data is NSNull) {
          switch field {
          case "entries": guard data is [JSON] else { return nil }
          case "read", "write": guard data is [String] else { return nil }
          case "globScanMaxDepth": guard data is Int else { return nil }
          default: return nil
          }
        }
      }
    }
    if let network = permissions["network"] as? JSON {
      guard Set(network.keys).isSubset(of: ["enabled"]) else { return nil }
      if let raw = network["enabled"], !(raw is NSNull) {
        guard let enabled = raw as? Bool else { return nil }
        if enabled { lines.append("访问网络") }
      }
    }
    if let fs = permissions["fileSystem"] as? JSON {
      if let limit = fs["globScanMaxDepth"] as? Int { lines.append("扫描深度  " + String(limit)) }
      let labels = ["read": "读取", "write": "写入", "deny": "禁止"]
      for key in ["read", "write"] {
        for path in fs[key] as? [String] ?? [] { lines.append(labels[key]! + "  " + path) }
      }
      for entry in fs["entries"] as? [JSON] ?? [] {
        guard let mode = entry["access"] as? String, let label = labels[mode],
          let path = entry["path"] as? JSON else { return nil }
        switch path["type"] as? String {
        case "path":
          guard let value = path["path"] as? String else { return nil }
          lines.append(label + "  " + value)
        case "glob_pattern":
          guard let pattern = path["pattern"] as? String else { return nil }
          lines.append(label + "匹配路径  " + pattern)
        case "special":
          guard let value = path["value"] as? JSON, let kind = value["kind"] as? String,
            let location = ["root": "整个文件系统", "minimal": "系统基础路径", "project_roots": "工作文件夹",
                            "tmpdir": "临时目录", "slash_tmp": "/tmp"][kind] else { return nil }
          lines.append(label + "  " + location + ((value["subpath"] as? String).map { "/" + $0 } ?? ""))
        default: return nil
        }
      }
    }
    return lines.joined(separator: "\n")
  }
}
