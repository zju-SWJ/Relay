import Cocoa

// Only stand-alone sessions are archived. Native conversations remain with their clients.
struct GroupRecord: Codable {
  let id: UUID
  let date: Date
  var customTitle: String?
  let config: IndependentConfig
  let discussion: Discussion
  let sessions: [Participant: String]
  let draft: String
  let files: [URL]?
  let interrupted: [Participant]
  let followUps: [FollowUp]?

  init?(_ room: Room) {
    guard let config = room.independent else { return nil }
    id = room.id
    self.config = config
    date = room.lastActivity
    customTitle = room.customTitle
    discussion = room.discussion
    sessions = room.sessions
    draft = room.input
    files = room.attachments.isEmpty ? nil : room.attachments
    followUps = room.followUps.isEmpty ? nil : room.followUps
    interrupted = Participant.allCases.filter { room.pending[$0] != nil }
  }

  var title: String {
    if let customTitle { return customTitle }
    let first = discussion.lines.first(where: { $0.speaker == "我" })?.text ?? draft
    let clean = first.prefix(80).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    if !clean.isEmpty { return String(clean.prefix(80)) }
    return discussion.lines.first?.files?.first?.lastPathComponent ?? files?.first?.lastPathComponent ?? "新群聊"
  }
  func restored() -> Room {
    let room = Room(independent: config, id: id)
    room.lastActivity = date
    room.customTitle = customTitle
    room.discussion = discussion
    room.sessions = sessions
    room.followUps = followUps ?? []
    room.input = draft
    room.attachments = files ?? []
    if !interrupted.isEmpty {
      room.notice =
        "上次未收到 " + interrupted.map(\.rawValue).joined(separator: " 和 ") + " 的完整回复，未自动重发。"
    }
    return room
  }
}

struct GroupStorage {
  let folder: URL
  func file(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".json") }
  func save(_ record: GroupRecord) throws {
    try FileManager.default.createDirectory(
      at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let url = file(record.id)
    try JSONEncoder().encode(record).write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }
  func read(_ id: UUID) throws -> GroupRecord {
    let record = try JSONDecoder().decode(GroupRecord.self, from: Data(contentsOf: file(id)))
    guard record.id == id else { throw Fail("群聊编号不匹配。") }
    return record
  }
  func remove(_ id: UUID) throws {
    if FileManager.default.fileExists(atPath: file(id).path) {
      try FileManager.default.removeItem(at: file(id))
    }
  }
}

let groups = GroupHistory()
final class GroupHistory: ObservableObject {
  struct Entry: Equatable, Identifiable {
    let id: UUID
    let title: String
    let date: Date
    let folders: [URL]
    let hasUpdate: Bool
    init(_ record: GroupRecord) {
      id = record.id
      title = record.title
      hasUpdate = record.discussion.unreadFollowUps?.isEmpty == false
      date = record.date
      folders = [record.config.directory] + (record.config.additional ?? [])
    }
    var folderLabel: String { IndependentConfig.label(folders) }
  }
  let storage = GroupStorage(folder: base.appendingPathComponent("Groups", isDirectory: true))
  let io = DispatchQueue(label: "Relay.groups", qos: .utility)
  @Published private(set) var entries = [UUID: Entry]()
  @Published private(set) var pairs = [Pair]()
  @Published private(set) var active: Room?
  @Published private(set) var rooms = [UUID: Room]()
  @Published private(set) var loading: UUID?
  var window: RelayWindow?
  private var deleted = Set<UUID>()
  private var writes = [UUID: UUID]()
  private var selectionTicket = UUID()

  func room(for pair: Pair) -> Room? {
    rooms.values.first { $0.pair?.sameChats(pair) == true }
  }
  func syncPairs() {
    guard pairs != store.entries else { return }
    pairs = store.entries
    for room in rooms.values {
      if let old = room.pair, !pairs.contains(where: { old.sameChats($0) }) {
        clear(room)
      }
    }
  }
  func load() {
    io.async { [self] in
      let urls =
        (try? FileManager.default.contentsOfDirectory(
          at: storage.folder, includingPropertiesForKeys: nil)) ?? []
      var found = [UUID: Entry]()
      var scheduled = [GroupRecord]()
      for url in urls where url.pathExtension == "json" {
        if let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
          let rec = try? storage.read(id)
        {
          found[id] = Entry(rec)
          if rec.followUps?.isEmpty == false { scheduled.append(rec) }
        }
      }
      DispatchQueue.main.async { [self, found, scheduled] in
        for record in scheduled where !deleted.contains(record.id) && rooms[record.id] == nil {
          let room = record.restored()
          rooms[room.id] = room
          room.armFollowUps()
        }
        entries.merge(found.filter { !deleted.contains($0.key) }) { current, _ in current }
        if active == nil, loading == nil, let entry = entries.values.max(by: { $0.date < $1.date })
        {
          open(entry.id)
        }
      }
    }
  }

