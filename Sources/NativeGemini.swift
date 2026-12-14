import Foundation
import SQLite3

// The App and agy have separate histories. Read only the selected App conversation.
// If either local format changes, leave the existing window reader in charge.
enum NativeGemini: Equatable {
  case working(ActivityPhase)
  case answer(String)
  case edited

  static func read(_ id: String, prompt: String, root: URL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".gemini/antigravity")) -> Self? {
    guard UUID(uuidString: id)?.uuidString.lowercased() == id else { return nil }
    let path = root.appendingPathComponent("conversation_summaries.db").path
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
    let sql = """
      SELECT status, last_user_input_step_index, step_count, not_fully_idle, killed
      FROM conversation_summaries WHERE conversation_id = ?
      """
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
      sqlite3_bind_text(statement, 1, id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK,
      sqlite3_step(statement) == SQLITE_ROW, let raw = sqlite3_column_text(statement, 0),
      (1...4).allSatisfy({ sqlite3_column_type(statement, Int32($0)) == SQLITE_INTEGER }),
      sqlite3_column_int(statement, 4) == 0 else { return nil }
    let status = String(cString: raw)
    let user = Int(sqlite3_column_int(statement, 1))
    let count = Int(sqlite3_column_int(statement, 2))
    let idle = status == "CASCADE_RUN_STATUS_IDLE" && sqlite3_column_int(statement, 3) == 0
    guard idle || status == "CASCADE_RUN_STATUS_RUNNING" else { return nil }
    sqlite3_reset(statement)

    let url = root.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript_full.jsonl")
    guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? file.close() }
    // Bound the work even for chats with huge tool outputs. Never use a partial line.
    let limit: UInt64 = 2 * 1024 * 1024
    guard let end = try? file.seekToEnd(), end > 0,
      (try? file.seek(toOffset: end > limit ? end - limit : 0)) != nil,
      let bytes = try? file.read(upToCount: Int(min(limit, end))),
      bytes.count == min(limit, end), bytes.last == 10 else { return nil }
    let start = end > limit ? bytes.range(of: Data([10]))?.upperBound ?? bytes.endIndex : 0
    return match(bytes[start...], prompt: prompt, user: user, count: count, idle: idle)
  }

  static func match(_ data: Data, prompt: String, user: Int, count: Int, idle: Bool) -> Self? {
    var latest: JSON?
    var remaining = data[...]
    while !remaining.isEmpty {
      if remaining.last == 10 { remaining = remaining.dropLast() }
      let start = remaining.lastIndex(of: 10).map { $0 + 1 } ?? remaining.startIndex
      let line = remaining[start...]
      remaining = remaining[..<start]
      guard let row = try? JSONSerialization.jsonObject(with: line) as? JSON,
        let step = row["step_index"] as? Int, step >= user else { return nil }
      if latest == nil { latest = row }
      if row["type"] as? String == "USER_INPUT" {
        // The last user step must be ours, including all quoted context. A later
        // steer, partial write or recycled step index must never become our reply.
        guard step == user, row["source"] as? String == "USER_EXPLICIT",
          row["status"] as? String == "DONE", row["truncated_fields"] == nil,
          row["media"] == nil, let content = row["content"] as? String,
          let last = latest else { return nil }
        let prefix = "<USER_REQUEST>\n"
        guard content.hasPrefix(prefix + prompt + "\n</USER_REQUEST>") else {
          // The window reader only has a marker. Do not fall back to it on a known edit.
          guard let marker = prompt.split(separator: "\n").first, marker.hasPrefix("【讨论 "),
            content.hasPrefix(prefix + marker) else { return nil }
          return .edited
        }
        if !idle { return .working(phase(last)) }
        guard count > user + 1, last["step_index"] as? Int == count - 1,
          last["type"] as? String == "PLANNER_RESPONSE", last["source"] as? String == "MODEL",
          last["status"] as? String == "DONE", last["truncated_fields"] == nil,
          last["tool_calls"] == nil, last["media"] == nil,
          let text = last["content"] as? String,
          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return .answer(text)
      }
    }
    return nil
  }

  private static func phase(_ row: JSON) -> ActivityPhase {
    guard row["type"] as? String == "PLANNER_RESPONSE" else { return .waiting }
    switch (row["tool_calls"] as? [JSON])?.last?["name"] as? String {
    case "ask_question": return .asking
    case "run_command": return .running
    case "read_file": return .reading
    case "write_file", "edit_file": return .editing
    case .some: return .tools
    case nil: return row["content"] == nil ? .thinking : .writing
    }
  }
}
