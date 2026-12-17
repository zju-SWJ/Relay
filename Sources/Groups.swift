import Cocoa

struct GroupRecord: Codable {
  let id: UUID
  let date: Date
  var customTitle: String?
  var archived: Bool?
  var config: IndependentConfig
  let discussion: Discussion
  let sessions: [Participant: String]
  let draft: String
  let draftQuote: ReplyQuote?
  private let additionalDraftQuotes: [ReplyQuote]?
  let files: [URL]?
  let interrupted: [Participant]
  let interruptedQuestions: [Participant: UUID]?
  let followUps: [FollowUp]?

  init(_ room: Room) {
    id = room.id
    config = room.independent
    date = room.lastActivity
    customTitle = room.customTitle
    archived = room.archived ? true : nil
    discussion = room.discussion
    sessions = room.sessions
    draft = room.input
    draftQuote = room.draftQuotes.first
    additionalDraftQuotes = room.draftQuotes.count > 1 ? Array(room.draftQuotes.dropFirst()) : nil
    files = room.attachments.isEmpty ? nil : room.attachments
    followUps = room.followUps.isEmpty ? nil : room.followUps
    interrupted = Participant.allCases.filter {
      room.pending[$0] != nil || room.interruptedTargets.contains($0)
    }
    var questions = [Participant: UUID]()
    for p in Participant.allCases {
      if let slot = room.pending[p] {
        if slot.question.followUpTo == nil { questions[p] = slot.question.line.id }
      } else if let qid = room.interruptedQuestions[p] {
        questions[p] = qid
      }
    }
    interruptedQuestions = questions.isEmpty ? nil : questions
  }

  var title: String {
    if let customTitle { return customTitle }
    let first = discussion.lines.first(where: { $0.speaker == "我" })?.text ?? draft
    let clean = first.prefix(80).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    if !clean.isEmpty { return String(clean.prefix(80)) }
    return discussion.lines.first?.files?.first?.lastPathComponent ?? files?.first?.lastPathComponent ?? "新对话"
  }
  func restored() -> Room {
    let room = Room(independent: config, id: id)
    room.lastActivity = date
    room.customTitle = customTitle
    room.archived = archived == true
    room.discussion = discussion
    room.sessions = sessions
    room.followUps = followUps ?? []
    room.input = draft
    if let draftQuote { room.draftQuotes = [draftQuote] + (additionalDraftQuotes ?? []) }
    room.attachments = files ?? []
    if !interrupted.isEmpty {
      if let last = room.discussion.lastQuestion() {
        var retryable = [Participant]()
        var qmap = [Participant: UUID]()
        for p in interrupted {
          let matchesQuestion = interruptedQuestions.map { $0[p] == last.id } ?? true
          if matchesQuestion && room.discussion.canReissue(p, for: last) {
            retryable.append(p)
            qmap[p] = last.id
          }
        }
        room.interruptedTargets = retryable
        room.interruptedQuestions = qmap
      }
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
    guard record.id == id else { throw Fail("对话编号不匹配。") }
    return record
  }
  func remove(_ id: UUID) throws {
    if FileManager.default.fileExists(atPath: file(id).path) {
      try FileManager.default.removeItem(at: file(id))
    }
  }
}

struct MessageMatch: Identifiable {
  let id: UUID
  let roomID: UUID
  let title: String
  let snippet: String
}

// Capture immutable arrays on the main thread. Scan one archive at a time on
// the cooperative executor, without restoring rooms or scheduling their jobs.
struct MessageSearch {
  struct Source {
    let id: UUID
    let title: String
    let live: [DiscussionLine]?
  }
  let sources: [Source]
  let storage: GroupStorage

  func matches(_ query: String, limit: Int) async -> [MessageMatch] {
    guard !query.isEmpty, limit > 0 else { return [] }
    var result = [MessageMatch]()
    for source in sources {
      if Task.isCancelled { return [] }
      guard let lines = source.live ?? (try? storage.read(source.id).discussion.lines) else { continue }
      for line in lines.reversed() {
        if Task.isCancelled { return [] }
        let text = line.includingQuote
        guard let range = text.range(of: query, options: .caseInsensitive) else { continue }
        let start = text.index(range.lowerBound, offsetBy: -9, limitedBy: text.startIndex) ?? text.startIndex
        let snippet = text[start...].prefix(72).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        result.append(MessageMatch(id: line.id, roomID: source.id, title: source.title,
          snippet: line.speaker + " · " + (start == text.startIndex ? "" : "…") + snippet))
        if result.count == limit { return result }
      }
    }
    return result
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
    let archived: Bool
    init(_ record: GroupRecord) {
      id = record.id
      title = record.title
      hasUpdate = record.discussion.unreadFollowUps?.isEmpty == false
      archived = record.archived == true
      date = record.date
      folders = [record.config.directory] + (record.config.additional ?? [])
    }
    var folderLabel: String { IndependentConfig.label(folders) }
  }
  let storage = GroupStorage(folder: base.appendingPathComponent("Groups", isDirectory: true))
  let io = DispatchQueue(label: "Relay.groups", qos: .utility)
  @Published private(set) var entries = [UUID: Entry]()
  @Published private(set) var active: Room?
  @Published private(set) var rooms = [UUID: Room]()
  @Published private(set) var loading: UUID?
  @Published private(set) var unread = Set<UUID>()
  var window: RelayWindow?
  var isViewingOverride: ((Room) -> Bool)?
  private var deleted = Set<UUID>()
  private var writes = [UUID: UUID]()
  private var selectionTicket = UUID()
  // Inactive rooms can be unloaded after saving. Keep only their scroll bookmarks.
  private var bookmarks = [UUID: ReadingPosition]()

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
        if active == nil, loading == nil,
          let entry = entries.values.filter({ !$0.archived }).max(by: { $0.date < $1.date })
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
    let record = GroupRecord(room)
    if entries[room.id] == nil {
      entries[room.id] = Entry(record)
    }
    if let previous { bookmarks[previous.id] = previous.readingPosition }
    room.readingPosition = bookmarks.removeValue(forKey: room.id)
    active = room
    clearUnread(room.id)
    if let previous { save(previous) }
  }

