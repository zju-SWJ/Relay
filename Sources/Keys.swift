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
  static func modifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
    var mods = 0
    if flags.contains(.command) { mods |= cmdKey }
    if flags.contains(.control) { mods |= controlKey }
    if flags.contains(.option) { mods |= optionKey }
    if mods != 0 && flags.contains(.shift) { mods |= shiftKey }
    return UInt32(mods)
  }
  static func capture(_ event: NSEvent) -> Chord? {
    let mods = Int(modifiers(from: event.modifierFlags))
    guard mods != 0 else { return nil }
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
  func conflict() -> String? {
    let c = self
    var symbols: Unmanaged<CFArray>?
    guard CopySymbolicHotKeys(&symbols) == noErr, let list = symbols?.takeRetainedValue() as? [JSON]
    else { return "暂时无法核对系统快捷键。" }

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
    return nil
  }
}

enum RelayAction: String, CaseIterable, Identifiable {
  case newChat, search, sidebar
  case previous, next, replyStart, latest
  case quote, sharing, preview

  var id: Self { self }
  static let sections: [(String, [Self])] = [
    ("对话", [.newChat, .search, .sidebar]),
    ("阅读", [.previous, .next, .replyStart, .latest]),
    ("协作", [.quote, .sharing, .preview]),
  ]

  var title: String {
    switch self {
    case .newChat: "新建对话"
    case .search: "搜索"
    case .sidebar: "显示或隐藏侧边栏"
    case .previous: "上一问"
    case .next: "下一问"
    case .replyStart: "回到当前回答开头"
    case .latest: "回到最新消息"
    case .quote: "引用选中文字"
    case .sharing: "切换共享"
    case .preview: "共享预览"
    }
  }

  var standard: Chord {
    switch self {
    case .newChat: Chord(kVK_ANSI_N, cmdKey, "N")
    case .search: Chord(kVK_ANSI_F, cmdKey, "F")
    case .sidebar: Chord(kVK_ANSI_S, controlKey | cmdKey, "S")
    case .previous: Chord(kVK_ANSI_LeftBracket, cmdKey, "[")
    case .next: Chord(kVK_ANSI_RightBracket, cmdKey, "]")
    case .replyStart: Chord(kVK_ANSI_LeftBracket, shiftKey | cmdKey, "[")
    case .latest: Chord(kVK_ANSI_RightBracket, shiftKey | cmdKey, "]")
    case .quote: Chord(kVK_ANSI_R, shiftKey | cmdKey, "R")
    case .sharing: Chord(kVK_ANSI_G, controlKey | cmdKey, "G")
    case .preview: Chord(kVK_ANSI_P, shiftKey | cmdKey, "P")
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
      for action in RelayAction.allCases {
        if let chord = saved[action.rawValue] { result[action] = chord }
      }
    }
    return result
  }

  func save(_ defaults: UserDefaults = .standard) throws {
    let data = try JSONEncoder().encode(overrides)
    defaults.set(data, forKey: "workspaceShortcuts")
  }

  func workspaceAction(for chord: Chord) -> RelayAction? {
    RelayAction.allCases.first { self[$0] == chord }
  }

  func workspaceAction(for event: NSEvent) -> RelayAction? {
    let mods = Chord.modifiers(from: event.modifierFlags)
    guard mods != 0 else { return nil }
    let code = UInt32(event.keyCode)
    return RelayAction.allCases.first {
      let binding = self[$0]
      return binding.key == code && binding.mods == mods
    }
  }

  func conflict(_ chord: Chord, for action: RelayAction) -> String? {
    if chord.reserved { return "\(chord.title) 是编辑或窗口快捷键，请换一个。" }
    if let other = workspaceAction(for: chord), other != action {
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
      if let problem = draft.conflict(chord, for: action) {
        warning = "「\(action.title)」\(problem)"
        return
      }
    }
    do { try draft.save() } catch {
      warning = "未能保存快捷键。"
      return
    }
    keyBindings = draft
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
      }.frame(height: min(424, (NSScreen.main?.visibleFrame.height ?? 720) - 158))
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
