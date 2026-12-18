import Cocoa
import SwiftUI

struct ModelOption: Hashable, Codable {
  let id: String
  let name: String
  let effort: String
  var level: String { effort == "xhigh" ? "XHigh" : effort.capitalized }
  var key: String { id + ":" + effort }
  var detail: String {
    var name = name
    for prefix in ["GPT-", "GPT ", "Gemini "] where name.hasPrefix(prefix) {
      name.removeFirst(prefix.count)
    }
    return name + (level.isEmpty ? "" : " · " + level)
  }
  static func codex(_ result: JSON) -> [Self] {
    var options = [Self]()
    for m in result["data"] as? [JSON] ?? [] {
      guard let id = m["model"] as? String, id.hasPrefix("gpt-"),
        let label = m["displayName"] as? String
      else { continue }
      let levels = (m["supportedReasoningEfforts"] as? [JSON] ?? []).compactMap {
        $0["reasoningEffort"] as? String
      }
      for e in levels.isEmpty ? [""] : levels {
        options.append(
          Self(id: id, name: label.replacingOccurrences(of: "-", with: " "), effort: e))
      }
    }
    return options
  }
  static func gemini(_ output: String) -> [Self] {
    output.split(whereSeparator: \.isNewline).compactMap { row in
      let fields = row.split(separator: "\t", maxSplits: 1)
      guard fields.count == 2, fields[0].hasPrefix("gemini-"), fields[1].hasPrefix("Gemini ") else {
        return nil
      }
      var name = String(fields[1])
      var effort = ""
      if let i = name.range(of: " (", options: .backwards), name.last == ")" {
        effort = String(name[i.upperBound...].dropLast()).lowercased()
        name = String(name[..<i.lowerBound])
      }
      return Self(id: String(fields[0]), name: name, effort: effort)
    }
  }
}

func geminiOptions() throws -> [ModelOption] {
  let p = Process()
  let pipe = Pipe()
  p.executableURL = try agyExecutable()
  p.arguments = ["models"]
  p.currentDirectoryURL = base
  p.standardOutput = pipe
  p.standardInput = FileHandle.nullDevice
  p.standardError = FileHandle.nullDevice
  try p.run()
  let timeout = DispatchWorkItem { terminateProcess(p) }
  DispatchQueue.global().asyncAfter(deadline: .now() + 25, execute: timeout)
  defer { timeout.cancel() }
  let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
  p.waitUntilExit()
  guard p.terminationStatus == 0 else { throw Fail("读取 Gemini 模型失败，请检查登录或网络。") }
  return ModelOption.gemini(String(decoding: data, as: UTF8.self))
}
struct IndependentConfig: Codable {
  let directory: URL
  let gpt: ModelOption
  let gemini: ModelOption
  var additional: [URL]?
  var roots: [URL] { [directory] + (additional ?? []) }
  var directoryArgs: [String] { (additional ?? []).flatMap { ["--add-dir", $0.path] } }
  static func label(_ folders: [URL]) -> String {
    guard let first = folders.first else { return "" }
    return first.lastPathComponent + (folders.count > 1 ? " +\(folders.count - 1)" : "")
  }
  func option(_ target: Participant) -> ModelOption { target == .gpt ? gpt : gemini }
  func updating(gpt: ModelOption? = nil, gemini: ModelOption? = nil) -> IndependentConfig {
    IndependentConfig(
      directory: directory, gpt: gpt ?? self.gpt, gemini: gemini ?? self.gemini,
      additional: additional)
  }
}

