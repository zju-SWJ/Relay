import Carbon
import Cocoa

let app = NSApplication.shared
#if RELAY_TESTS
  let testRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
  let base = testRoot.appendingPathComponent("Application Support/Relay", isDirectory: true)
  let cli = testRoot.appendingPathComponent("agent").path
  func agyExecutable() throws -> URL { URL(fileURLWithPath: cli) }
#else
  let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("Relay", isDirectory: true)
  let cli =
    "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
  func agyExecutable() throws -> URL {
    let paths = [
      NSHomeDirectory() + "/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy",
    ]
    guard let path = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
      throw Fail("找不到 Antigravity CLI（agy）。")
    }
    return URL(fileURLWithPath: path)
  }
#endif

func log(_ line: String) {
  let m = ISO8601DateFormatter().string(from: Date()) + " " + line + "\n"
  let u = base.appendingPathComponent("relay.log")
  if !FileManager.default.fileExists(atPath: u.path) {
    FileManager.default.createFile(atPath: u.path, contents: nil)
  }
  if let h = try? FileHandle(forWritingTo: u) {
    h.seekToEndOfFile()
    h.write(Data(m.utf8))
    try? h.close()
  }
}
func requestNativeAccess() -> Bool {
  AXIsProcessTrusted() || AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
}
struct Fail: Error, CustomStringConvertible {
  let description: String
  init(_ s: String) { description = s }
}
typealias JSON = [String: Any]
typealias AX = AXUIElement
func attr(_ e: AX, _ key: String) -> CFTypeRef? {
  var result: CFTypeRef?
  AXUIElementCopyAttributeValue(e, key as CFString, &result)
  return result
}
func str(_ e: AX, _ k: String) -> String { attr(e, k) as? String ?? "" }
func label(_ e: AX) -> String {
  let d = str(e, "AXDescription")
  return d.isEmpty ? str(e, "AXTitle") : d
}
func role(_ e: AX) -> String { str(e, "AXRole") }
func children(_ e: AX) -> [AX] { attr(e, "AXChildren") as? [AX] ?? [] }
func find(_ e: AX, _ depth: Int = 0, _ test: (AX) -> Bool) -> AX? {
  if test(e) { return e }
  if depth < 35 { for c in children(e) { if let r = find(c, depth + 1, test) { return r } } }
  return nil
}
func agRoute(_ e: AX) -> String? {
  guard let url = attr(e, "AXURL") as? URL else { return nil }
  return agConversation(url)
}
func currentAG(_ root: AX) throws -> (id: String, page: AX) {
  guard let w = attr(root, "AXFocusedWindow"),
    let page = find(w as! AX, 0, { role($0) == "AXWebArea" && agRoute($0) != nil }),
    let id = agRoute(page)
  else { throw Fail("请在 Antigravity 打开一条已有对话") }
  return (id, page)
}
extension Pair {
  func web(_ root: AX) throws -> AX {
    let current = try currentAG(root)
    guard current.id == conversation else { throw Fail("Antigravity 对话已切换") }
    return current.page
  }
  // Called only after verifying the sending Codex thread. Never navigate the source.
  func openTargetAG(_ root: AX) throws {
    _ = try activateAG()
    if (try? web(root)) != nil { return }
    func sidebar() -> AX? {
      guard let win = attr(root, "AXFocusedWindow") else { return nil }
      return find(win as! AX, 0, { label($0) == "Sidebar" })
    }
    if sidebar() == nil, let win = attr(root, "AXFocusedWindow"),
      let toggle = find(win as! AX, 0, { role($0) == "AXButton" && label($0) == "Toggle Sidebar" })
    {
      try press(toggle)
      pause(0.3)
    }
    guard let side = sidebar(),
      let link = find(side, 0, { role($0) == "AXLink" && agRoute($0) == conversation }),
      isFront(agID)
    else { throw Fail("未在 Antigravity 侧边栏找到配对对话") }
    try press(link)
    for _ in 0..<40 {
      pause(0.08)
      guard isFront(agID) else { throw Skip() }
      if (try? web(root)) != nil {
        pause(0.25)
        _ = try web(root)
        log("已切换到配对的 Antigravity 对话")
        return
      }
    }
    throw Fail("Antigravity 未切换到配对对话")
  }
}
func scan(_ page: AX) -> [AX] {
  var list = [AX]()
  func walk(_ e: AX, _ depth: Int) {
    if depth > 35 || label(e) == "Sidebar" { return }
    list.append(e)
    for c in children(e) { walk(c, depth + 1) }
  }
  walk(page, 0)
  return list
}
func pause(_ t: Double) { Thread.sleep(forTimeInterval: t) }
func press(_ e: AX) throws {
  guard AXUIElementPerformAction(e, "AXPress" as CFString) == .success else { throw Fail("按钮不可用") }
}
func rootForAG() throws -> AX {
  guard
    let a = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.antigravity")
      .first
  else { throw Fail("Antigravity 没有运行") }
  let root = AXUIElementCreateApplication(a.processIdentifier)
  AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
  return root
}
func activateAG() throws -> NSRunningApplication {
  guard
    let ag = NSRunningApplication.runningApplications(
      withBundleIdentifier: "com.google.antigravity"
    ).first
  else { throw Fail("未运行") }
  ag.activate(options: [])
  for _ in 0..<15 {
    if isFront(agID) { break }
    pause(0.05)
  }
  guard isFront(agID) else { throw Fail("无法切到 Antigravity") }
  pause(0.15)
  return ag
}
func clipboardSnapshot(_ pb: NSPasteboard) -> [NSPasteboardItem] {
  return (pb.pasteboardItems ?? []).map { old -> NSPasteboardItem in
    let item = NSPasteboardItem()
    for t in old.types { if let d = old.data(forType: t) { item.setData(d, forType: t) } }
    return item
  }
}

