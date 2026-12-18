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

private let logQueue = DispatchQueue(label: "Relay.log", qos: .utility)
private let logTimestamp = ISO8601DateFormatter()

func log(_ line: String) {
  let now = Date()
  logQueue.async {
    let entry = logTimestamp.string(from: now) + " " + line + "\n"
    let url = base.appendingPathComponent("relay.log")
    if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
      let size = attrs[.size] as? NSNumber, size.intValue > 2 * 1024 * 1024
    {
      try? FileManager.default.removeItem(at: url)
    }
    let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
    guard fd >= 0 else { return }
    defer { Darwin.close(fd) }
    entry.withCString { ptr in
      _ = Darwin.write(fd, ptr, strlen(ptr))
    }
  }
}

struct Fail: Error, LocalizedError, CustomStringConvertible {
  let description: String
  var errorDescription: String? { description }
  init(_ s: String) { description = s }
}
typealias JSON = [String: Any]
struct Skip: Error {}

let badge = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
let menu = NSMenu()
let labelRow = NSMenuItem(title: "", action: nil, keyEquivalent: "")
var statusHasError = false
func updateStatusBadge(unreadCount: Int) {
  guard !statusHasError else { return }
  if badge.button?.image != nil {
    badge.button?.title = unreadCount > 0 ? "•" : ""
  }
}
func status(_ line: String, _ symbol: String = "⇄") {
  statusHasError = symbol.contains("!")
  badge.button?.title = badge.button?.image == nil
    ? symbol
    : (statusHasError ? "!" : (groups.unread.isEmpty ? "" : "•"))
  badge.button?.toolTip = line
  labelRow.title = line
  labelRow.isHidden = !statusHasError
  log(line)
}

var keyBindings = ShortcutMap.load()
var editingKeys = false
let controls = AppControls()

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

final class AppControls: NSObject, NSApplicationDelegate {
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    openWorkspace()
    return false
  }

  func rebuildMenu() {
    menu.removeAllItems()
    menu.addItem(labelRow)
    menu.addItem(withTitle: "打开 Relay", action: #selector(openWorkspace), keyEquivalent: "").target = self
    let fresh = menu.addItem(withTitle: "新对话…", action: #selector(openIndependent), keyEquivalent: "")
    keyBindings[.newChat].apply(to: fresh)
    fresh.target = self
    menu.addItem(.separator())
    menu.addItem(withTitle: "快捷键设置…", action: #selector(setKeys), keyEquivalent: "").target = self
    menu.addItem(
      withTitle: "退出 Relay", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
  }

  @objc func setKeys() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
      guard NSApp.modalWindow == nil, groups.window?.attachedSheet == nil, !editingKeys else { return }
      editingKeys = true
      defer { editingKeys = false }
      KeySettings().run()
    }
  }

  @objc func openWorkspace() {
    if let modal = NSApp.modalWindow {
      app.activate(ignoringOtherApps: true)
      modal.makeKeyAndOrderFront(nil)
    } else {
      groups.present()
    }
  }

  @objc func openIndependent() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
      guard NSApp.modalWindow == nil, groups.window?.attachedSheet == nil,
        let config = chooseIndependent()
      else { return }
      groups.select(Room(independent: config))
      groups.present()
    }
  }
}

func prepareStorage() throws {
  try FileManager.default.createDirectory(
    at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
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
  application.addItem(withTitle: "快捷键设置…", action: #selector(AppControls.setKeys), keyEquivalent: ",").target = controls
  application.addItem(.separator())
  application.addItem(withTitle: "隐藏 Relay", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
  application.addItem(withTitle: "隐藏其他", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
    .keyEquivalentModifierMask = [.option, .command]
  application.addItem(withTitle: "全部显示", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
  application.addItem(.separator())
  application.addItem(withTitle: "退出 Relay", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

  let file = submenu("文件")
  let fresh = file.addItem(withTitle: "新对话…", action: #selector(AppControls.openIndependent), keyEquivalent: "")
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
  windows.addItem(withTitle: "打开 Relay", action: #selector(AppControls.openWorkspace), keyEquivalent: "").target = controls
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
  controls.rebuildMenu()
  badge.menu = menu
  app.delegate = controls
  installMainMenu()
  _ = NSWorkspace.shared.notificationCenter.addObserver(
    forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
  ) { _ in
    for room in groups.rooms.values where !room.followUps.isEmpty { room.armFollowUps() }
  }
  groups.load()
  DispatchQueue.main.async { groups.present() }
  status("Relay")
}
start()
app.run()