private struct ModelPopup: NSViewRepresentable {
  let titles: [String]
  let selection: String
  let pick: (String) -> Void
  final class Handler: NSObject {
    var pick: ((String) -> Void)?
    @objc func chosen(_ sender: NSPopUpButton) {
      if let title = sender.titleOfSelectedItem { pick?(title) }
    }
  }
  func makeCoordinator() -> Handler { Handler() }
  func makeNSView(context: Context) -> NSPopUpButton {
    let field = NSPopUpButton(frame: .zero, pullsDown: false)
    field.controlSize = .large
    field.font = .systemFont(ofSize: 14)
    field.target = context.coordinator
    field.action = #selector(Handler.chosen(_:))
    field.setContentHuggingPriority(.defaultLow, for: .horizontal)
    field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return field
  }
  func updateNSView(_ field: NSPopUpButton, context: Context) {
    context.coordinator.pick = pick
    if field.itemTitles != titles {
      field.removeAllItems()
      field.addItems(withTitles: titles)
    }
    field.selectItem(withTitle: selection)
    field.isEnabled = titles.count > 1
  }
}
private enum ModelCatalogCache {
  private static let lock = NSLock()
  private static var entries = [Participant: (options: [ModelOption], at: Date)]()
  private static let ttl: TimeInterval = 600

  static func get(_ target: Participant) -> [ModelOption]? {
    lock.withLock {
      guard let hit = entries[target], Date().timeIntervalSince(hit.at) < ttl else { return nil }
      return hit.options
    }
  }
  static func set(_ target: Participant, _ options: [ModelOption]) {
    lock.withLock { entries[target] = (options, Date()) }
  }
  static func clear(_ target: Participant) {
    _ = lock.withLock { entries.removeValue(forKey: target) }
  }
}

private struct ModelRow: View {
  let target: Participant
  let current: ModelOption?
  @Binding var choice: ModelOption?
  @State private var options = [ModelOption]()
  @State private var problem = ""
  @State private var loading = false
  var reveal: () -> Void = {}

  private func applyLoaded(_ list: [ModelOption]) {
    options = list
    if let current {
      // Never replace a saved option silently if the catalogue changed.
      choice = list.first { $0.key == current.key }
    } else {
      let key = target == .gpt ? "freshGPT" : "freshGemini"
      let preferred = UserDefaults.standard.string(forKey: key)
      let saved = list.first { $0.key == preferred }
      if preferred != nil && saved == nil { reveal() }
      choice = saved ?? list.first {
        $0.name == list.first?.name && $0.effort == "high"
      } ?? list.first
    }
  }

  private func load(force: Bool = false) {
    guard !loading, force || options.isEmpty else { return }
    if !force, let cached = ModelCatalogCache.get(target), !cached.isEmpty {
      applyLoaded(cached)
      return
    }
    if force { ModelCatalogCache.clear(target) }
    loading = true
    problem = ""
    DispatchQueue.global(qos: .userInitiated).async {
      let result = Result { () throws -> [ModelOption] in
        let list = try target == .gpt ? CodexReader().models() : geminiOptions()
        guard !list.isEmpty else { throw Fail("没有可用模型，请检查登录。") }
        return list
      }
      RunLoop.main.perform(inModes: [.common, .modalPanel]) {
        loading = false
        switch result {
        case .success(let list):
          ModelCatalogCache.set(target, list)
          applyLoaded(list)
        case .failure(let error):
          problem = (error as? Fail)?.description ?? error.localizedDescription
          reveal()
        }
      }
    }
  }
  var names: [String] {
    var seen = Set<String>()
    return options.map(\.name).filter { seen.insert($0).inserted }
  }
  var body: some View {
    HStack(spacing: 14) {
      Face(model: target, size: 23)
      Text(target.rawValue).font(.system(size: 15, weight: .medium)).frame(
        width: 75, alignment: .leading)
      if !problem.isEmpty {
        Text(current.map { $0.detail + "（保留）" } ?? problem)
          .foregroundStyle(.secondary).lineLimit(1).help(problem)
        Spacer()
        Button("重新读取") { load(force: true) }
      } else if !options.isEmpty {
        let unavailable = "保留原设置 · " + (current?.detail ?? "")
        ModelPopup(titles: choice == nil ? [unavailable] + names : names,
                   selection: choice?.name ?? unavailable) { name in
          let subset = options.filter { $0.name == name }
          let effort = choice?.effort ?? current?.effort
          self.choice = subset.first { $0.effort == effort } ?? subset.first
        }.frame(maxWidth: .infinity)
        if let choice {
          let levels = options.filter { $0.name == choice.name }
          let label: (ModelOption) -> String = { $0.level.isEmpty ? "默认" : $0.level }
          ModelPopup(titles: levels.map(label), selection: label(choice)) { level in
            self.choice = levels.first { label($0) == level }
          }.frame(width: 132)
        } else {
          Text("原选项不可用").foregroundStyle(.secondary).frame(width: 132)
        }
      } else {
        ProgressView().controlSize(.small)
        Text("正在读取可用模型…").foregroundStyle(.secondary)
        Spacer()
      }
    }.controlSize(.large).frame(height: 38).onAppear { load() }
  }
}

