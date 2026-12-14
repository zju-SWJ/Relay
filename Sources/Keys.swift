import Carbon
import Cocoa
import SwiftUI

struct Chord: Codable, Equatable {
  let key: UInt32
  let mods: UInt32
  let label: String
  init(_ key: Int, _ mods: Int, _ label: String) {
    self.key = UInt32(key)
    self.mods = UInt32(mods)
    self.label = label
  }
  static func == (l: Chord, r: Chord) -> Bool { l.key == r.key && l.mods == r.mods }
  var title: String {
    [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")].map { bit, symbol in
      mods & UInt32(bit) == 0 ? "" : symbol
    }.joined() + label
  }
  static func capture(_ event: NSEvent) -> Chord? {
    let flags = event.modifierFlags
    var mods = 0
    if flags.contains(.command) { mods |= cmdKey }
    if flags.contains(.control) { mods |= controlKey }
    if flags.contains(.option) { mods |= optionKey }
    guard mods != 0 else { return nil }
    if flags.contains(.shift) { mods |= shiftKey }
    let code = Int(event.keyCode)
    let special = [
      kVK_Space: "空格", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑",
      kVK_DownArrow: "↓",
    ]
    if let label = special[code] { return Chord(code, mods, label) }
    guard let label = event.characters(byApplyingModifiers: [])?.uppercased(),
      label.count == 1, let ch = label.first, ch.isASCII, !ch.isWhitespace, ch.asciiValue! < 127,
      ch.asciiValue! >= 33
    else { return nil }
    return Chord(code, mods, label)
  }
  func menuMatch(code: UInt32?, char: String, flags: Int) -> Bool {
    var bits = flags & 8 == 0 ? cmdKey : 0
    if flags & 4 != 0 { bits |= controlKey }
    if flags & 2 != 0 { bits |= optionKey }
    if flags & 1 != 0 { bits |= shiftKey }
    guard mods == UInt32(bits) else { return false }
    if let code, code != 0 || char.isEmpty { return key == code }
    return !char.isEmpty && char.uppercased() == label
  }
}
extension Chord {
  static let standard = Chord(kVK_ANSI_R, controlKey | optionKey, "R")
  static func load(_ defaults: UserDefaults = .standard) -> Chord {
    if let data = defaults.data(forKey: "excerptShortcut"),
      let value = try? JSONDecoder().decode(Chord.self, from: data)
    {
      return value
    }
    // Preserve a customized picker shortcut. Otherwise reuse the old primary shortcut.
    if let data = defaults.data(forKey: "shortcuts"),
      let old = try? JSONDecoder().decode([String: Chord].self, from: data)
    {
      if let history = old["history"],
        history != Chord(kVK_ANSI_R, controlKey | optionKey | shiftKey, "R")
      {
        return history
      }
      if let primary = old["latest"] { return primary }
    }
    return .standard
  }
  func save(_ defaults: UserDefaults = .standard) throws {
    defaults.set(try JSONEncoder().encode(self), forKey: "excerptShortcut")
  }
  func conflict(clients: [(String, String)] = [(codexID, "Codex"), (agID, "Antigravity")])
    -> String?
  {
    let c = self
    var symbols: Unmanaged<CFArray>?
    guard CopySymbolicHotKeys(&symbols) == noErr, let list = symbols?.takeRetainedValue() as? [JSON]
    else { return "暂时无法核对系统快捷键。" }

    if !clients.isEmpty, c == Chord(kVK_ANSI_L, cmdKey | optionKey, "L") { return "⌥⌘L 用于复制 Codex 对话链接。" }
    if list.contains(where: {
      ($0["kHISymbolicHotKeyEnabled"] as? Bool) == true
        && ($0["kHISymbolicHotKeyCode"] as? UInt32) == c.key
        && ($0["kHISymbolicHotKeyModifiers"] as? UInt32) == c.mods
    }) {
      return "\(c.title) 已用于 macOS 系统操作。"
    }
    var test: EventHotKeyRef?
    let err = RegisterEventHotKey(
      c.key, c.mods, EventHotKeyID(signature: 0x5254_4553, id: 17), GetApplicationEventTarget(),
      UInt32(kEventHotKeyExclusive), &test)
    guard err == noErr, let test else { return "无法注册 \(c.title)，可能已被其他应用占用。" }
    UnregisterEventHotKey(test)
    for (id, name) in clients {
      guard let client = NSRunningApplication.runningApplications(withBundleIdentifier: id).first,
        let bar = attr(AXUIElementCreateApplication(client.processIdentifier), "AXMenuBar")
      else { continue }
      var problem: String?
      _ = find(bar as! AX, 0) { item in
        guard role(item) == "AXMenuItem" else { return false }
        let flags = attr(item, "AXMenuItemCmdModifiers") as? Int ?? 0
        let code = attr(item, "AXMenuItemCmdVirtualKey") as? UInt32
        let char = str(item, "AXMenuItemCmdChar")
        guard c.menuMatch(code: code, char: char, flags: flags)
        else { return false }
        problem = "\(c.title) 已用于 \(name) 的「\(str(item,"AXTitle"))」。"
        return true
      }
      if let problem { return problem }
    }
    return nil
  }
}

