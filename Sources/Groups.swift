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
      room.notice = Room.interruptedNotice(interrupted)
    }
    return room
  }
}

struct GroupStorage {
  let folder: URL
  private static let ensuredLock = NSLock()
  private static var ensuredFolders = Set<String>()

  func file(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".json") }
  var indexFile: URL { folder.appendingPathComponent("index.json") }

  private func ensureFolder() throws {
    let path = folder.path
    let needed = Self.ensuredLock.withLock { !Self.ensuredFolders.contains(path) }
    if needed || !FileManager.default.fileExists(atPath: path) {
      try FileManager.default.createDirectory(
        at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      Self.ensuredLock.withLock { _ = Self.ensuredFolders.insert(path) }
    }
  }

  func write(_ data: Data, for id: UUID) throws {
    try ensureFolder()
    let url = file(id)
    try data.write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }

  @discardableResult
  func save(_ record: GroupRecord, encoder: JSONEncoder = JSONEncoder()) throws -> Data {
    let data = try encoder.encode(record)
    try write(data, for: record.id)
    return data
  }

  func read(_ id: UUID, decoder: JSONDecoder = JSONDecoder()) throws -> GroupRecord {
    let record = try decoder.decode(GroupRecord.self, from: Data(contentsOf: file(id)))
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

// Lightweight projection for cross-room search — skips delivered UUID sets, reports, and configs.
private struct SearchRecord: Decodable {
  struct DiscussionBody: Decodable {
    let lines: [SearchLine]
  }
  let discussion: DiscussionBody
}

private struct SearchLine: Decodable {
  let id: UUID
  let speaker: String
  let text: String
  let quote: ReplyQuote?
  let additionalQuotes: [ReplyQuote]?

  var quotes: [ReplyQuote] {
    guard let quote else { return [] }
    return [quote] + (additionalQuotes ?? [])
  }
}

// Capture immutable arrays on the main thread. Scan one archive at a time on
// the cooperative executor, without restoring rooms or scheduling their jobs.
struct MessageSearch {
  struct Source {
    let id: UUID
    let title: String
    let live: [DiscussionLine]?
  }
  private final class CacheBox {
    let lines: [SearchLine]
    init(_ lines: [SearchLine]) { self.lines = lines }
  }
  private static let cache: NSCache<NSString, CacheBox> = {
    let c = NSCache<NSString, CacheBox>()
    c.countLimit = 128
    return c
  }()

  let sources: [Source]
  let storage: GroupStorage

  private func loadSearchLines(for id: UUID, decoder: JSONDecoder) -> [SearchLine]? {
    let url = storage.file(id)
    let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)?
      .timeIntervalSinceReferenceDate ?? 0
    let key = "\(url.path)|\(mtime)" as NSString
    if let hit = Self.cache.object(forKey: key) { return hit.lines }
    guard let data = try? Data(contentsOf: url),
      let record = try? decoder.decode(SearchRecord.self, from: data)
    else { return nil }
    Self.cache.setObject(CacheBox(record.discussion.lines), forKey: key)
    return record.discussion.lines
  }

  private static func matchLine(
    id: UUID, speaker: String, text: String, quotes: [ReplyQuote],
    query: String, source: Source
  ) -> MessageMatch? {
    let hit = text.range(of: query, options: .caseInsensitive) != nil
      || quotes.contains { $0.text.range(of: query, options: .caseInsensitive) != nil }
    guard hit else { return nil }
    let full = quotes.including(text)
    guard let range = full.range(of: query, options: .caseInsensitive) else { return nil }
    let start = full.index(range.lowerBound, offsetBy: -9, limitedBy: full.startIndex) ?? full.startIndex
    let snippet = full[start...].prefix(72).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return MessageMatch(
      id: id, roomID: source.id, title: source.title,
      snippet: speaker + " · " + (start == full.startIndex ? "" : "…") + snippet)
  }

  func matches(_ query: String, limit: Int) async -> [MessageMatch] {
    guard !query.isEmpty, limit > 0 else { return [] }
    let decoder = JSONDecoder()
    var result = [MessageMatch]()
    for source in sources {
      if Task.isCancelled { return [] }
      if let live = source.live {
        for line in live.reversed() {
          if Task.isCancelled { return [] }
          if let hit = Self.matchLine(
            id: line.id, speaker: line.speaker, text: line.text, quotes: line.quotes,
            query: query, source: source)
          {
            result.append(hit)
            if result.count == limit { return result }
          }
        }
      } else if let lines = loadSearchLines(for: source.id, decoder: decoder) {
        for line in lines.reversed() {
          if Task.isCancelled { return [] }
          if let hit = Self.matchLine(
            id: line.id, speaker: line.speaker, text: line.text, quotes: line.quotes,
            query: query, source: source)
          {
            result.append(hit)
            if result.count == limit { return result }
          }
        }
      }
    }
    return result
  }
}

let groups = GroupHistory()
final class GroupHistory: ObservableObject {
  struct Entry: Equatable, Identifiable, Codable {
    let id: UUID
    var title: String
    let date: Date
    let folders: [URL]
    let hasUpdate: Bool
    var archived: Bool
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
  private struct IndexRow: Codable {
    let entry: Entry
    let hasFollowUps: Bool
    let modifiedAt: TimeInterval
  }
  let storage = GroupStorage(folder: base.appendingPathComponent("Groups", isDirectory: true))
  let io = DispatchQueue(label: "Relay.groups", qos: .utility)
  private let ioEncoder = JSONEncoder()
  private let ioDecoder = JSONDecoder()
  private let ticketLock = NSLock()
  private var latestWriteTickets = [UUID: UUID]()
  private var lastWrittenData = [UUID: Data]()
  private var indexRows = [UUID: IndexRow]()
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

  private func writeIndexOnIO() {
    guard let data = try? ioEncoder.encode(indexRows) else { return }
    try? data.write(to: storage.indexFile, options: .atomic)
  }

  private func recordIndexOnIO(_ record: GroupRecord) {
    let url = storage.file(record.id)
    let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)?
      .timeIntervalSinceReferenceDate ?? Date().timeIntervalSinceReferenceDate
    indexRows[record.id] = IndexRow(
      entry: Entry(record),
      hasFollowUps: record.followUps?.isEmpty == false,
      modifiedAt: mtime)
    writeIndexOnIO()
  }

  func load() {
    io.async { [self] in
      let urls =
        (try? FileManager.default.contentsOfDirectory(
          at: storage.folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
      let cachedIndex: [UUID: IndexRow] = (try? Data(contentsOf: storage.indexFile))
        .flatMap { try? ioDecoder.decode([UUID: IndexRow].self, from: $0) } ?? [:]
      var found = [UUID: Entry]()
      var scheduled = [GroupRecord]()
      var nextIndex = [UUID: IndexRow]()
      var indexDirty = false
      for url in urls where url.pathExtension == "json" {
        guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { continue }
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?
          .timeIntervalSinceReferenceDate) ?? 0
        if let cached = cachedIndex[id], abs(cached.modifiedAt - mtime) < 0.001, !cached.hasFollowUps {
          found[id] = cached.entry
          nextIndex[id] = cached
          continue
        }
        if let rec = try? storage.read(id, decoder: ioDecoder) {
          let entry = Entry(rec)
          found[id] = entry
          let hasFollowUps = rec.followUps?.isEmpty == false
          if hasFollowUps { scheduled.append(rec) }
          nextIndex[id] = IndexRow(entry: entry, hasFollowUps: hasFollowUps, modifiedAt: mtime)
          indexDirty = true
        }
      }
      if nextIndex.count != cachedIndex.count { indexDirty = true }
      indexRows = nextIndex
      if indexDirty { writeIndexOnIO() }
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
      let record = try? storage.read(id, decoder: ioDecoder)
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
      forgetAsync(room.id)
      return
    }
    // Discard the in-memory copy only after its latest write completes.
    let ticket = UUID()
    writes[room.id] = ticket
    ticketLock.withLock { latestWriteTickets[room.id] = ticket }
    let needsCallback = persisted != nil
    io.async { [self] in
      let superseded = !needsCallback && ticketLock.withLock { latestWriteTickets[record.id] != ticket }
      let result = Result<Void, Error> {
        guard !superseded else { return }
        let encoded = try ioEncoder.encode(record)
        if lastWrittenData[record.id] != encoded || !FileManager.default.fileExists(atPath: storage.file(record.id).path) {
          try storage.write(encoded, for: record.id)
          lastWrittenData[record.id] = encoded
          recordIndexOnIO(record)
        }
      }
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

  private func mutateRecordOnIO(_ id: UUID, _ mutate: (inout GroupRecord) -> Void) throws -> Entry {
    var record = try storage.read(id, decoder: ioDecoder)
    mutate(&record)
    lastWrittenData[id] = try storage.save(record, encoder: ioEncoder)
    recordIndexOnIO(record)
    return Entry(record)
  }

  private func mutateStoredAsync(
    _ id: UUID, errorTitle: String, fallback: Entry? = nil,
    mutate: @escaping (inout GroupRecord) -> Void,
    applyLoaded: @escaping (Room) -> Void,
    done: ((Bool) -> Void)?
  ) {
    io.async { [self] in
      let result = Result { try mutateRecordOnIO(id, mutate) }
      DispatchQueue.main.async { [self] in
        switch result {
        case .success(let updated):
          if !deleted.contains(id) {
            entries[id] = updated
            if let room = rooms[id] { applyLoaded(room) }
            if loading == id { open(id) }
          }
          done?(true)
        case .failure(let error):
          if let fallback, !deleted.contains(id), rooms[id] == nil { entries[id] = fallback }
          ask(errorTitle, error.localizedDescription)
          done?(false)
        }
      }
    }
  }

  private func removeStoredOnIO(_ id: UUID, imagesDir: URL) throws {
    try storage.remove(id)
    try? FileManager.default.removeItem(at: imagesDir)
    lastWrittenData[id] = nil
    indexRows[id] = nil
    writeIndexOnIO()
  }

  func rename(_ room: Room, to name: String) {
    guard entries[room.id] != nil else { return }
    if rooms[room.id] == nil { rooms[room.id] = room }
    let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
    room.customTitle = clean.isEmpty ? nil : clean
    save(room)
  }
  func renameAsync(_ id: UUID, to name: String, done: ((Bool) -> Void)? = nil) {
    guard let previous = entries[id] else { done?(false); return }
    if let room = rooms[id] {
      rename(room, to: name)
      done?(true)
      return
    }
    let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let title = clean.isEmpty ? nil : clean
    if let title { entries[id]?.title = title }
    mutateStoredAsync(
      id, errorTitle: "无法重命名", fallback: previous,
      mutate: { $0.customTitle = title },
      applyLoaded: { $0.customTitle = title }, done: done)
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
        entries[id] = try io.sync { try mutateRecordOnIO(id) { $0.archived = value ? true : nil } }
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
  func setArchivedAsync(_ id: UUID, _ value: Bool, done: ((Bool) -> Void)? = nil) {
    guard let previous = entries[id] else { done?(false); return }
    if rooms[id] != nil {
      setArchived(id, value)
      done?(true)
      return
    }
    guard previous.archived != value else { done?(true); return }
    entries[id]?.archived = value
    if value { clearUnread(id) }
    mutateStoredAsync(
      id, errorTitle: value ? "无法归档" : "无法取消归档", fallback: previous,
      mutate: { $0.archived = value ? true : nil },
      applyLoaded: { $0.archived = value }, done: done)
  }
  func config(for id: UUID) throws -> IndependentConfig {
    if let room = rooms[id] { return room.independent }
    return try io.sync { try storage.read(id, decoder: ioDecoder).config }
  }
  func loadConfig(for id: UUID, completion: @escaping (Result<IndependentConfig, Error>) -> Void) {
    if let room = rooms[id] {
      completion(.success(room.independent))
      return
    }
    io.async { [self] in
      let result = Result { try storage.read(id, decoder: ioDecoder).config }
      DispatchQueue.main.async { completion(result) }
    }
  }
  func updateModels(_ id: UUID, gpt: ModelOption?, gemini: ModelOption?) {
    guard entries[id] != nil else { return }
    if let room = rooms[id] {
      room.updateModels(gpt: gpt, gemini: gemini)
      return
    }
    do {
      _ = try io.sync { try mutateRecordOnIO(id) { $0.config = $0.config.updating(gpt: gpt, gemini: gemini) } }
      if loading == id { open(id) }
    } catch {
      ask("无法更新模型设置", error.localizedDescription)
    }
  }
  func updateModelsAsync(_ id: UUID, gpt: ModelOption?, gemini: ModelOption?, done: ((Bool) -> Void)? = nil) {
    guard entries[id] != nil else { done?(false); return }
    if let room = rooms[id] {
      room.updateModels(gpt: gpt, gemini: gemini)
      done?(true)
      return
    }
    mutateStoredAsync(
      id, errorTitle: "无法更新模型设置",
      mutate: { $0.config = $0.config.updating(gpt: gpt, gemini: gemini) },
      applyLoaded: { $0.updateModels(gpt: gpt, gemini: gemini) }, done: done)
  }
  private func detachRoomOnMain(_ id: UUID) {
    if loading == id {
      loading = nil
      selectionTicket = UUID()
    }
    if active?.id == id { active = nil }
    writes[id] = nil
    ticketLock.withLock { latestWriteTickets[id] = nil }
    bookmarks[id] = nil
    deleted.insert(id)
    entries[id] = nil
    clearUnread(id)
    let room = rooms.removeValue(forKey: id)
    room?.followUps.removeAll()
    room?.followUpTimer?.invalidate()
    room?.pending.removeAll()
    room?.stopAll()
  }
  func forget(_ id: UUID) {
    guard entries[id] != nil else { return }
    let imagesDir = Room.imageDirectory(id)
    do {
      try io.sync { try removeStoredOnIO(id, imagesDir: imagesDir) }
    } catch {
      ask("删除失败", error.localizedDescription)
      return
    }
    detachRoomOnMain(id)
  }
  func forgetAsync(_ id: UUID, done: ((Bool) -> Void)? = nil) {
    guard entries[id] != nil else { done?(false); return }
    let imagesDir = Room.imageDirectory(id)
    detachRoomOnMain(id)
    io.async { [self] in
      let result = Result { try removeStoredOnIO(id, imagesDir: imagesDir) }
      DispatchQueue.main.async {
        if case .failure(let error) = result {
          ask("删除失败", error.localizedDescription)
          done?(false)
        } else {
          done?(true)
        }
      }
    }
  }
  func shutdown() {
    for room in rooms.values {
      room.followUpTimer?.invalidate()
      save(room)
      room.stopAll()
    }
    CLIJob.shutdown()
    io.sync {}
  }
}