func restoreClipboard(_ pb: NSPasteboard, _ saved: [NSPasteboardItem], _ version: Int) {
  guard pb.changeCount == version else { return }
  pb.clearContents()
  if !saved.isEmpty { pb.writeObjects(saved) }
}
func withPaste<T>(
  _ item: NSPasteboardItem, on pb: NSPasteboard = .general, _ action: () throws -> T
) throws -> T {
  let version = pb.changeCount
  let saved = clipboardSnapshot(pb)
  guard pb.changeCount == version else { throw Fail("剪贴板已变化，已停止填入。") }
  pb.clearContents()
  guard pb.writeObjects([item]) else { throw Fail("写入剪贴板失败") }
  let written = pb.changeCount
  defer { restoreClipboard(pb, saved, written) }
  return try action()
}
func matchesCopy(_ text: String, _ fragments: [String]) -> Bool {
  func plain(_ s: String) -> String {
    String(s.filter { !$0.isWhitespace && !"*~\u{200B}\u{60}#_".contains($0) })
  }
  let body = plain(text)
  let parts = fragments.map(plain).filter { !$0.isEmpty }
  guard !parts.isEmpty, !body.isEmpty else { return false }
  if parts.joined() == body || plain(messageHint(fragments)) == body { return true }
  let anchors = parts.filter { $0.count >= 4 && body.contains($0) }
  guard let head = anchors.first, let tail = anchors.last else { return false }
  if head == tail { return head.count >= 8 && head.count * 2 >= body.count }
  guard let start = body.range(of: head) else { return false }
  return body[start.upperBound...].contains(tail)
}
struct BackgroundCopyUnavailable: Error {}
extension Pair {
  func copyAG(_ root: AX, _ copy: AX, visible: [String], background: Bool = false) throws -> String
  {
    _ = try web(root)
    let pb = NSPasteboard.general
    let saved = clipboardSnapshot(pb)
    let before = pb.changeCount
    guard background || isFront(agID) else { throw Skip() }
    let unfocused = background && !isFront(agID)
    try press(copy)
    for _ in 0..<(unfocused ? 5 : 30) {
      pause(0.05)
      let changed = pb.changeCount
      if changed != before, let s = pb.string(forType: .string), !s.isEmpty {
        guard matchesCopy(s, visible) else {
          throw Fail("复制结果与屏幕回复不匹配")
        }
        restoreClipboard(pb, saved, changed)
        _ = try web(root)
        return s
      }
    }
    if unfocused && pb.changeCount == before { throw BackgroundCopyUnavailable() }
    throw Fail("复制回复失败 · 变化次数 \(pb.changeCount-before)")
  }
}
func codexEditor(_ root: AX) throws -> AX {
  guard let win = attr(root, "AXFocusedWindow"),
    let ed = find(
      win as! AX, 0,
      {
        role($0) == "AXTextArea"
          && (attr($0, "AXDOMClassList") as? [String])?.contains("ProseMirror") == true
      })
  else { throw Fail("找不到 Codex 输入框") }
  return ed
}
extension Pair {
  func agEditor(_ root: AX) throws -> AX { try agInput(scan(try web(root))) }
  func agInput(_ nodes: [AX]) throws -> AX {
    let fields = nodes.filter {
      role($0) == "AXTextArea" && label($0) == "Message input"
    }
    guard fields.count == 1, let field = fields.first else { throw Fail("找不到唯一的 Antigravity 输入框") }
    return field
  }

}
func fillDraft(
  _ draft: String, root: AX, appID: String, editor: (AX) throws -> AX, initial: AX? = nil
) throws {
  let ed = try initial ?? editor(root)
  guard isFront(appID), let value = attr(ed, "AXValue") as? String, ["", "\n"].contains(value)
  else {
    throw Fail("请切到对应窗口，确认输入框为空。")
  }
  try requireEmptyAttachments(ed, appID)
  AXUIElementSetAttributeValue(ed, "AXFocused" as CFString, kCFBooleanTrue)
  pause(0.1)
  guard let mb = attr(root, "AXMenuBar"),
    let item = find(
      mb as! AX, 0, { role($0) == "AXMenuItem" && ["Paste", "粘贴"].contains(label($0)) }),
    isFront(appID), attr(ed, "AXFocused") as? Bool == true,
    CFEqual(ed, try editor(root)), str(ed, "AXValue") == value
  else { throw Fail("目标输入框变化，未粘贴") }
  let itemText = NSPasteboardItem()
  guard itemText.setString(draft, forType: .string) else { throw Fail("写入剪贴板失败") }
  try withPaste(itemText) {
    try press(item)
    // Poll the verified input, not the entire conversation. Never paste a second time.
    let start = ProcessInfo.processInfo.systemUptime
    var field = ed
    for delay in [0.04, 0.05, 0.08, 0.12, 0.2, 0.3, 0.42] {
      pause(delay)
      guard isFront(appID) else { throw Skip() }
      if role(field).isEmpty { field = try editor(root) }
      if matchesText(field, draft) {
        let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
        log("已核对引用正文 · \(ms) ms")
        return
      }
    }
    // The client may have replaced the input while processing a large paste.
    guard isFront(appID) else { throw Skip() }
    let latest = try editor(root)
    if matchesText(latest, draft) { return }
    let empty = str(latest, "AXValue").trimmingCharacters(in: .newlines).isEmpty
    log("正文未核对 · 输入框为空=\(empty)")
    throw Fail(empty ? "请检查对方的输入框是否为空。" : "输入框里的内容和所选消息不一致，请检查。")
  }
}

