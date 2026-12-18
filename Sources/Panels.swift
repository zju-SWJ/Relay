import AppKit
import SwiftUI

enum ReadingWindow: String {
  case discussion
  func initialSize(_ area: NSSize) -> NSSize {
    if area.width <= 1600 { return area }
    return NSSize(width: floor(area.width * 0.9), height: floor(area.height * 0.94))
  }
}

// Textual exposes the selection via copy: only. Never use stale clipboard
// contents as a quote, or overwrite a newer copy from another application.
func copiedSelection(on board: NSPasteboard, copy: () -> Bool) -> String? {
  let before = board.changeCount
  let saved = (board.pasteboardItems ?? []).map { old -> NSPasteboardItem in
    let item = NSPasteboardItem()
    for t in old.types { if let d = old.data(forType: t) { item.setData(d, forType: t) } }
    return item
  }
  guard board.changeCount == before, copy() else { return nil }
  let written = board.changeCount
  guard written == before + 1, board.types?.contains(.html) == true else { return nil }
  defer {
    if board.changeCount == written {
      board.clearContents()
      if !saved.isEmpty { board.writeObjects(saved) }
    }
  }
  let text = board.string(forType: .string)
  return board.changeCount == written ? text : nil
}

final class RelayWindow: NSWindow, NSWindowDelegate {
  init(title: String, resizable: Bool = false) {
    super.init(
      contentRect: .zero,
      styleMask: resizable ? [.titled, .closable, .resizable] : [.titled, .closable],
      backing: .buffered, defer: false)
    self.title = title
    isReleasedWhenClosed = false
    delegate = self
  }
  // On a laptop the first window can already fill the screen. AppKit has no
  // previous frame to restore until the user has zoomed from a smaller window.
  private var hasRestoreFrame = false
  override func zoom(_ sender: Any?) {
    if styleMask.contains(.fullSizeContentView), isZoomed, !hasRestoreFrame, let area = screen?.visibleFrame {
      let dx = max(0, min(area.width * 0.09, (area.width - minSize.width) / 2))
      let dy = max(0, min(area.height * 0.07, (area.height - minSize.height) / 2))
      setFrame(area.insetBy(dx: dx, dy: dy).integral, display: true)
      return
    }
    if !isZoomed { hasRestoreFrame = true }
    super.zoom(sender)
  }
  var commandHandler: ((RelayAction) -> Void)?
  var composingRoom: (() -> Room?)?
  // Textual 0.5 builds its own AppKit menu and consumes rightMouseDown.
  // Extend only that menu, preserving its selection hit testing and copy action.
  func selectionMenu(for event: NSEvent) -> NSMenu? {
    guard let room = composingRoom?(), let contentView,
      let view = contentView.hitTest(event.locationInWindow),
      String(reflecting: type(of: view)) == "Textual.NSTextInteractionView",
      let sourceID = ReplySource.find(in: contentView, at: event.locationInWindow),
      let menu = view.menu(for: event),
      menu.items.contains(where: { $0.action == #selector(NSText.copy(_:)) })
    else { return nil }
    guard makeFirstResponder(view) else { return nil }
    menu.addItem(.separator())
    let item = menu.addItem(withTitle: "引用", action: #selector(quoteAnswer(_:)), keyEquivalent: "")
    item.target = self
    keyBindings[.quote].apply(to: item)
    item.representedObject = (room.id, sourceID)
    return menu
  }

  @objc private func quoteAnswer(_ item: NSMenuItem) {
    guard let room = composingRoom?(), let (id, sourceID) = item.representedObject as? (UUID, UUID),
      room.id == id else { return }
    quoteSelection(in: room, sourceID: sourceID)
  }

  private func quoteSelection(in room: Room, sourceID: UUID? = nil) {
    guard let view = firstResponder as? NSView, let contentView,
      String(reflecting: type(of: view)) == "Textual.NSTextInteractionView",
      view.isDescendant(of: contentView) else { return }
    let center = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
    guard let source = sourceID ?? ReplySource.find(in: contentView, at: center) else { return }
    if let text = copiedSelection(on: .general, copy: {
      NSApp.sendAction(#selector(NSText.copy(_:)), to: view, from: self)
    }) {
      room.quoteSelection(text, from: source)
    }
  }

  private func handleShortcut(_ event: NSEvent) -> Bool {
    guard event.type == .keyDown, let commandHandler, attachedSheet == nil, !editingKeys,
      (firstResponder as? NSTextView)?.hasMarkedText() != true,
      let action = keyBindings.workspaceAction(for: event)
    else { return false }
    if event.isARepeat && action != .previous && action != .next { return true }
    if action == .quote {
      if let room = composingRoom?() { quoteSelection(in: room) }
    } else {
      commandHandler(action)
    }
    return true
  }

  override func sendEvent(_ event: NSEvent) {
    // Control or Option shortcuts can arrive as keyDown without a menu equivalent.
    if event.type == .keyDown, handleShortcut(event) { return }
    if event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)),
      let menu = selectionMenu(for: event), let view = firstResponder as? NSView {
      NSMenu.popUpContextMenu(menu, with: event, for: view)
      return
    }
    if event.type == .keyDown, let editor = firstResponder as? NSTextView, !editor.hasMarkedText(),
      let room = composingRoom?(), room.composing
    {
      let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
      // A vertical SwiftUI TextField otherwise submits on Shift-Return too.
      if modifiers == .shift, event.keyCode == 36 || event.keyCode == 76 {
        editor.insertText("\n", replacementRange: editor.selectedRange())
        return
      }
      if modifiers.isEmpty, room.mentionKey(event.keyCode) { return }
    }
    super.sendEvent(event)
  }
  var becameKey: (() -> Void)?
  var customTrafficLights = false
  var hideAfterExitingFullScreen = false
  private static let trafficLights: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
  private static let editorActions: [String: Selector] = [
    "v": #selector(NSText.paste(_:)),
    "a": #selector(NSText.selectAll(_:)),
    "c": #selector(NSText.copy(_:)),
    "x": #selector(NSText.cut(_:)),
    "z": Selector(("undo:")),
  ]

  func alignTrafficLights() {
    guard customTrafficLights, !styleMask.contains(.fullScreen) else { return }
    let originX: CGFloat = 18
    let step: CGFloat = 23
    for (i, kind) in Self.trafficLights.enumerated() {
      guard let button = standardWindowButton(kind), let container = button.superview else { continue }
      let target = NSPoint(x: originX + CGFloat(i) * step, y: max(0, container.bounds.height - 18 - button.frame.height))
      if button.frame.origin != target { button.setFrameOrigin(target) }
    }
  }
  override func layoutIfNeeded() {
    super.layoutIfNeeded()
    alignTrafficLights()
  }
  func windowDidResize(_ notification: Notification) { alignTrafficLights() }
  func windowDidEndLiveResize(_ notification: Notification) { alignTrafficLights() }
  func windowDidExitFullScreen(_ notification: Notification) {
    alignTrafficLights()
    if hideAfterExitingFullScreen {
      hideAfterExitingFullScreen = false
      orderOut(nil)
    }
  }
  func windowDidResignKey(_ notification: Notification) { alignTrafficLights() }
  func windowDidBecomeKey(_ notification: Notification) {
    alignTrafficLights()
    becameKey?()
  }
  func fitForReading(_ kind: ReadingWindow) {
    guard
      let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
        ?? NSScreen.main
    else {
      center()
      return
    }
    let area = screen.visibleFrame
    let name = "Relay-\(kind.rawValue)-\(Int(screen.frame.width))x\(Int(screen.frame.height))"
    func place(_ size: NSSize) {
      setFrame(
        NSRect(
          x: area.midX - size.width / 2, y: area.midY - size.height / 2,
          width: size.width, height: size.height
        ).integral, display: false)
    }
    place(kind.initialSize(area.size))
    setFrameAutosaveName(name)
    if !area.contains(frame) {
      place(NSSize(width: min(area.width, frame.width), height: min(area.height, frame.height)))
    }
  }
  func present<Content: View>(_ content: Content, fitContent: Bool = false) {
    let host = NSHostingView(rootView: content)
    host.sizingOptions = fitContent ? [.minSize, .maxSize] : [.minSize]
    contentView = host
    setContentSize(host.fittingSize)
    center()
    app.activate(ignoringOtherApps: true)
    defer {
      orderOut(nil)
      contentView = nil
    }
    NSApp.runModal(for: self)
  }
  var onClose: (() -> Bool)?
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if let onClose { return onClose() }
    NSApp.stopModal(withCode: .cancel)
    return false
  }
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if handleShortcut(event) { return true }
    let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
    let key = event.charactersIgnoringModifiers?.lowercased()
    if commandHandler != nil, mods == [.command] {
      if key == "w" { performClose(nil); return true }
      if key == "v", let room = composingRoom?(), room.composing,
        room.pasteAttachments(.general) { return true }
    }
    if firstResponder is NSTextView, mods == [.command], let key,
      let action = Self.editorActions[key]
    {
      return NSApp.sendAction(action, to: nil, from: self)
    }
    return super.performKeyEquivalent(with: event)
  }
}