  func select(_ candidate: Room) {
    let room = rooms[candidate.id] ?? candidate
    selectionTicket = UUID()
    loading = nil
    guard active !== room else { return }
    let previous = active
    if rooms[room.id] == nil {
      rooms[room.id] = room
      room.armFollowUps()
    }
    if let record = GroupRecord(room), entries[room.id] == nil {
      entries[room.id] = Entry(record)
    }
    active = room
    if let previous { save(previous) }
  }

  func open(_ id: UUID) {
    if let room = rooms[id] {
      select(room)
      return
    }
    guard entries[id] != nil else { return }
    let ticket = UUID()
    selectionTicket = ticket
    loading = id
    io.async { [self] in
      let record = try? storage.read(id)
      DispatchQueue.main.async { [self] in
        guard selectionTicket == ticket, entries[id] != nil else { return }
        loading = nil
        guard let record else {
          ask("无法打开群聊", "请检查本机记录是否仍然可用。")
          return
        }
        select(record.restored())
      }
    }
  }

  func save(_ room: Room, persisted: ((Bool) -> Void)? = nil) {
    guard rooms[room.id] === room, let record = GroupRecord(room) else { return }
    let entry = Entry(record)
    if entries[record.id] != entry { entries[record.id] = entry }
    if record.discussion.lines.isEmpty && record.draft.isEmpty && record.files == nil && record.sessions.isEmpty
      && room.loadingFiles == 0 && record.customTitle == nil && active !== room
    {
      forget(room.id)
      return
    }
    // Discard the in-memory copy only after its latest write completes.
    let ticket = UUID()
    writes[room.id] = ticket
    io.async { [self] in
      let result = Result { try storage.save(record) }
      DispatchQueue.main.async { [self] in
        if case .success = result { persisted?(true) } else { persisted?(false) }
        guard writes[room.id] == ticket else { return }
        writes[room.id] = nil
        if case .failure = result {
          room.notice = "群聊未能保存，请检查磁盘空间。"
          status("群聊保存失败", "⇄ !")
        } else if active !== room && room.pending.isEmpty && room.followUps.isEmpty && room.loadingFiles == 0 {
          rooms[room.id] = nil
        }
      }
    }
  }

  func rename(_ room: Room, to name: String) {
    guard entries[room.id] != nil else { return }
    if rooms[room.id] == nil { rooms[room.id] = room }
    let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
    room.customTitle = clean.isEmpty ? nil : clean
    save(room)
  }
  func clear(_ room: Room) {
    guard room.pair != nil else { return }
    room.pending.removeAll()
    try? FileManager.default.removeItem(at: Room.imageDirectory(room.id))
    if active === room { active = nil }
    rooms[room.id] = nil
  }
  func forget(_ id: UUID) {
    guard entries[id] != nil else { return }
    do { try io.sync { try storage.remove(id) } } catch {
      ask("删除失败", error.localizedDescription)
      return
    }
    if loading == id {
      loading = nil
      selectionTicket = UUID()
    }
    if active?.id == id { active = nil }
    writes[id] = nil
    deleted.insert(id)
    entries[id] = nil
    let room = rooms.removeValue(forKey: id)
    room?.followUps.removeAll()
    room?.followUpTimer?.invalidate()
    room?.pending.removeAll()
    room?.stopAll()
    try? FileManager.default.removeItem(at: Room.imageDirectory(id))
  }
  func shutdown() {
    for room in rooms.values where room.pair != nil {
      try? FileManager.default.removeItem(at: Room.imageDirectory(room.id))
    }
    for room in rooms.values where room.independent != nil {
      room.followUpTimer?.invalidate()
      save(room)
      room.stopAll()
    }
    io.sync {}
  }
}