enum RelayAction: String, CaseIterable, Identifiable {
  case newChat, search, sidebar, layout
  case previous, next, replyStart, latest
  case quote, sharing, preview, forward

  var id: Self { self }
  static let sections: [(String, [Self])] = [
    ("对话", [.newChat, .search, .sidebar, .layout]),
    ("阅读", [.previous, .next, .replyStart, .latest]),
    ("协作", [.quote, .sharing, .preview, .forward]),
  ]

  var title: String {
    switch self {
    case .newChat: "新建对话"
    case .search: "搜索"
    case .sidebar: "显示或隐藏侧边栏"
    case .layout: "切换左右和上下布局"
    case .previous: "上一问"
    case .next: "下一问"
    case .replyStart: "回到当前回答开头"
    case .latest: "回到最新消息"
    case .quote: "引用选中文字"
    case .sharing: "切换共享"
    case .preview: "共享预览"
    case .forward: "转发消息"
    }
  }

  var standard: Chord {
    switch self {
    case .newChat: Chord(kVK_ANSI_N, cmdKey, "N")
    case .search: Chord(kVK_ANSI_F, cmdKey, "F")
    case .sidebar: Chord(kVK_ANSI_S, controlKey | cmdKey, "S")
    case .layout: Chord(kVK_ANSI_L, shiftKey | cmdKey, "L")
    case .previous: Chord(kVK_ANSI_LeftBracket, cmdKey, "[")
    case .next: Chord(kVK_ANSI_RightBracket, cmdKey, "]")
    case .replyStart: Chord(kVK_ANSI_LeftBracket, shiftKey | cmdKey, "[")
    case .latest: Chord(kVK_ANSI_RightBracket, shiftKey | cmdKey, "]")
    case .quote: Chord(kVK_ANSI_R, shiftKey | cmdKey, "R")
    case .sharing: Chord(kVK_ANSI_G, controlKey | cmdKey, "G")
    case .preview: Chord(kVK_ANSI_P, shiftKey | cmdKey, "P")
    case .forward: .standard
    }
  }
}

extension Chord {
  func apply(to item: NSMenuItem) {
    let special = [kVK_Space: " ", kVK_LeftArrow: "\u{F702}", kVK_RightArrow: "\u{F703}",
      kVK_UpArrow: "\u{F700}", kVK_DownArrow: "\u{F701}"]
    item.keyEquivalent = special[Int(key)] ?? label.lowercased()
    var flags: NSEvent.ModifierFlags = []
    if mods & UInt32(cmdKey) != 0 { flags.insert(.command) }
    if mods & UInt32(shiftKey) != 0 { flags.insert(.shift) }
    if mods & UInt32(optionKey) != 0 { flags.insert(.option) }
    if mods & UInt32(controlKey) != 0 { flags.insert(.control) }
    item.keyEquivalentModifierMask = flags
  }

  var reserved: Bool {
    let editing = [kVK_ANSI_A, kVK_ANSI_C, kVK_ANSI_V, kVK_ANSI_X, kVK_ANSI_Z]
    let window = [kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_H, kVK_ANSI_M, kVK_ANSI_Comma]
    let arrows = [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow]
    if mods == cmdKey && (editing + window).contains(Int(key)) { return true }
    if mods == cmdKey | shiftKey && key == kVK_ANSI_Z { return true }
    if mods == cmdKey | optionKey && key == kVK_ANSI_H { return true }
    return arrows.contains(Int(key)) && [cmdKey, optionKey].contains(Int(mods) & ~shiftKey)
  }
}

struct ShortcutMap: Equatable {
  private var overrides: [String: Chord] = [:]

  subscript(action: RelayAction) -> Chord {
    get { overrides[action.rawValue] ?? action.standard }
    set { overrides[action.rawValue] = newValue == action.standard ? nil : newValue }
  }

  static func load(_ defaults: UserDefaults = .standard) -> Self {
    var result = Self()
    if let data = defaults.data(forKey: "workspaceShortcuts"),
      let saved = try? JSONDecoder().decode([String: Chord].self, from: data) {
      for action in RelayAction.allCases where action != .forward {
        if let chord = saved[action.rawValue] { result[action] = chord }
      }
    }
    result[.forward] = Chord.load(defaults)
    return result
  }

