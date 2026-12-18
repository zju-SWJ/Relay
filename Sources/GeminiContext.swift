import Foundation
import SQLite3

// ACP reports the raw window. agy keeps the auto-compaction limit in the
// executor's checkpoint config. Only consult the current CLI session, read-only.
enum GeminiContext {
  private static let cache: NSCache<NSString, NSNumber> = {
    let c = NSCache<NSString, NSNumber>()
    c.countLimit = 256
    return c
  }()

  static func limit(session: String, sample: ContextSample, latest: Bool,
                    root: URL = FileManager.default.homeDirectoryForCurrentUser
                      .appendingPathComponent(".gemini/antigravity-cli/conversations")) -> Int? {
    guard UUID(uuidString: session) != nil, sample.used > 0 else { return nil }
    let file = root.appendingPathComponent(session + ".db")
    let wal = file.path + "-wal"
    let fm = FileManager.default
    // A closed WAL database has no sidecars. On macOS a normal read-only
    // connection may fail there. Never skip an active WAL or create sidecars.
    let live = fm.fileExists(atPath: wal)
    if live && !fm.fileExists(atPath: file.path + "-shm") { return nil }
    func modified(_ path: String) -> Date? { try? fm.attributesOfItem(atPath: path)[.modificationDate] as? Date }
    guard let before = modified(file.path) else { return nil }
    let walStamp = live ? (modified(wal)?.timeIntervalSinceReferenceDate ?? 0) : -1
    let cacheKey = "\(file.path)|\(before.timeIntervalSinceReferenceDate)|\(walStamp)|\(latest)|\(sample.used)|\(sample.capacity)" as NSString
    if let hit = cache.object(forKey: cacheKey) {
      let value = hit.intValue
      return value > 0 ? value : nil
    }
    let uri = file.absoluteString + (live ? "?mode=ro" : "?mode=ro&immutable=1")
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
      return nil
    }
    sqlite3_busy_timeout(db, 200)
    guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else { return nil }

    let byteBudget = 12 * 1024 * 1024
    sqlite3_limit(db, SQLITE_LIMIT_LENGTH, Int32(byteBudget))

    // A new reply must match the latest generation. Older Relay records lack
    // an execution ID, so only accept an unambiguous usage match in this session.
    func find(_ table: String, firstOnly: Bool = false, _ extract: (Fields) -> Data?) -> Data? {
      var statement: OpaquePointer?
      defer { sqlite3_finalize(statement) }
      let sql = "SELECT data FROM \(table) ORDER BY idx DESC LIMIT \(latest ? 1 : 256)"
      guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
      var remaining = byteBudget
      var match: Data?
      while true {
        switch sqlite3_step(statement) {
        case SQLITE_DONE: return match
        case SQLITE_ROW:
          let size = Int(sqlite3_column_bytes(statement, 0))
          guard size > 0, size <= remaining, let bytes = sqlite3_column_blob(statement, 0) else { return nil }
          let view = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: bytes), count: size, deallocator: .none)
          guard let fields = Fields(view) else { return nil }
          remaining -= size
          if let value = extract(fields) {
            let owned = Data(value)
            if firstOnly { return owned }
            guard match == nil || match == owned else { return nil }
            match = owned
          }
        default: return nil
        }
      }
    }

    guard let execution = find("gen_metadata", { generation in
      // CortexStepGeneratorMetadata.chat_model.usage: input + output + cached input.
      guard let usage = generation.message(1)?.message(4),
        let input = usage.numbers[2], let output = usage.numbers[3],
        input <= sample.used, output <= sample.used - input,
        sample.used - input - output == usage.numbers[5, default: 0]
      else { return nil }
      return generation.blobs[4]
    }), !execution.isEmpty,
      let data = find("executor_metadata", firstOnly: true, { executor in
        // ExecutorMetadata.execution_id -> cascade_config.checkpoint_config
        guard executor.blobs[9] == execution else { return nil }
        return executor.message(10)?.blobs[2]
      }),
      let checkpoint = Fields(data), checkpoint.numbers[6] == 1,
      let limit = checkpoint.numbers[5], limit > 0, limit <= sample.capacity
    else {
      if !live, !fm.fileExists(atPath: wal), modified(file.path) == before {
        cache.setObject(NSNumber(value: 0), forKey: cacheKey)
      }
      return nil
    }
    if !live {
      guard !fm.fileExists(atPath: wal), modified(file.path) == before else { return nil }
    }
    cache.setObject(NSNumber(value: limit), forKey: cacheKey)
    return limit
  }

  // Read only protobuf integers and length-delimited fields. Nested messages
  // are slices, so large prompts and tool outputs are never decoded as text.
  private struct Fields {
    var numbers = [Int: Int]()
    var blobs = [Int: Data]()
    func message(_ field: Int) -> Fields? { blobs[field].flatMap(Fields.init) }

    init?(_ data: Data) {
      var cursor = data.startIndex
      func varint() -> UInt64? {
        var result: UInt64 = 0
        for shift in stride(from: 0, through: 63, by: 7) {
          guard cursor < data.endIndex else { return nil }
          let byte = data[cursor]
          cursor += 1
          guard shift < 63 || byte <= 1 else { return nil }
          result |= UInt64(byte & 127) << shift
          if byte < 128 { return result }
        }
        return nil
      }
      while cursor < data.endIndex {
        guard let tag = varint(), tag >= 8, tag <= UInt32.max else { return nil }
        let field = Int(tag >> 3)
        switch tag & 7 {
        case 0:
          guard let value = varint() else { return nil }
          numbers[field] = Int(exactly: value)
        case 1: cursor += 8
        case 2:
          guard let size = varint(), size <= UInt64(data.endIndex - cursor) else { return nil }
          blobs[field] = data[cursor..<(cursor + Int(size))]
          cursor += Int(size)
        case 5: cursor += 4
        default: return nil
        }
      }
      guard cursor == data.endIndex else { return nil }
    }
  }
}
