import AppKit
import SwiftUI

extension Notification.Name { static let relayFind = Notification.Name("RelayFind") }

// Only cover the title and empty space. Leave window buttons, menus and the editor to AppKit.
struct TitleDragArea: NSViewRepresentable {
  final class Surface: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
      guard let window, !window.styleMask.contains(.fullScreen) else { return }
      if event.clickCount == 2 { window.performZoom(nil) }
      else if event.clickCount == 1 { window.performDrag(with: event) }
    }
  }
  func makeNSView(context: Context) -> Surface { Surface() }
  func updateNSView(_ nsView: Surface, context: Context) {}
}

extension GroupHistory {
  func workspaceView() -> NSHostingView<Workspace> {
    let host = NSHostingView(rootView: Workspace(history: self))
    // An empty option set resets the window minimum to zero after first layout.
    host.sizingOptions = [.minSize]
    return host
  }

  func present() {
    if window == nil {
      let panel = RelayWindow(title: "Relay", resizable: true)
      window = panel
      panel.styleMask.formUnion([.miniaturizable, .fullSizeContentView])
      panel.titleVisibility = .hidden
      panel.titlebarAppearsTransparent = true
      panel.backgroundColor = .textBackgroundColor
      panel.collectionBehavior.insert(.fullScreenPrimary)
      panel.contentView = workspaceView()
      panel.fitForReading(.discussion)
      panel.commandHandler = { [weak panel, weak self] key in
        switch key {
        case "v":
          guard let room = self?.active, room.composing else { return false }
          return room.pasteAttachments(.general)
        case "[", "]":
          guard let room = self?.active, self?.loading == nil,
            (panel?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
          room.questionStep = key == "[" ? -1 : 1
        case "f": NotificationCenter.default.post(name: .relayFind, object: nil)
        case "w": panel?.performClose(nil)
        case "n": controls.openIndependent()
        default: return false
        }
        return true
      }
      panel.composingRoom = { [weak self] in self?.active }
      panel.onClose = { [weak self] in
        guard let self else { return true }
        if let active { save(active) }
        window?.orderOut(nil)
        return false
      }
    }
    app.activate(ignoringOtherApps: true)
    if window?.isMiniaturized == true { window?.deminiaturize(nil) }
    window?.makeKeyAndOrderFront(nil)
  }

  func editTitle(_ entry: Entry) {
    let alert = NSAlert()
    alert.messageText = "重命名对话"
    let field = NSTextField(string: entry.title)
    field.frame = NSRect(x: 0, y: 0, width: 300, height: 26)
    field.placeholderString = "留空恢复默认标题"
    alert.accessoryView = field
    alert.window.initialFirstResponder = field
    alert.addButton(withTitle: "保存")
    alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    if let room = rooms[entry.id] {
      rename(room, to: field.stringValue)
      return
    }
    do {
      let room = try io.sync { try storage.read(entry.id) }.restored()
      rename(room, to: field.stringValue)
    } catch { ask("无法重命名", error.localizedDescription) }
  }
}

private struct RoomActivity: View {
  let room: Room
  var body: some View {
    if !room.pending.isEmpty {
      if room.waitingForChoice != nil {
        Image(systemName: "questionmark.bubble.fill").foregroundStyle(.orange).help("等你选择")
      } else if room.pending.values.allSatisfy({ $0.paused != nil }) {
        Image(systemName: "pause.circle").foregroundStyle(.secondary).help("已暂停")
      } else {
        Circle().fill(Color.accentColor).frame(width: 7, height: 7)
          .accessibilityLabel("正在回复").help("正在回复")
      }
    } else if let next = room.followUps.min(by: { $0.due < $1.due }) {
      Image(systemName: "alarm").foregroundStyle(.secondary)
        .help(next.model.rawValue + " · " + next.due.formatted(date: .abbreviated, time: .shortened))
    }
  }
}

private struct ChatRow<Actions: View>: View {
  let title: String
  var folder: String? = nil
  var hasUpdate = false
  let selected: Bool
  let room: Room?
  let open: () -> Void
  @ViewBuilder let actions: () -> Actions
  @State private var hovering = false
  var body: some View {
    HStack(spacing: 4) {
      Button(action: open) {
        HStack(spacing: 8) {
          VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: title).font(.system(size: 14, weight: selected ? .medium : .regular))
              .lineLimit(1)
            if let folder {
              HStack(spacing: 5) {
                Image(systemName: "folder").font(.system(size: 11))
                Text(verbatim: folder).lineLimit(1).truncationMode(.middle)
              }.font(.system(size: 12)).foregroundStyle(.secondary)
            }
          }.frame(maxWidth: .infinity, alignment: .leading)
          if hasUpdate {
            Image(systemName: "text.badge.plus").foregroundStyle(Color.accentColor).help("有新补充")
          } else if let room { RoomActivity(room: room) }
        }.padding(.leading, 11).frame(height: folder == nil ? 36 : 53).contentShape(Rectangle())
      }.buttonStyle(.plain).help(title).accessibilityAddTraits(selected ? .isSelected : [])
      if hovering {
        Menu(
          content: actions, label: { Image(systemName: "ellipsis").frame(width: 23, height: 26) }
        )
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("更多操作")
      }
    }.padding(.trailing, 10)
      .background(
        Color.primary.opacity(selected ? 0.055 : hovering ? 0.03 : 0),
        in: RoundedRectangle(cornerRadius: 9)
      )
      .onHover { hovering = $0 }
      .contextMenu(menuItems: actions)
  }
}

