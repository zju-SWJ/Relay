import Foundation

func codexThread(_ url: URL) -> String? {
  guard url.scheme == "codex", url.host == "threads", url.path.hasPrefix("/") else { return nil }
  return UUID(uuidString: String(url.path.dropFirst()))?.uuidString.lowercased()
}

func agConversation(_ url: URL) -> String? {
  guard url.host == "127.0.0.1", url.path.hasPrefix("/c/") else { return nil }
  return UUID(uuidString: String(url.path.dropFirst(3)))?.uuidString.lowercased()
}

struct Pair: Codable, Equatable {
  let thread, conversation, codexName, agName: String

  var nickname: String?
  var lastUsed: Date?
  var sharingEnabled: Bool?

  mutating func rename(_ value: String) {
    let clean = value.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    nickname = clean.isEmpty ? nil : clean
  }
  func overlaps(_ p: Pair) -> Bool { thread == p.thread || conversation == p.conversation }
  func sameChats(_ p: Pair) -> Bool { thread == p.thread && conversation == p.conversation }

  func describe(_ name: String, _ id: String, length: Int) -> String {
    let title = name.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    let short = title.count > length ? String(title.prefix(length)) + "…" : title
    return short.isEmpty ? id : "\(short) · \(id.suffix(6))"
  }
  var details: String {
    "Codex    \(describe(codexName, thread, length: 64))\nAntigravity    \(describe(agName, conversation, length: 64))"
  }
  var usage: String {
    guard let lastUsed else { return "暂无记录" }
    return Self.displayTime.string(from: lastUsed)
  }
  private static let displayTime: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd HH:mm"
    return f
  }()
  var displayName: String {
    func shorten(_ text: String, limit: Int) -> String {
      let name = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
      return name.count > limit ? String(name.prefix(limit - 9)) + "…" + name.suffix(8) : name
    }
    if let nickname { return shorten(nickname, limit: 36) }
    let names = [codexName, agName].map { shorten($0, limit: 21) }.filter { !$0.isEmpty }
    return names.isEmpty ? "群聊" : names.joined(separator: " ⇄ ")
  }

}

struct PairStore {
  let file: URL
  private(set) var entries: [Pair] = []

  var menuPairs: [(pair: Pair, title: String)] { Self.labels(entries) }

  static func labels(_ entries: [Pair]) -> [(pair: Pair, title: String)] {
    let names = entries.map(\.displayName)
    let duplicates = Dictionary(grouping: names, by: { $0 }).filter { $0.value.count > 1 }
    return zip(entries, names).map { pair, title in
      guard duplicates[title] != nil else { return (pair, title) }
      return (pair, title + " · " + pair.thread.suffix(6))
    }
  }

  static func validate(_ entries: [Pair]) throws {
    var codex = Set<String>()
    var ag = Set<String>()
    for p in entries {
      guard UUID(uuidString: p.thread)?.uuidString.lowercased() == p.thread,
        UUID(uuidString: p.conversation)?.uuidString.lowercased() == p.conversation,
        codex.insert(p.thread).inserted, ag.insert(p.conversation).inserted
      else { throw CocoaError(.fileReadCorruptFile) }
    }
  }
  mutating func load() throws {
    let data: Data
    do { data = try Data(contentsOf: file) } catch CocoaError.fileReadNoSuchFile {
      entries = []
      return
    }
    let decoded = try JSONDecoder().decode([Pair].self, from: data)
    try Self.validate(decoded)
    entries = Self.recentFirst(decoded)
  }
  func fromCodex(_ id: String) -> Pair? { entries.first { $0.thread == id } }
  func fromAG(_ id: String) -> Pair? { entries.first { $0.conversation == id } }
  private static func recentFirst(_ pairs: [Pair]) -> [Pair] {
    pairs.sorted { ($0.lastUsed ?? .distantPast) > ($1.lastUsed ?? .distantPast) }
  }
  mutating func update(_ pair: Pair, _ edit: (inout Pair) -> Void) throws {
    guard let i = entries.firstIndex(where: { $0.sameChats(pair) }) else {
      throw CocoaError(.fileNoSuchFile)
    }
    var next = entries
    edit(&next[i])
    try save(next)
  }
  mutating func bind(_ new: Pair) throws {
    try save([new] + entries.filter { !$0.overlaps(new) })
  }
  mutating func remove(_ old: Pair) throws {
    try save(entries.filter { !$0.sameChats(old) })
  }
  private mutating func save(_ next: [Pair]) throws {
    try Self.validate(next)
    let parent = file.deletingLastPathComponent()
    try FileManager.default.createDirectory(
      at: parent, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    try JSONEncoder().encode(next).write(to: file, options: .atomic)
    entries = Self.recentFirst(next)
  }
}