// A running Codex window may be foreground before the requested route finishes.
// Only repeat identification, never the navigation or the paste.
func waitForCodexTarget(front: () -> Bool, check: () throws -> Void) throws {
  for delay in [0.45, 0.35, 0.65, 1.0] {
    pause(delay)
    guard front() else { throw Skip() }
    do {
      try check()
      return
    } catch is Skip { continue }
  }
  throw Fail("未确认 Codex 目标对话，未粘贴")
}

extension Pair {
  func openTargetCodex() throws -> AX {
    guard let url = URL(string: "codex://threads/" + thread), NSWorkspace.shared.open(url)
    else { throw Fail("无法打开配对的 Codex 对话") }
    for _ in 0..<40 {
      pause(0.08)
      guard isFront(codexID),
        let target = NSRunningApplication.runningApplications(withBundleIdentifier: codexID).first
      else { continue }
      let root = AXUIElementCreateApplication(target.processIdentifier)
      AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
      try waitForCodexTarget(front: { isFront(codexID) }) {
        guard try currentCodex(target) == thread else { throw Skip() }
        guard (try? codexEditor(root)) != nil else { throw Skip() }
      }
      log("已确认配对的 Codex 目标对话")
      return root
    }
    throw Fail("无法切换到 Codex")
  }
}