private struct ModelFields: View {
  var current: IndependentConfig?
  @Binding var gpt: ModelOption?
  @Binding var gemini: ModelOption?
  var reveal: () -> Void = {}
  var body: some View {
    VStack(spacing: 12) {
      HStack(spacing: 14) {
        Text("参与者").frame(width: 112, alignment: .leading)
        Text("模型").frame(maxWidth: .infinity, alignment: .leading)
        Text("思考强度").frame(width: 132, alignment: .leading)
      }.font(.callout).foregroundStyle(.secondary)
      ModelRow(target: .gpt, current: current?.gpt, choice: $gpt, reveal: reveal)
      ModelRow(target: .gemini, current: current?.gemini, choice: $gemini, reveal: reveal)
    }
  }
}

struct ModelSettingsTarget: Identifiable {
  let id: UUID
  let title: String
  let current: IndependentConfig
}

struct ModelSettings: View {
  let target: ModelSettingsTarget
  let apply: (ModelOption?, ModelOption?) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var gpt: ModelOption?
  @State private var gemini: ModelOption?

  var body: some View {
    let current = target.current
    VStack(alignment: .leading, spacing: 18) {
      VStack(alignment: .leading, spacing: 4) {
        Text("模型与思考强度").font(.system(size: 20, weight: .semibold))
        if !target.title.isEmpty {
          Text(verbatim: target.title).font(.callout).foregroundStyle(.secondary).lineLimit(1)
        }
      }
      ModelFields(current: current, gpt: $gpt, gemini: $gemini)
      Divider()
      HStack {
        Text("仅对该对话生效，正在进行的回答不受影响。")
          .font(.callout).foregroundStyle(.secondary)
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("保存") {
          apply(gpt, gemini)
          dismiss()
        }.keyboardShortcut(.defaultAction)
          .disabled((gpt ?? current.gpt).key == current.gpt.key
            && (gemini ?? current.gemini).key == current.gemini.key)
      }.controlSize(.large)
    }.padding(24).frame(width: 600).fixedSize(horizontal: false, vertical: true)
  }
}

func projectFolders(_ urls: [URL]) -> [URL] {
  var seen = Set<String>()
  return urls.map { $0.standardizedFileURL.resolvingSymlinksInPath() }.filter {
    $0.isFileURL && seen.insert($0.path).inserted
  }
}

enum RecentFolders {
  private static let key = "recentFolders"
  private static let legacyKey = "freshFolder"
  static let limit = 5

  static func exists(_ url: URL) -> Bool {
    var dir: ObjCBool = false
    return FileManager.default.fileExists(atPath: url.path, isDirectory: &dir) && dir.boolValue
  }

  static func load(_ defaults: UserDefaults = .standard) -> [URL] {
    let saved = (defaults.stringArray(forKey: key) ?? []).map { URL(fileURLWithPath: $0) }
    let legacy = defaults.url(forKey: legacyKey).map { [$0] } ?? []
    return Array(projectFolders(saved + legacy).prefix(limit))
  }

  static func record(_ urls: [URL], in defaults: UserDefaults = .standard) {
    let combined = Array(projectFolders(urls + load(defaults)).prefix(limit))
    defaults.set(combined.map(\.path), forKey: key)
    if let first = combined.first { defaults.set(first, forKey: legacyKey) }
  }

