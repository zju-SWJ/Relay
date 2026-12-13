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

    if c == Chord(kVK_ANSI_L, cmdKey | optionKey, "L") { return "⌥⌘L 用于复制 Codex 对话链接。" }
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

final class KeySettings: ObservableObject {
  @Published var draft = shortcut
  @Published var recording = false
  @Published var warning = ""
  private let window = RelayWindow(title: "设置快捷键")
  func record() {
    warning = ""
    recording = true
  }
  private func handle(_ e: NSEvent) -> NSEvent? {
    guard recording, window.isKeyWindow else { return e }
    if Int(e.keyCode) == kVK_Escape {
      recording = false
      warning = ""
      return nil
    }
    guard let chord = Chord.capture(e) else {
      warning = "请按住 ⌃、⌥ 或 ⌘，再按字母、数字或方向键。"
      return nil
    }
    draft = chord
    warning = ""
    recording = false
    return nil
  }
  func save() {
    guard !recording else { return }
    if let problem = draft.conflict() {
      warning = problem
      return
    }
    do { try draft.save() } catch {
      warning = "未能保存快捷键。"
      return
    }
    shortcut = draft
    registeredOnce = false
    controls.rebuildMenu()
    status(ready)
    NSApp.stopModal()
  }
  func run() {
    let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
      guard let self else { return e }
      return self.handle(e)
    }
    defer { if let monitor { NSEvent.removeMonitor(monitor) } }
    window.present(KeyPanel(settings: self))
  }
}
struct KeyPanel: View {
  @ObservedObject var settings: KeySettings
  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 10) {
        HStack {
          Text("转发消息").font(.headline)
          Spacer()
          Button(action: settings.record) {
            Text(settings.recording ? "按下组合键…" : settings.draft.title).frame(minWidth: 110)
          }.controlSize(.large).accessibilityLabel("录制转发快捷键")
        }
        Text(
          settings.warning.isEmpty
            ? (settings.recording ? "按 Esc 取消录制。" : "仅在 Codex 和 Antigravity 中生效。")
            : settings.warning
        )
        .foregroundStyle(settings.warning.isEmpty ? Color.secondary : Color.red)
        .font(.callout).lineLimit(2).frame(minHeight: 32, alignment: .topLeading).help(
          settings.warning)
      }.padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 10)
      Divider()
      HStack(spacing: 10) {
        Button("恢复默认") {
          settings.draft = .standard
          settings.warning = ""
          settings.recording = false
        }.buttonStyle(.link).disabled(settings.draft == .standard && !settings.recording)
        Spacer()
        Button("取消") { NSApp.stopModal(withCode: .cancel) }.keyboardShortcut(.cancelAction)
        Button("保存", action: settings.save).buttonStyle(.borderedProminent).keyboardShortcut(
          .defaultAction
        ).disabled(settings.recording)
      }.controlSize(.large).padding(.horizontal, 20).padding(.vertical, 14)
    }.frame(width: 420).fixedSize(horizontal: false, vertical: true)
  }
}
