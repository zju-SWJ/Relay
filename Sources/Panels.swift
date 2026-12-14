import AppKit
import SwiftUI

enum ReadingWindow: String {
  case discussion, independent, picker
  func initialSize(_ area: NSSize) -> NSSize {
    switch self {
    case .discussion, .independent:
      if area.width <= 1600 { return area }
      return NSSize(width: floor(area.width * 0.9), height: floor(area.height * 0.94))
    case .picker:
      return NSSize(
        width: min(area.width, max(800, min(1220, floor(area.width * 0.72)))),
        height: floor(area.height * 0.91))
    }
  }
}

// Textual exposes the selection via copy: only. Never use stale clipboard
// contents as a quote, or overwrite a newer copy from another application.
func copiedSelection(on board: NSPasteboard, copy: () -> Bool) -> String? {
  let before = board.changeCount
  let saved = clipboardSnapshot(board)
  guard board.changeCount == before, copy() else { return nil }
  let written = board.changeCount
  guard written == before + 1, board.types?.contains(.html) == true else { return nil }
  defer { restoreClipboard(board, saved, written) }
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
      let chord = Chord.capture(event), let action = keyBindings.workspaceAction(for: chord)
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
  func windowDidBecomeKey(_ notification: Notification) { becameKey?() }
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
    let size = kind.initialSize(area.size)
    setFrame(
      NSRect(
        x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width,
        height: size.height
      ).integral, display: false)
    setFrameAutosaveName(name)
    if !area.contains(frame) {
      let w = min(area.width, frame.width)
      let h = min(area.height, frame.height)
      setFrame(
        NSRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h).integral,
        display: false)
    }
  }
  func present<Content: View>(_ content: Content, reading: ReadingWindow? = nil, fitContent: Bool = false) {
    let host = NSHostingView(rootView: content)
    host.sizingOptions = fitContent ? [.minSize, .maxSize] : [.minSize]
    contentView = host
    if let reading {
      fitForReading(reading)
    } else {
      setContentSize(host.fittingSize)
      center()
    }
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
    if commandHandler != nil, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command] {
      if event.charactersIgnoringModifiers == "w" { performClose(nil); return true }
      if event.charactersIgnoringModifiers == "v", let room = composingRoom?(), room.composing,
        room.pasteAttachments(.general) { return true }
    }
    if firstResponder is NSTextView,
      event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command],
      let key = event.charactersIgnoringModifiers,
      let action = ["v": "paste:", "a": "selectAll:", "c": "copy:", "x": "cut:", "z": "undo:"][key]
    {
      return NSApp.sendAction(NSSelectorFromString(action), to: nil, from: self)
    }
    return super.performKeyEquivalent(with: event)
  }
}

enum PairEdit {
  case save(String)
  case remove
}
struct PairPanel: View {
  let pair: Pair
  let conflicts: [Pair]?
  let finish: (PairEdit?) -> Void
  @State var name: String
  private var replacing: Bool { !(conflicts?.isEmpty ?? true) }
  private func chat(_ model: String, title: String, id: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      Text(model).fontWeight(.medium).frame(width: 68, alignment: .leading)
      Text(title.isEmpty ? "未命名对话" : title).lineLimit(2).fixedSize(
        horizontal: false, vertical: true
      ).frame(maxWidth: .infinity, alignment: .leading)
      Text(String(id.suffix(6))).font(.system(size: 11, design: .monospaced)).foregroundStyle(
        .tertiary
      ).fixedSize()
    }.help(title + " · " + id)
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 16) {
        HStack(spacing: 12) {
          Text("配对名称").frame(width: 68, alignment: .leading)
          TextField("默认用对话标题", text: $name).textFieldStyle(.roundedBorder).controlSize(.large)
            .accessibilityLabel("配对名称")
        }
        Divider()
        chat("GPT", title: pair.codexName, id: pair.thread)
        chat("Gemini", title: pair.agName, id: pair.conversation)
        if let conflicts {
          if replacing {
            VStack(alignment: .leading, spacing: 6) {
              Label("替换后将解除以下配对", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
              ForEach(conflicts.indices, id: \.self) { i in
                let old = conflicts[i]
                Text(
                  (old.nickname.map { $0 + " · " } ?? "")
                    + old.describe(old.codexName, old.thread, length: 18) + " ⇄ "
                    + old.describe(old.agName, old.conversation, length: 18)
                ).lineLimit(3).help(old.details)
              }
            }.font(.callout)
          } else {
            Text("配对只关联这两个对话，不会发送消息。").foregroundStyle(.secondary).font(.callout)
          }
        } else {
          HStack(spacing: 12) {
            Text("上次使用").frame(width: 68, alignment: .leading)
            Text(pair.usage)
          }.font(.callout).foregroundStyle(.secondary)
        }
      }.padding(20)
      Divider()
      HStack(spacing: 10) {
        if conflicts == nil {
          Button("解除配对…") { finish(.remove) }.buttonStyle(.link).foregroundStyle(.secondary)
        }
        Spacer()
        Button("取消") { finish(nil) }.keyboardShortcut(.cancelAction)
        Button(conflicts == nil ? "保存" : (replacing ? "替换配对" : "配对")) { finish(.save(name)) }
          .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
      }.controlSize(.large).padding(.horizontal, 20).padding(.vertical, 14)
    }.frame(width: 520).fixedSize(horizontal: false, vertical: true)
  }
}
func editPairWindow(_ pair: Pair, conflicts: [Pair]?) -> PairEdit? {
  var result: PairEdit?
  let window = RelayWindow(title: conflicts == nil ? "管理配对" : "配对当前对话")
  let panel = PairPanel(
    pair: pair, conflicts: conflicts,
    finish: { action in
      result = action
      NSApp.stopModal()
    }, name: pair.nickname ?? "")
  window.present(panel)
  return result
}