  static func suggestions(from entries: [GroupHistory.Entry], defaults: UserDefaults = .standard) -> [URL] {
    let fromHistory = entries.sorted { $0.date > $1.date }.flatMap(\.folders)
    var seenRaw = Set<String>()
    var seenResolved = Set<String>()
    var result = [URL]()
    result.reserveCapacity(limit)
    for url in load(defaults) + fromHistory {
      guard url.isFileURL else { continue }
      let standardized = url.standardizedFileURL
      guard seenRaw.insert(standardized.path).inserted else { continue }
      let resolved = standardized.resolvingSymlinksInPath()
      guard seenResolved.insert(resolved.path).inserted, exists(resolved) else { continue }
      result.append(resolved)
      if result.count == limit { break }
    }
    return result
  }
}

struct IndependentSetup: View {
  let finish: (IndependentConfig?) -> Void
  @State var folders = [URL]()
  var recentFolders = [URL]()
  @State var gpt: ModelOption?
  @State var gemini: ModelOption?
  @State var expanded = false
  func chooseFolder(adding: Bool) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = true
    panel.prompt = adding ? "添加" : "选择"
    panel.directoryURL = folders.first?.deletingLastPathComponent()
    if panel.runModal() == .OK {
      folders = projectFolders((adding ? folders : []) + panel.urls)
    }
  }
  private var projects: some View {
    VStack(spacing: 6) {
      HStack {
        Text("工作文件夹").font(.system(size: 14, weight: .medium))
        Spacer()
        if !folders.isEmpty {
          Button("重选…") { chooseFolder(adding: false) }.buttonStyle(.link)
        }
        Button(folders.isEmpty ? "选择文件夹…" : "添加…") { chooseFolder(adding: true) }
      }
      ScrollView {
        VStack(spacing: 0) {
          ForEach(folders, id: \.path) { url in
            HStack(spacing: 10) {
              Image(systemName: "folder").foregroundStyle(.secondary)
              Text(url.path).lineLimit(1).truncationMode(.middle).help(url.path)
              Spacer()
              if folders.first == url {
                Text("主目录").font(.callout).foregroundStyle(.secondary)
              } else {
                Button("设为主目录") { folders = projectFolders([url] + folders) }.buttonStyle(.link)
                  .font(.callout)
              }
              Button {
                folders.removeAll { $0 == url }
              } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
              }.buttonStyle(.plain).help("从本次对话移除").accessibilityLabel(
                "移除 " + url.lastPathComponent)
            }.frame(height: 32)
          }
        }.padding(.horizontal, 12)
      }.frame(maxWidth: .infinity)
        .frame(height: CGFloat(32 * max(1, min(3, folders.count))))
        .overlay { if folders.isEmpty { Text("可一次选择多个文件夹").foregroundStyle(.secondary) } }
        .padding(.vertical, 6).background(
          Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
      if !recentFolders.isEmpty {
        HStack(spacing: 8) {
          Text("最近").font(.caption).foregroundStyle(.secondary)
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
              ForEach(recentFolders, id: \.path) { url in
                let active = folders.contains(url)
                Button {
                  if NSEvent.modifierFlags.contains(.option) {
                    folders = projectFolders(folders + [url])
                  } else {
                    folders = [url]
                  }
                } label: {
                  HStack(spacing: 4) {
                    Image(systemName: "folder").font(.system(size: 11))
                    Text(verbatim: url.lastPathComponent).lineLimit(1)
                  }
                  .font(.system(size: 12, weight: active ? .medium : .regular))
                  .foregroundStyle(active ? Color.accentColor : Color.secondary)
                  .padding(.horizontal, 9).padding(.vertical, 4)
                  .background(
                    active ? Color.accentColor.opacity(0.11) : Color.primary.opacity(0.045),
                    in: Capsule()
                  )
                  .overlay(
                    Capsule().strokeBorder(
                      active ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.06))
                  )
                }
                .buttonStyle(.plain)
                .help(url.path + "\n点击设为工作文件夹，按住 ⌥ 点击追加")
              }
            }
          }
        }.padding(.top, 2)
      }
    }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      Text("新对话").font(.system(size: 23, weight: .semibold))
      Text("GPT 和 Gemini 都可以按各自权限读写这些文件夹。").font(.system(size: 14)).foregroundStyle(.secondary)
      projects
      VStack(alignment: .leading, spacing: expanded ? 12 : 0) {
        Button {
          expanded.toggle()
        } label: {
          HStack(spacing: 8) {
            Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption)
            Text("模型与思考强度").fontWeight(.medium)
            Spacer()
            if !expanded {
              if let gpt, let gemini {
                Text("GPT \(gpt.detail)　 Gemini \(gemini.detail)").foregroundStyle(.secondary).lineLimit(1)
              } else {
                Text("正在读取…").foregroundStyle(.secondary)
              }
            }
          }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityValue(expanded ? "已展开" : "已收起")
        // Keep both catalogues mounted so a disclosure never restarts the CLIs.
        ModelFields(gpt: $gpt, gemini: $gemini) { expanded = true }
          .fixedSize(horizontal: false, vertical: true)
          .frame(height: expanded ? nil : 0).clipped()
          .allowsHitTesting(expanded).accessibilityHidden(!expanded)
      }
      Divider()
      HStack {
        Text("聊天记录保存在本机。").font(.callout).foregroundStyle(.secondary)
        Spacer()
        Button("取消") { finish(nil) }.keyboardShortcut(.cancelAction)
        Button("开始对话") {
          guard let directory = folders.first, let gpt, let gemini else { return }
          let valid = folders.filter(RecentFolders.exists)
          guard valid.count == folders.count else {
            folders = valid
            ask("文件夹不可用", "已移除找不到的文件夹，请重新核对。")
            return
          }
          RecentFolders.record(folders)
          UserDefaults.standard.set(gpt.key, forKey: "freshGPT")
          UserDefaults.standard.set(gemini.key, forKey: "freshGemini")
          finish(
            IndependentConfig(
              directory: directory, gpt: gpt, gemini: gemini, additional: Array(folders.dropFirst())
            ))
        }.keyboardShortcut(.defaultAction).disabled(folders.isEmpty || gpt == nil || gemini == nil)
      }.controlSize(.large)
    }.padding(26).frame(width: 620).fixedSize(horizontal: false, vertical: true)
  }
}
func chooseIndependent() -> IndependentConfig? {
  var result: IndependentConfig?
  let recent = RecentFolders.suggestions(from: Array(groups.entries.values))
  let initial = recent.first.map { [$0] } ?? []
  let view = IndependentSetup(
    finish: {
      result = $0
      NSApp.stopModal()
    }, folders: initial, recentFolders: recent)
  let window = RelayWindow(title: "新对话")
  window.titleVisibility = .hidden
  window.titlebarAppearsTransparent = true
  window.present(view, fitContent: true)
  return result
}