let badge = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
let menu = NSMenu()
let labelRow = NSMenuItem(title: "", action: nil, keyEquivalent: "")
func status(_ line: String, _ symbol: String = "⇄") {
  badge.button?.title = badge.button?.image == nil ? symbol : (symbol.contains("!") ? "!" : "")
  badge.button?.toolTip = line
  labelRow.title = line
  labelRow.isHidden = !symbol.contains("!")
  log(line)
}

let codexID = "com.openai.codex"
let agID = "com.google.antigravity"
var keyBindings = ShortcutMap.load()
var shortcut: Chord { keyBindings[.forward] }
var editingKeys = false
var ready: String { "Relay" }
struct Skip: Error {}
func isFront(_ id: String) -> Bool {
  // NSWorkspace can still name the old app within one hotkey callback.
  guard let a = NSRunningApplication.runningApplications(withBundleIdentifier: id).first else {
    return false
  }
  let root = AXUIElementCreateApplication(a.processIdentifier)
  return attr(root, "AXFrontmost") as? Bool == true
}

// The client exposes a shell URL, not its route. Only accept a fresh
// deep link produced by the foreground client's Copy Chat Deep Link command.
func currentCodex(_ source: NSRunningApplication) throws -> String {
  guard source.bundleIdentifier == codexID, isFront(codexID)
  else { throw Skip() }
  let pb = NSPasteboard.general
  let saved = clipboardSnapshot(pb)
  let before = pb.changeCount
  guard
    let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_L), keyDown: true),
    let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_L), keyDown: false),
    isFront(codexID)
  else { throw Skip() }
  for event in [down, up] {
    event.flags = [.maskCommand, .maskAlternate]
    event.postToPid(source.processIdentifier)
  }
  for _ in 0..<30 {
    pause(0.04)
    let changed = pb.changeCount
    guard changed != before, let raw = pb.string(forType: .string),
      let url = URL(string: raw), url.scheme == "codex", url.host == "threads"
    else { continue }
    restoreClipboard(pb, saved, changed)
    guard let id = codexThread(url), isFront(codexID) else { throw Skip() }
    return id
  }
  log("忽略 · 未取得 Codex 当前对话链接")
  throw Skip()
}

let config = base.appendingPathComponent("pairs.json")
var store = PairStore(file: config)
let controls = PairControls()
let nativeQueue = DispatchQueue(label: "Relay.native", qos: .userInitiated)

func identifyPair() throws -> Pair {
  guard requestNativeAccess() else { throw Fail("需要 Relay 辅助功能权限") }
  let ag = try rootForAG()
  _ = try activateAG()
  let current = try currentAG(ag)
  let link = find(current.page, 0, { role($0) == "AXLink" && agRoute($0) == current.id })
  var name = link.map(label) ?? ""
  if name.isEmpty { name = label(current.page) }
  guard let client = NSRunningApplication.runningApplications(withBundleIdentifier: codexID).first
  else { throw Fail("请打开 Codex") }
  client.activate(options: [])
  for _ in 0..<30 {
    if isFront(codexID) { break }
    pause(0.06)
  }
  pause(0.2)
  guard isFront(codexID), let thread = try? currentCodex(client)
  else { throw Fail("请在 Codex 打开一条已有对话，再重新配对") }
  let title = (try? codexInfo(thread, turns: false)["name"] as? String) ?? ""
  guard try currentAG(ag).id == current.id else { throw Fail("Antigravity 对话已切换，请重试") }
  return Pair(
    thread: thread, conversation: current.id, codexName: String(title.prefix(96)),
    agName: String(name.prefix(96)))
}