struct Workspace: View {
  @ObservedObject var history: GroupHistory
  @State private var query = ""
  @State private var hits = [MessageMatch]()
  @State private var currentOnly = false
  @State private var searched: SearchKey?
  @State private var hitLimit = 50
  private struct SearchKey: Equatable {
    let text: String
    let limit: Int
    let entries: Int
    let roomID: UUID?
  }
  @AppStorage("stackReplies") private var stackReplies = false
  @State private var hidden = false
  @State private var drawer = false
  @State private var editingModels: Room?
  @State private var resizeWidth: CGFloat?
  @Environment(\.colorScheme) private var scheme
  @State private var collapsed = Set<String>()
  @FocusState private var searching: Bool
  private var key: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var recent: [GroupHistory.Entry] {
    let filtered = history.entries.values.filter {
      key.isEmpty || $0.title.localizedCaseInsensitiveContains(key)
        || $0.folders.contains { $0.lastPathComponent.localizedCaseInsensitiveContains(key) }
    }
    return filtered.sorted { $0.date > $1.date }
  }
  private var pairs: [Pair] {
    history.pairs.filter {
      key.isEmpty
        || [$0.displayName, $0.codexName, $0.agName].contains {
          $0.localizedCaseInsensitiveContains(key)
        }
    }
  }
  private func open(_ action: () -> Void) {
    searching = false
    drawer = false
    action()
  }
  private func toggle(_ narrow: Bool) -> some View {
    Button {
      if narrow { drawer.toggle() } else { hidden.toggle() }
    } label: {
      Image(systemName: "sidebar.left").font(.system(size: 16))
        .foregroundStyle(.secondary).frame(width: 30, height: 30).contentShape(Rectangle())
    }.buttonStyle(.plain).help("切换侧边栏").accessibilityLabel("切换侧边栏")
      .keyboardShortcut("s", modifiers: [.command, .control])
  }
  @ViewBuilder private func actions(_ entry: GroupHistory.Entry) -> some View {
    Button("重命名…") { history.editTitle(entry) }
    Divider()
    Button("删除对话…", role: .destructive) {
      if ask("删除这条对话？", entry.title + "\n将停止这场群聊的任务并删除本机记录。两端的会话仍会保留。", confirm: "删除") {
        history.forget(entry.id)
      }
    }
  }
  @ViewBuilder private func actions(_ pair: Pair) -> some View {
    Button("管理配对…") { controls.performAction { try controls.editPair(pair) } }
    if let room = history.room(for: pair) {
      Button("清空临时对话…", role: .destructive) {
        if ask("清空这段对话？", "两端的原记录和配对会保留。", confirm: "清空") {
          history.clear(room)
        }
      }.disabled(!room.pending.isEmpty || room.sending)
    }
  }
  private func section<Rows: View>(_ title: String, @ViewBuilder rows: () -> Rows)
    -> some View
  {
    let folded = collapsed.contains(title)
    return VStack(spacing: 2) {
      Button {
        if folded { collapsed.remove(title) } else { collapsed.insert(title) }
      } label: {
        HStack(spacing: 9) {
          Text(verbatim: title).lineLimit(1).fontWeight(.medium)
          Spacer()
          Image(systemName: folded ? "chevron.right" : "chevron.down")
            .font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
        }.font(.system(size: 13)).foregroundStyle(.secondary)
          .frame(height: 31).padding(.horizontal, 9).contentShape(Rectangle())
      }.buttonStyle(.plain)
      if !folded { rows() }
    }
  }
  private var list: some View {
    let scoped = currentOnly && !key.isEmpty && history.active != nil
    let request = SearchKey(text: key, limit: hitLimit, entries: scoped ? 0 : history.entries.count,
      roomID: scoped ? history.active?.id : nil)
    let matches = scoped ? [] : recent
    let matched = scoped ? [] : pairs
    let names = Dictionary(
      uniqueKeysWithValues: PairStore.labels(history.pairs).map { ($0.pair.thread, $0.title) })
    return ScrollViewReader { reader in
      ScrollView {
        LazyVStack(spacing: 16) {
          if !matches.isEmpty {
            section("最近对话") {
              ForEach(matches) { entry in
                ChatRow(
                  title: entry.title, folder: entry.folderLabel, hasUpdate: entry.hasUpdate,
                  selected: history.active?.id == entry.id, room: history.rooms[entry.id]
                ) {
                  open { history.open(entry.id) }
                } actions: {
                  actions(entry)
                }.id(entry.id)
              }
            }
          }
          if !matched.isEmpty {
            section("已配对") {
              ForEach(matched, id: \.thread) { pair in
                let current = history.room(for: pair)
                ChatRow(
                  title: names[pair.thread] ?? pair.displayName,
                  selected: history.active?.pair?.sameChats(pair) == true, room: current
                ) {
                  open { showRoom(pair, lines: []) }
                } actions: {
                  actions(pair)
                }.id(pair.thread)
              }
            }
          }
          if !key.isEmpty && (searched?.text != key || searched?.roomID != request.roomID) {
            Text("正在搜索消息…").foregroundStyle(.secondary)
          } else if !key.isEmpty && !hits.isEmpty {
            section("消息") {
              ForEach(hits.prefix(hitLimit)) { hit in
                Button {
                  query = ""
                  open { history.open(hit.roomID, at: hit.id) }
                } label: {
                  VStack(alignment: .leading, spacing: 4) {
                    if !scoped { Text(verbatim: hit.title).lineLimit(1).fontWeight(.medium) }
                    Text(verbatim: hit.snippet).lineLimit(2).font(.callout).foregroundStyle(.secondary)
                  }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 11).padding(.vertical, 7).contentShape(Rectangle())
                }.buttonStyle(.plain)
              }
              if hits.count > hitLimit {
                Button("显示更多结果") { hitLimit += 50 }.buttonStyle(.link)
              }
            }
          } else if matches.isEmpty && matched.isEmpty {
            Text(key.isEmpty ? "还没有对话" : "没有匹配结果").foregroundStyle(.secondary).padding(.top, 20)
          }
        }.padding(.horizontal, 12).padding(.vertical, 12)
      }
      .onChange(of: key) { hitLimit = 50 }
      .onChange(of: currentOnly) { hitLimit = 50 }
      .task(id: request) {
        let term = request.text
        guard !term.isEmpty else { hits = []; searched = nil; return }
        do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
        let result = await history.messageSearch(currentOnly: scoped).matches(term, limit: request.limit + 1)
        guard !Task.isCancelled, term == key else { return }
        hits = result
        searched = request
      }
      .onChange(of: history.active?.id) { _, id in
        guard let id else { return }
        if let pair = history.active?.pair {
          collapsed.remove("已配对")
          reader.scrollTo(pair.thread)
        } else {
          collapsed.remove("最近对话")
          reader.scrollTo(id)
        }
      }
    }
  }
  private func sidebar(_ narrow: Bool) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        Text("Relay").font(.system(size: 16, weight: .semibold))
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
          .overlay { TitleDragArea() }
        toggle(narrow)
      }.padding(.leading, 92).padding(.trailing, 14).frame(height: 50)
      Button {
        open { controls.openIndependent() }
      } label: {
        Label("新对话", systemImage: "square.and.pencil").font(.system(size: 15, weight: .medium))
          .frame(maxWidth: .infinity, alignment: .leading).frame(height: 37).contentShape(
            Rectangle())
      }.buttonStyle(.plain).keyboardShortcut("n").padding(.horizontal, 21)
      HStack(spacing: 7) {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
        TextField("搜索对话、消息或文件夹", text: $query).textFieldStyle(.plain).focused($searching)
        if !query.isEmpty {
          Button {
            query = ""
          } label: {
            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
          }
          .buttonStyle(.plain).accessibilityLabel("清空搜索")
        }
      }.padding(.horizontal, 9).frame(height: 32)
        .background(Color.primary.opacity(0.033), in: RoundedRectangle(cornerRadius: 9))
        .padding(.horizontal, 14).padding(.top, 5).padding(.bottom, 8)
      if history.active != nil && (searching || !key.isEmpty) {
        Picker("搜索范围", selection: $currentOnly) {
          Text("全部对话").tag(false)
          Text("当前对话").tag(true)
        }.pickerStyle(.segmented).labelsHidden().padding(.horizontal, 14)
      }
      list
      Button {
        controls.setKeys()
      } label: {
        Label("快捷键设置", systemImage: "keyboard")
          .frame(maxWidth: .infinity, alignment: .leading).frame(height: 52).contentShape(
            Rectangle())
      }.buttonStyle(.plain).foregroundStyle(.secondary).padding(.horizontal, 21)
    }.frame(width: 260)
      .background(scheme == .dark ? Color(white: 0.115) : Color(white: 0.978))
      .onChange(of: query) { _, value in
        if value.isEmpty { currentOnly = false } else { collapsed.removeAll() }
      }
      .onChange(of: searching) { _, value in
        if value { history.active?.suggestion = nil }
      }
  }
  private var layoutButton: some View {
    let action = stackReplies ? "左右并排显示回答" : "上下排列回答"
    return Button {
      stackReplies.toggle()
    } label: {
      Image(systemName: stackReplies ? "rectangle.split.2x1" : "rectangle.split.1x2")
        .font(.system(size: 16)).foregroundStyle(.secondary)
        .frame(width: 30, height: 30).contentShape(Rectangle())
    }.buttonStyle(.plain).help(action).accessibilityLabel(action)
  }
  private func header(_ narrow: Bool, sidebarVisible: Bool, canSplit: Bool) -> some View {
    HStack(spacing: 12) {
      if !sidebarVisible { toggle(narrow) }
      if let room = history.active, let entry = history.entries[room.id] {
        HStack(spacing: 10) {
          Text(verbatim: entry.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
          Label(entry.folderLabel, systemImage: "folder").font(.system(size: 12))
            .foregroundStyle(.secondary).lineLimit(1)
            .help(entry.folders.map(\.path).joined(separator: "\n"))
          Spacer(minLength: 2)
        }.frame(maxHeight: .infinity).overlay { TitleDragArea() }
        if canSplit { layoutButton }
        Menu {
          Button("模型与思考强度…") { editingModels = room }
          actions(entry)
        } label: {
          Image(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("对话选项")
      } else if let selected = history.active?.pair,
        let pair = history.pairs.first(where: { $0.sameChats(selected) })
      {
        Label(pair.displayName, systemImage: "link").font(.system(size: 14, weight: .semibold))
          .lineLimit(1).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
          .overlay { TitleDragArea() }
        if canSplit { layoutButton }
        Menu {
          actions(pair)
        } label: {
          Image(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("配对选项")
      } else {
        TitleDragArea()
      }
      if !sidebarVisible {
        Button {
          controls.openIndependent()
        } label: {
          Image(systemName: "square.and.pencil")
        }
        .buttonStyle(.plain).keyboardShortcut("n").help("新对话").accessibilityLabel("新对话")
      }
    }.padding(.leading, sidebarVisible ? 27 : 88).padding(.trailing, 24).frame(height: 50)
  }
  private var welcome: some View {
    VStack(spacing: 18) {
      HStack(spacing: 14) {
        Face(model: .gpt, size: 32)
        Face(model: .gemini, size: 33)
      }
      Text("和 GPT、Gemini 一起聊").font(.system(size: 23, weight: .semibold))
      Button("新对话") { controls.openIndependent() }.controlSize(.large).buttonStyle(
        .borderedProminent)
    }.frame(maxWidth: .infinity, maxHeight: .infinity)
  }
  var body: some View {
    GeometryReader { geo in
      let narrow = geo.size.width < 830
      let visible = !narrow && !hidden
      HStack(spacing: 0) {
        if visible {
          sidebar(false)
          Color.primary.opacity(0.065).frame(width: 1)
        }
        GeometryReader { detail in
          let canSplit = (resizeWidth ?? detail.size.width) >= 1040
          VStack(spacing: 0) {
            header(narrow, sidebarVisible: visible, canSplit: canSplit)
            if history.loading != nil {
              ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let active = history.active {
              RoomView(room: active, sideBySide: canSplit && !stackReplies, resizing: resizeWidth != nil).id(active.id)
            } else {
              welcome
            }
          }.background(Color(nsColor: .textBackgroundColor))
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willStartLiveResizeNotification)) { event in
              if event.object as? NSWindow === history.window { resizeWidth = detail.size.width }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndLiveResizeNotification)) { event in
              if event.object as? NSWindow === history.window { resizeWidth = nil }
            }
        }
      }
      .overlay(alignment: .leading) {
        if narrow && drawer {
          Color.black.opacity(0.14).onTapGesture { drawer = false }
          sidebar(true).background(Color(nsColor: .windowBackgroundColor))
        }
      }
      .onChange(of: narrow) { _, _ in drawer = false }
      .onChange(of: history.active?.id) { _, id in
        if let id, let entry = history.entries[id], !recent.contains(entry) { query = "" }
        if let pair = history.active?.pair, !pairs.contains(where: { $0.sameChats(pair) }) {
          query = ""
        }
      }
      .onReceive(NotificationCenter.default.publisher(for: .relayFind)) { _ in
        if narrow { drawer = true } else { hidden = false }
        DispatchQueue.main.async { searching = true }
      }
    }.ignoresSafeArea().frame(minWidth: 480, minHeight: 510)
      .sheet(item: $editingModels) { room in ModelSettings(room: room) }
  }
}