extension Room {
  func startJob(_ q: Question, _ config: IndependentConfig, fork: Bool = false) {
    let target = q.target
    guard let slot = pending[target] else { return }
    let job = CLIJob(roomID: id)
    job.activity.onChange = { [weak self] phase in
      self?.report(phase, for: target, token: slot.token)
    }
    let prior = q.followUpTo.map { anchor in
      discussion.lines.filter { $0.id == anchor || $0.followUpTo == anchor }
    }
    var recordedFirstReply = false
    job.onPreview = { [weak self] text in
      guard let self, let active = self.pending[target], active.token == slot.token, active.paused == nil else { return }
      let preview = prior.map { FollowUp.delta(text, after: $0, streaming: true) } ?? text
      active.preview = preview
      if !recordedFirstReply && q.followUpTo == nil && preview.contains(where: { !$0.isWhitespace && !$0.isNewline }) {
        recordedFirstReply = true
        self.recordFirstReply(target, for: q.line.id)
      }
    }
    let roomID = id
    let previous = sessions[target]
    jobs[target] = job
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = Result {
        try job.run(
          config, q, previous: previous, fork: fork,
          choice: { [weak self] request in
            DispatchQueue.main.async { [weak self] in
              guard let self, self.pending[target]?.token == slot.token else {
                request.cancel()
                return
              }
              self.pending[target]?.choice = request
              if self.window?.isKeyWindow != true {
                NSApp.requestUserAttention(.informationalRequest)
              }
              groups.markUnread(self)
            }
          },
          asyncQuestions: { [weak self] prompts in
            DispatchQueue.main.async { [weak self] in
              guard let self, self.pending[target]?.token == slot.token, !prompts.isEmpty else { return }
              let waits = prompts.map { ChoiceWait($0, isAsync: true) }
              self.asyncChoices[target, default: []].append(
                AsyncChoiceBatch(questionID: q.line.id, pending: waits))
              if self.window?.isKeyWindow != true {
                NSApp.requestUserAttention(.informationalRequest)
              }
              groups.markUnread(self)
            }
          }
        ) { [weak self] session in
          DispatchQueue.main.async { [weak self] in
            guard let self, self.pending[target]?.token == slot.token else { return }
            self.received(q, session: session)
            if job.autoForked {
              self.notice = "\(target.rawValue) 原对话被占用，已自动转到新分支，后续消息将发到这里。"
            } else if fork {
              self.notice = "\(target.rawValue) 已转到新分支，后续消息将发到这里。"
            }
          }
        }
      }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.pending[target]?.token == slot.token else {
          let folder = Room.imageDirectory(roomID).standardizedFileURL.path
          for url in job.files where url.deletingLastPathComponent().standardizedFileURL.path == folder {
            try? FileManager.default.removeItem(at: url)
          }
          return
        }
        self.jobs[target] = nil
        switch result {
        case .success(let text):
          self.finish(q, reply: text.trimmingCharacters(in: .newlines), context: job.activity.context, files: job.files)
          CLIJob.prewarm(for: target, config: config)
          if target == .gemini, let sample = job.activity.context, sample.compactionLimit == nil,
            let session = self.sessions[.gemini],
            let lineID = self.discussion.lines.last(where: {
              $0.questionID == q.line.id && $0.speaker == target.rawValue
            })?.id
          {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.15) { [weak self] in
              guard let limit = GeminiContext.limit(session: session, sample: sample, latest: true) else { return }
              DispatchQueue.main.async { [weak self] in
                self?.setCompactionLimit(limit, for: lineID)
              }
            }
          }
        case .failure(let failure as CLIJob.ResumeFailure):
          self.pending[target]?.resumeFailure = failure
          self.pause(target, "未发送。" + failure.message)
        case .failure(let stopped as ApprovalStopped):
          self.pending[target] = nil
          self.notice = stopped.message
          groups.save(self)
        case .failure(let error):
          self.pause(target, (error as? Fail)?.description ?? error.localizedDescription)
        }
      }
    }
  }
  func retry(_ model: Participant, fork: Bool = false) {
    guard let slot = pending[model], let failure = slot.resumeFailure,
      !fork || failure.canFork, jobs[model] == nil else { return }
    let config = independent
    let question = slot.question
    if question.followUpTo == nil {
      do { try Draft.validateFiles(question.line.files ?? []) }
      catch { pause(model, (error as? Fail)?.description ?? "附件不可用。"); return }
    }
    pending[model] = Pending(question: question, setting: config.option(model).detail)
    startJob(question, config, fork: fork)
  }

  var waitingForChoice: Participant? {
    if let blocking = Participant.allCases.filter({ pending[$0]?.choice != nil }).min(by: {
      (pending[$0]?.choice?.arrived ?? .max) < (pending[$1]?.choice?.arrived ?? .max)
    }) {
      return blocking
    }
    return Participant.allCases.filter { asyncChoices[$0]?.first?.pending.first != nil }.min {
      (asyncChoices[$0]?.first?.pending.first?.arrived ?? .max)
        < (asyncChoices[$1]?.first?.pending.first?.arrived ?? .max)
    }
  }
  func activeChoice(for model: Participant) -> ChoiceWait? {
    pending[model]?.choice ?? asyncChoices[model]?.first?.pending.first
  }
  var pendingChoiceCount: Int {
    let blocking = pending.values.filter { $0.choice != nil }.count
    let async = asyncChoices.values.joined().reduce(0) { $0 + $1.pending.count }
    return blocking + async
  }
  private static func formatAsyncAnswers(_ items: [(prompt: ChoicePrompt, answers: [String])]) -> String {
    if items.count == 1 {
      return items[0].answers.joined(separator: "、")
    }
    return items.enumerated().map { index, item in
      "\(index + 1). \(item.prompt.question)\n\(item.answers.joined(separator: "、"))"
    }.joined(separator: "\n\n")
  }
  func sendAsyncChoiceReply(_ model: Participant, _ batch: AsyncChoiceBatch) {
    guard !batch.answers.isEmpty, pending[model] == nil else { return }
    let body = Self.formatAsyncAnswers(batch.answers)
    let questions = discussion.begin([model], body, explicit: true, files: [], inlineImages: true, quotes: [])
    lastActivity = Date()
    archived = false
    notice = ""
    interruptedTargets.removeAll { $0 == model }
    interruptedQuestions.removeValue(forKey: model)
    groups.clearUnread(id)
    for q in questions {
      pending[q.target] = Pending(question: q, setting: independent.option(q.target).detail)
    }
    groups.save(self)
    for q in questions { startJob(q, independent) }
  }
  func skipQuestion(_ model: Participant, _ request: ChoiceWait) {
    submitChoice(model, request, [])
  }
  func respond(_ model: Participant, _ request: ChoiceWait, _ answers: [String]) {
    guard !answers.isEmpty else { return }
    submitChoice(model, request, answers)
  }
  private func submitChoice(_ model: Participant, _ request: ChoiceWait, _ answers: [String]) {
    if pending[model]?.choice === request {
      pending[model]?.choice = nil
      pending[model]?.phase = .waiting
      lastActivity = Date()
      if request.prompt.permission == nil, let id = pending[model]?.question.line.id {
        discussion.recordChoice(model, prompt: request.prompt, answers: answers, for: id)
      }
      request.resolve(answers)
      groups.save(self)
      return
    }
    guard var queue = asyncChoices[model], !queue.isEmpty, queue[0].pending.first === request else { return }
    var batch = queue[0]
    batch.pending.removeFirst()
    if !answers.isEmpty {
      batch.answers.append((request.prompt, answers))
    }
    if !batch.pending.isEmpty {
      queue[0] = batch
      asyncChoices[model] = queue
      return
    }
    queue.removeFirst()
    asyncChoices[model] = queue.isEmpty ? nil : queue
    guard !batch.answers.isEmpty else { return }
    let replyText = Self.formatAsyncAnswers(batch.answers)
    if let job = jobs[model], let slot = pending[model], slot.question.line.id == batch.questionID {
      let token = slot.token
      job.steer(replyText) { [weak self] outcome in
        DispatchQueue.main.async { [weak self] in
          guard let self else { return }
          switch outcome {
          case .accepted:
            self.lastActivity = Date()
            for item in batch.answers {
              self.discussion.recordChoice(model, prompt: item.prompt, answers: item.answers, for: batch.questionID)
            }
            groups.save(self)
          case .rejected:
            if self.pending[model] == nil {
              self.sendAsyncChoiceReply(model, batch)
            } else if self.pending[model]?.token == token {
              self.deferredAsyncReplies[model] = batch
            }
          case .cancelled:
            break
          }
        }
      }
    } else if pending[model] == nil {
      sendAsyncChoiceReply(model, batch)
    }
  }
  func stopJob(_ target: Participant) {
    let stoppedQuestionID = pending[target]?.question.line.id
    deferredAsyncReplies[target] = nil
    if let stoppedQuestionID, var queue = asyncChoices[target] {
      queue.removeAll { $0.questionID == stoppedQuestionID }
      asyncChoices[target] = queue.isEmpty ? nil : queue
    }
    jobs.removeValue(forKey: target)?.cancel()
    if let q = pending[target]?.question, discussion.unconfirmed.contains(q.line.id) {
      skip(target)
    } else {
      pending[target] = nil
      notice = "已停止 " + target.rawValue + " 的本轮任务。"
      groups.save(self)
    }
  }
  func stopAll() {
    for job in jobs.values { job.cancel() }
    jobs.removeAll()
  }
}