@discardableResult
func ask(_ title: String, _ message: String, confirm: String? = nil) -> Bool {
  let alert = NSAlert()
  alert.messageText = title
  alert.informativeText = message
  alert.addButton(withTitle: confirm ?? "好")
  if confirm != nil { alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}" }
  app.activate(ignoringOtherApps: true)
  return alert.runModal() == .alertFirstButtonReturn
}
final class PairControls: NSObject, NSApplicationDelegate {
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if sender.modalWindow == nil { groups.present() }
    return false
  }
  var available = false
  var busy = false
  func markUsed(_ pair: Pair) throws {
    try store.update(pair) { $0.lastUsed = Date() }
    rebuildMenu()
  }
  func rebuildMenu() {
    menu.removeAllItems()
    menu.addItem(labelRow)
    groups.syncPairs()
    let open = menu.addItem(withTitle: "打开 Relay", action: #selector(openWorkspace), keyEquivalent: "")
    open.target = self
    let fresh = menu.addItem(withTitle: "新建群聊…", action: #selector(openIndependent), keyEquivalent: "")
    keyBindings[.newChat].apply(to: fresh)
    fresh.target = self
    menu.addItem(.separator())
    let management = NSMenu()
    for (pair, title) in store.menuPairs {
      let item = management.addItem(withTitle: title + "     ·     " + pair.usage, action: #selector(manage(_:)), keyEquivalent: "")
      item.representedObject = pair
      item.target = self
      item.toolTip = pair.details
    }
    let pick = menu.addItem(
      withTitle: "转发消息…      \(shortcut.title)", action: #selector(pickExcerpt),
      keyEquivalent: "")
    pick.target = self
    if !available { pick.action = nil }
    let add = menu.addItem(
      withTitle: "配对当前对话…", action: #selector(pairCurrent), keyEquivalent: "")
    add.target = self
    if !available { add.action = nil }
    let list = menu.addItem(
      withTitle: available ? "管理配对（\(store.entries.count)）" : "配对文件读取失败", action: nil,
      keyEquivalent: "")
    if !management.items.isEmpty { list.submenu = management }
    menu.addItem(.separator())
    let settings = menu.addItem(withTitle: "设置快捷键…", action: #selector(setKeys), keyEquivalent: "")
    settings.target = self
    menu.addItem(
      withTitle: "退出 Relay", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
  }
  func performAction(native: Bool = false, _ block: @escaping () throws -> Void) {
    guard !busy, available else {
      log("菜单 · 忙碌或配置不可用")
      return
    }
    busy = true
    pressed = nil
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
      func finish(_ error: Error?) {
        self.busy = false
        if let error {
          log("菜单 · 未完成操作")
          ask("未完成操作", (error as? Fail)?.description ?? error.localizedDescription)
        }
      }
      if native {
        nativeQueue.async {
          do {
            try block()
            DispatchQueue.main.async { finish(nil) }
          } catch { DispatchQueue.main.async { finish(error) } }
        }
      } else {
        do {
          try block()
          finish(nil)
        } catch { finish(error) }
      }
    }
  }
  func updated() {
    rebuildMenu()
    status("已保存 \(store.entries.count) 组配对 · \(shortcut.title) 转发消息")
  }
  @objc func setKeys() {
    performAction {
      editingKeys = true
      updateHotkey()
      defer {
        editingKeys = false
        updateHotkey()
      }
      KeySettings().run()
    }
  }
  @objc func openWorkspace() { groups.present() }
  @objc func openIndependent() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
      guard NSApp.modalWindow == nil, let config = chooseIndependent() else { return }
      groups.select(Room(independent: config))
      groups.present()
    }
  }
  @objc func pickExcerpt() {
    log("菜单 · 转发消息")
    startExcerpt(NSWorkspace.shared.frontmostApplication)
  }
  func startExcerpt(_ source: NSRunningApplication?) {
    performAction(native: true) {
      guard let source, let id = source.bundleIdentifier, [agID, codexID].contains(id), isFront(id)
      else { throw Fail("请先切到想转发的 Codex 或 Antigravity 对话") }
      do { try transfer(source) } catch is Skip { throw Fail("当前对话未配对或窗口已切换") }
    }
  }
  @objc func pairCurrent() {
    performAction(native: true) {
      let pair = try identifyPair()
      try DispatchQueue.main.sync {
        let conflicts = store.entries.filter { $0.overlaps(pair) }
        if let existing = conflicts.first(where: { $0.sameChats(pair) }) {
          try self.editPair(existing)
          return
        }
        try self.editPair(pair, replacing: conflicts)
      }
    }
  }
  @objc func manage(_ sender: NSMenuItem) {
    guard let selected = sender.representedObject as? Pair,
      let pair = store.fromCodex(selected.thread), pair.sameChats(selected)
    else { return }
    performAction { try self.editPair(pair) }
  }
  func editPair(_ pair: Pair, replacing conflicts: [Pair]? = nil) throws {
    guard let action = editPairWindow(pair, conflicts: conflicts) else { return }
    switch action {
    case .save(let name):
      if conflicts != nil {
        var newPair = pair
        newPair.rename(name)
        try store.bind(newPair)
      } else {
        try store.update(pair) { $0.rename(name) }
      }
    case .remove:
      guard conflicts == nil, ask("解除这组配对？", pair.details + "\n\n两边的对话都会保留。", confirm: "解除配对")
      else { return }
      try store.remove(pair)
    }
    updated()
  }
}
func setupPairs() {
  do {
    try store.load()
    controls.available = true
    log("已加载 \(store.entries.count) 组配对")
  } catch { log("配对文件读取失败，停用绑定") }
  controls.rebuildMenu()
  badge.menu = menu
}

func transfer(_ source: NSRunningApplication) throws {
  guard let id = source.bundleIdentifier, [agID, codexID].contains(id), isFront(id)
  else { throw Skip() }
  guard requestNativeAccess() else { throw Fail("需要 Relay 辅助功能权限") }
  let pair: Pair
  let messages: [Message]
  let model = id == codexID ? "GPT" : "Gemini"
  let target = id == codexID ? "Gemini" : "GPT"
  if id == codexID {
    let thread = try currentCodex(source)
    guard let match = DispatchQueue.main.sync(execute: { store.fromCodex(thread) }) else {
      throw Skip()
    }
    pair = match
    messages = try codexHistory(codexInfo(thread, turns: true))
  } else {
    let root = try rootForAG()
    guard let current = try? currentAG(root),
      let match = DispatchQueue.main.sync(execute: { store.fromAG(current.id) })
    else {
      throw Skip()
    }
    pair = match
    messages = try pair.agHistory(root)
  }
  guard
    let chosen = try DispatchQueue.main.sync(execute: {
      try selectMessages(messages, pair: pair, model: model)
    })
  else { return }
  if id == agID {
    _ = try activateAG()
    _ = try pair.web(rootForAG())
  }
  if chosen.discuss {
    let included = Set(chosen.files)
    var lines = try chosen.messages.map { message -> DiscussionLine in
      DiscussionLine(message.speaker, try message.body(included: included, showPaths: true))
    }
    let paths = extraPaths(chosen.files, in: lines.map(\.text).joined(separator: "\n"))
    if !paths.isEmpty {
      lines.append(DiscussionLine("我", "【本机附件】\n" + paths.joined(separator: "\n")))
    }
    DispatchQueue.main.sync { showRoom(pair, lines: lines) }
    return
  }
  let text = try excerpt(chosen.messages, model: model, files: chosen.files)
  let draft = Draft(text: text, files: chosen.files)
  let root: AX
  let editor: (AX) throws -> AX
  let targetID = id == codexID ? agID : codexID
  if targetID == agID {
    root = try rootForAG()
    try pair.openTargetAG(root)
    editor = pair.agEditor
  } else {
    root = try pair.openTargetCodex()
    editor = codexEditor
  }
  try fillDraft(draft.body, root: root, appID: targetID, editor: editor)
  try pasteImages(draft.images, draft: draft.body, root: root, appID: targetID, editor: editor)
  DispatchQueue.main.sync {
    do {
      try controls.markUsed(pair)
      status("已放入 \(target) 输入框")
    } catch {
      status("已放入 \(target) 输入框，未能更新使用时间", "⇄ !")
    }
  }
}
let signature: OSType = 0x524C_5954
var keyRef: EventHotKeyRef?
var pressed: NSRunningApplication?
func updateHotkey() {
  let allowed = [codexID, agID].contains(
    NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "")
  if !allowed || editingKeys {
    if let keyRef { UnregisterEventHotKey(keyRef) }
    keyRef = nil
    pressed = nil
    return
  }
  guard keyRef == nil else { return }
  var ref: EventHotKeyRef?
  let err = RegisterEventHotKey(
    shortcut.key, shortcut.mods, EventHotKeyID(signature: signature, id: 1),
    GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &ref)
  guard err == noErr, let ref else {
    status(shortcut.title + " 被占用", "⇄ !")
    return
  }
  keyRef = ref
  if !registeredOnce {
    registeredOnce = true
    log("已注册转发消息快捷键 " + shortcut.title)
  }
}
var registeredOnce = false
func prepareStorage() throws {
  try FileManager.default.createDirectory(
    at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
}
func observeCodexUpdates(_ name: String = "local.relay.codex.updated") {
  CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in
    DispatchQueue.main.async {
      for room in groups.rooms.values { room.checkCodexUpdate() }
    }
  }, name as CFString, nil, .deliverImmediately)
}

func installMainMenu() {
  let bar = NSMenu()
  func submenu(_ title: String) -> NSMenu {
    let child = NSMenu(title: title)
    bar.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = child
    return child
  }
  let application = submenu("Relay")
  application.addItem(withTitle: "关于 Relay", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
  application.addItem(.separator())
  application.addItem(withTitle: "快捷键设置…", action: #selector(PairControls.setKeys), keyEquivalent: ",").target = controls
  application.addItem(.separator())
  application.addItem(withTitle: "隐藏 Relay", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
  application.addItem(withTitle: "隐藏其他", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
    .keyEquivalentModifierMask = [.option, .command]
  application.addItem(withTitle: "全部显示", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
  application.addItem(.separator())
  application.addItem(withTitle: "退出 Relay", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

  let file = submenu("文件")
  let fresh = file.addItem(withTitle: "新对话…", action: #selector(PairControls.openIndependent), keyEquivalent: "")
  keyBindings[.newChat].apply(to: fresh)
  fresh.target = controls
  file.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
  let edit = submenu("编辑")
  edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
  edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
  edit.addItem(.separator())
  edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
  edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
  edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
  edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

  let windows = submenu("窗口")
  windows.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
  windows.addItem(withTitle: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
  windows.addItem(.separator())
  windows.addItem(withTitle: "打开 Relay", action: #selector(PairControls.openWorkspace), keyEquivalent: "").target = controls
  app.windowsMenu = windows
  app.mainMenu = bar
}

func start() {
  do {
    try prepareStorage()
  } catch {
    ask("无法创建 Relay 数据目录", error.localizedDescription)
    exit(1)
  }
  _ = NotificationCenter.default.addObserver(
    forName: NSApplication.willTerminateNotification, object: nil, queue: .main
  ) { _ in groups.shutdown() }
  // A pinned Dock tile may still show the icon from an older installation.
  if let url = Bundle.main.url(forResource: "Relay", withExtension: "icns"),
    let icon = NSImage(contentsOf: url) {
    app.applicationIconImage = icon
  }
  if let image = Bundle.main.image(forResource: "RelayTemplate") {
    image.isTemplate = true
    badge.button?.image = image
    badge.button?.imagePosition = .imageLeading
    badge.button?.setAccessibilityLabel("Relay")
    log("已加载 Relay 菜单栏图标")
  }
  setupPairs()
  app.delegate = controls
  installMainMenu()
  _ = NSWorkspace.shared.notificationCenter.addObserver(
    forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
  ) { _ in
    for room in groups.rooms.values where !room.followUps.isEmpty { room.armFollowUps() }
  }
  CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in
    DispatchQueue.main.async {
      for room in groups.rooms.values { room.checkGeminiUpdate() }
    }
  }, "local.relay.antigravity.updated" as CFString, nil, .deliverImmediately)
  observeCodexUpdates()
  groups.load()
  DispatchQueue.main.async { groups.present() }
  var events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
    EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
  }
  let result = InstallEventHandler(
    GetApplicationEventTarget(),
    { _, event, _ in
      var key = EventHotKeyID()
      guard
        GetEventParameter(
          event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
          MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr, key.signature == signature,
        key.id == 1
      else { return OSStatus(eventNotHandledErr) }
      if GetEventKind(event) == UInt32(kEventHotKeyPressed) {
        if !controls.busy, let source = NSWorkspace.shared.frontmostApplication {
          pressed = source
          log("按下 " + shortcut.title)
        }
      } else if let source = pressed {
        pressed = nil
        if source.isActive && !controls.busy { controls.startExcerpt(source) }
      }
      return noErr
    }, 2, &events, nil, nil)
  guard result == noErr else {
    status("快捷键监听失败", "⇄ !")
    return
  }
  status(ready)
  _ = NSWorkspace.shared.notificationCenter.addObserver(
    forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
  ) { _ in
    pressed = nil
    updateHotkey()
  }
  updateHotkey()
}
start()
app.run()