  func isViewing(_ room: Room) -> Bool {
    if let override = isViewingOverride { return override(room) }
    return NSApp.isActive
      && window?.isVisible == true
      && window?.isMiniaturized == false
      && window?.isKeyWindow == true
      && active === room
  }

  func markUnread(_ room: Room) {
    guard let entry = entries[room.id], !entry.archived, !isViewing(room) else { return }
    if unread.insert(room.id).inserted { updateBadges() }
  }

  func clearUnread(_ id: UUID) {
    if unread.remove(id) != nil { updateBadges() }
  }

  private func updateBadges() {
    #if !RELAY_TESTS
      NSApp.dockTile.badgeLabel = unread.isEmpty ? nil : String(unread.count)
      updateStatusBadge(unreadCount: unread.count)
    #endif
  }

  func messageSearch(currentOnly: Bool = false) -> MessageSearch {
    if currentOnly {
      let sources = active.map { room in
        [MessageSearch.Source(id: room.id,
          title: entries[room.id]?.title ?? "当前对话",
          live: room.discussion.lines)]
      } ?? []
      return MessageSearch(sources: sources, storage: storage)
    }
    var sources = entries.values.sorted { $0.date > $1.date }.map {
      MessageSearch.Source(id: $0.id, title: $0.title, live: rooms[$0.id]?.discussion.lines)
    }
    if let index = sources.firstIndex(where: { $0.id == active?.id }) {
      sources.insert(sources.remove(at: index), at: 0)
    }
    return MessageSearch(sources: sources, storage: storage)
  }

  func open(_ id: UUID, at message: UUID? = nil) {
    if let room = rooms[id] {
      room.searchJump = message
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
          ask("无法打开对话", "请检查本机记录是否仍然可用。")
          return
        }
        let room = record.restored()
        room.searchJump = message
        select(room)
      }
    }
  }

  func save(_ room: Room, persisted: ((Bool) -> Void)? = nil) {
    guard rooms[room.id] === room else { return }
    let record = GroupRecord(room)
    let entry = Entry(record)
    if entries[record.id] != entry { entries[record.id] = entry }
    if record.discussion.lines.isEmpty && record.draft.isEmpty && record.draftQuote == nil && record.files == nil && record.sessions.isEmpty
      && room.loadingFiles == 0 && record.customTitle == nil && record.archived != true && active !== room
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
          room.notice = "对话未能保存，请检查磁盘空间。"
          status("对话保存失败", "⇄ !")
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
  func rename(_ id: UUID, to name: String) {
    guard entries[id] != nil else { return }
    if let room = rooms[id] {
      rename(room, to: name)
      return
    }
    let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
    do {
      let updated = try io.sync { () -> Entry in
        var record = try storage.read(id)
        record.customTitle = clean.isEmpty ? nil : clean
        try storage.save(record)
        return Entry(record)
      }
      entries[id] = updated
      if loading == id { open(id) }
    } catch { ask("无法重命名", error.localizedDescription) }
  }
  func setArchived(_ id: UUID, _ value: Bool) {
    guard entries[id] != nil else { return }
    if let room = rooms[id] {
      guard room.archived != value else { return }
      room.archived = value
      if value { clearUnread(id) }
      save(room)
    } else {
      do {
        let updated = try io.sync { () -> Entry in
          var record = try storage.read(id)
          record.archived = value ? true : nil
          try storage.save(record)
          return Entry(record)
        }
        entries[id] = updated
        if value { clearUnread(id) }
        if loading == id { open(id) }
      } catch {
        ask(value ? "无法归档" : "无法取消归档", error.localizedDescription)
        return
      }
    }
    if value && active?.id == id {
      if let next = entries.values.filter({ !$0.archived && $0.id != id }).max(by: { $0.date < $1.date }) {
        open(next.id)
      } else {
        let previous = active
        bookmarks[id] = previous?.readingPosition
        active = nil
        if let previous { save(previous) }
      }
    }
  }
  func config(for id: UUID) throws -> IndependentConfig {
    if let room = rooms[id] { return room.independent }
    return try io.sync { try storage.read(id).config }
  }
  func updateModels(_ id: UUID, gpt: ModelOption?, gemini: ModelOption?) {
    guard entries[id] != nil else { return }
    if let room = rooms[id] {
      room.updateModels(gpt: gpt, gemini: gemini)
      return
    }
    do {
      try io.sync {
        var record = try storage.read(id)
        record.config = record.config.updating(gpt: gpt, gemini: gemini)
        try storage.save(record)
      }
      if loading == id { open(id) }
    } catch {
      ask("无法更新模型设置", error.localizedDescription)
    }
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
    bookmarks[id] = nil
    deleted.insert(id)
    entries[id] = nil
    clearUnread(id)
    let room = rooms.removeValue(forKey: id)
    room?.followUps.removeAll()
    room?.followUpTimer?.invalidate()
    room?.pending.removeAll()
    room?.stopAll()
    try? FileManager.default.removeItem(at: Room.imageDirectory(id))
  }
  func shutdown() {
    for room in rooms.values {
      room.followUpTimer?.invalidate()
      save(room)
      room.stopAll()
    }
    io.sync {}
  }
}