  func save(_ defaults: UserDefaults = .standard) throws {
    var local = overrides
    local[RelayAction.forward.rawValue] = nil
    let data = try JSONEncoder().encode(local)
    try self[.forward].save(defaults)
    defaults.set(data, forKey: "workspaceShortcuts")
  }

  func workspaceAction(for chord: Chord) -> RelayAction? {
    RelayAction.allCases.first { $0 != .forward && self[$0] == chord }
  }

  // Forwarding is registered only while a paired client is frontmost.
  func conflict(_ chord: Chord, for action: RelayAction) -> String? {
    if chord.reserved { return "\(chord.title) 是编辑或窗口快捷键，请换一个。" }
    if action != .forward, let other = workspaceAction(for: chord), other != action {
      return "\(chord.title) 已用于「\(other.title)」。"
    }
    return nil
  }
}

final class KeySettings: ObservableObject {
  @Published var draft = keyBindings
  @Published var recording: RelayAction?
  @Published var warning = ""
  private let window = RelayWindow(title: "快捷键设置")

  func record(_ action: RelayAction?) {
    warning = ""
    recording = action
  }

  func handle(_ event: NSEvent) -> NSEvent? {
    guard let action = recording else { return event }
    if Int(event.keyCode) == kVK_Escape {
      record(nil)
      return nil
    }
    guard let chord = Chord.capture(event) else {
      warning = "请按住 ⌃、⌥ 或 ⌘，再按字母、数字、符号或方向键。"
      return nil
    }
    if let problem = draft.conflict(chord, for: action) {
      warning = problem
      return nil
    }
    draft[action] = chord
    record(nil)
    return nil
  }

  func reset() {
    draft = ShortcutMap()
    record(nil)
  }

  func save() {
    guard recording == nil else { return }
    for action in RelayAction.allCases where draft[action] != keyBindings[action] {
      let chord = draft[action]
      if let problem = draft.conflict(chord, for: action)
        ?? (action == .forward ? chord.conflict() : chord.conflict(clients: [])) {
        warning = "「\(action.title)」\(problem)"
        return
      }
    }
    do { try draft.save() } catch {
      warning = "未能保存快捷键。"
      return
    }
    keyBindings = draft
    registeredOnce = false
    controls.rebuildMenu()
    installMainMenu()
    status(ready)
    NSApp.stopModal()
  }

  func run() {
    let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, window.isKeyWindow else { return event }
      return handle(event)
    }
    defer { if let monitor { NSEvent.removeMonitor(monitor) } }
    window.present(KeyPanel(settings: self))
  }
}

struct KeyPanel: View {
  @ObservedObject var settings: KeySettings

  private func row(_ action: RelayAction) -> some View {
    let active = settings.recording == action
    return HStack(spacing: 8) {
      Text(action.title)
      if action == .forward {
        Text("Codex / Antigravity").font(.caption).foregroundStyle(.secondary)
      }
      Spacer()
      Button { settings.record(active ? nil : action) } label: {
        Text(active ? "按下组合键…" : settings.draft[action].title)
          .frame(minWidth: 100)
      }.accessibilityLabel("录制" + action.title + "快捷键")
        .accessibilityValue(active ? "等待按键" : settings.draft[action].title)
    }.frame(height: 29)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          ForEach(RelayAction.sections, id: \.0) { title, actions in
            VStack(alignment: .leading, spacing: 0) {
              Text(title).font(.headline).foregroundStyle(.secondary).padding(.bottom, 4)
              ForEach(actions) { row($0) }
            }
          }
        }.padding(.horizontal, 22).padding(.vertical, 14)
      }.frame(height: min(486, (NSScreen.main?.visibleFrame.height ?? 720) - 158))
      Text(settings.warning.isEmpty
        ? (settings.recording == nil ? "点击右侧快捷键即可修改，保存后生效。" : "按下新的组合键，按 Esc 取消录制。")
        : settings.warning)
        .foregroundStyle(settings.warning.isEmpty ? Color.secondary : Color.red)
        .font(.callout).lineLimit(2).frame(height: 38, alignment: .topLeading)
        .padding(.horizontal, 22).help(settings.warning)
      Divider()
      HStack(spacing: 10) {
        Button("恢复默认", action: settings.reset).buttonStyle(.link)
          .disabled(settings.draft == ShortcutMap() && settings.recording == nil)
        Spacer()
        Button("取消") { NSApp.stopModal(withCode: .cancel) }.keyboardShortcut(.cancelAction)
        Button("保存", action: settings.save).buttonStyle(.borderedProminent)
          .keyboardShortcut(.defaultAction).disabled(settings.recording != nil)
      }.controlSize(.large).padding(.horizontal, 20).padding(.vertical, 14)
    }.frame(width: 460).fixedSize(horizontal: false, vertical: true)
      .background(Color(nsColor: .windowBackgroundColor))
  }
}
