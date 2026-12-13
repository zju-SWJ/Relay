import AppKit
import SwiftUI

extension Notification.Name { static let relayFind = Notification.Name("RelayFind") }

extension GroupHistory {
  func present() {
    if window == nil {
      let panel = RelayWindow(title: "Relay", resizable: true)
      window = panel
      panel.styleMask.formUnion([.miniaturizable, .fullSizeContentView])
      panel.titleVisibility = .hidden
      panel.titlebarAppearsTransparent = true
      panel.backgroundColor = .textBackgroundColor
      panel.collectionBehavior.insert(.fullScreenPrimary)
      let host = NSHostingView(rootView: Workspace(history: self))
      host.sizingOptions = [.minSize]
      panel.contentView = host
      panel.fitForReading(.discussion)
      panel.commandHandler = { [weak panel, weak self] key in
        switch key {
        case "v":
          guard let room = self?.active, room.composing else { return false }
          return room.pasteAttachments(.general)
        case "f": NotificationCenter.default.post(name: .relayFind, object: nil)
        case "w": panel?.performClose(nil)
        case "n": controls.openIndependent()
        default: return false
        }
        return true
      }
      panel.mentionHandler = { [weak self] code in self?.active?.mentionKey(code) ?? false }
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
  @ObservedObject var room: Room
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
    }
  }
}

private struct ChatRow<Actions: View>: View {
  let title: String
  var folder: String? = nil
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
          if let room { RoomActivity(room: room) }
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
        Color.primary.opacity(selected ? 0.085 : hovering ? 0.045 : 0),
        in: RoundedRectangle(cornerRadius: 9)
      )
      .onHover { hovering = $0 }
      .contextMenu(menuItems: actions)
  }
}

struct Workspace: View {
  @ObservedObject var history: GroupHistory
  @State private var query = ""
  @AppStorage("stackReplies") private var stackReplies = false
  @State private var hidden = false
  @State private var drawer = false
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
  private func section<Rows: View>(_ title: String, icon: String, @ViewBuilder rows: () -> Rows)
    -> some View
  {
    let folded = collapsed.contains(title)
    return VStack(spacing: 2) {
      Button {
        if folded { collapsed.remove(title) } else { collapsed.insert(title) }
      } label: {
        HStack(spacing: 9) {
          Image(systemName: icon).frame(width: 15)
          Text(verbatim: title).lineLimit(1).fontWeight(.medium)
          Spacer()
          Image(systemName: folded ? "chevron.right" : "chevron.down")
            .font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
        }.font(.system(size: 14)).foregroundStyle(.secondary)
          .frame(height: 31).padding(.horizontal, 9).contentShape(Rectangle())
      }.buttonStyle(.plain)
      if !folded { rows() }
    }
  }
  private var list: some View {
    let matches = recent
    let matched = pairs
    let names = Dictionary(
      uniqueKeysWithValues: PairStore.labels(history.pairs).map { ($0.pair.thread, $0.title) })
    return ScrollViewReader { reader in
      ScrollView {
        LazyVStack(spacing: 16) {
          if !matches.isEmpty {
            section("最近对话", icon: "clock") {
              ForEach(matches) { entry in
                ChatRow(
                  title: entry.title, folder: entry.folderLabel,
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
            section("已配对", icon: "link") {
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
          if matches.isEmpty && matched.isEmpty {
            Text(key.isEmpty ? "还没有对话" : "没有匹配的对话").foregroundStyle(.secondary).padding(.top, 20)
          }
        }.padding(.horizontal, 12).padding(.vertical, 12)
      }.onChange(of: history.active?.id) { _, id in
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
        Text("Relay").font(.system(size: 17, weight: .semibold))
        Spacer()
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
        TextField("搜索对话或文件夹", text: $query).textFieldStyle(.plain).focused($searching)
        if !query.isEmpty {
          Button {
            query = ""
          } label: {
            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
          }
          .buttonStyle(.plain).accessibilityLabel("清空搜索")
        }
      }.padding(.horizontal, 9).frame(height: 32)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
        .padding(.horizontal, 14).padding(.top, 5).padding(.bottom, 8)
      list
      Divider().padding(.horizontal, 16)
      Button {
        controls.setKeys()
      } label: {
        Label("快捷键设置", systemImage: "keyboard")
          .frame(maxWidth: .infinity, alignment: .leading).frame(height: 52).contentShape(
            Rectangle())
      }.buttonStyle(.plain).foregroundStyle(.secondary).padding(.horizontal, 21)
    }.frame(width: 260).background(.regularMaterial)
      .onChange(of: query) { _, value in if !value.isEmpty { collapsed.removeAll() } }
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
        Text(verbatim: entry.title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
        Label(entry.folderLabel, systemImage: "folder").font(.system(size: 13)).foregroundStyle(
          .secondary
        ).lineLimit(1).help(entry.folders.map(\.path).joined(separator: "\n"))
        Spacer(minLength: 2)
        if canSplit { layoutButton }
        Menu {
          actions(entry)
        } label: {
          Image(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("对话选项")
      } else if let selected = history.active?.pair,
        let pair = history.pairs.first(where: { $0.sameChats(selected) })
      {
        Label(pair.displayName, systemImage: "link").font(.system(size: 15, weight: .semibold))
          .lineLimit(1)
        Spacer()
        if canSplit { layoutButton }
        Menu {
          actions(pair)
        } label: {
          Image(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("配对选项")
      } else {
        Spacer()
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
          Divider()
        }
        GeometryReader { detail in
          let canSplit = detail.size.width >= 1040
          VStack(spacing: 0) {
            header(narrow, sidebarVisible: visible, canSplit: canSplit)
            if history.loading != nil {
              ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let active = history.active {
              RoomView(room: active, sideBySide: canSplit && !stackReplies).id(active.id)
            } else {
              welcome
            }
          }.background(Color(nsColor: .textBackgroundColor))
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
    }.ignoresSafeArea().frame(minWidth: 520, minHeight: 510)
  }
}
