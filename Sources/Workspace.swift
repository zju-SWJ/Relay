import AppKit
import QuartzCore
import SwiftUI

extension Notification.Name { static let relayCommand = Notification.Name("RelayCommand") }

extension View {
  func onRelayCommand(_ handle: @escaping (RelayAction) -> Void) -> some View {
    onReceive(NotificationCenter.default.publisher(for: .relayCommand)) { event in
      if let action = event.object as? RelayAction { handle(action) }
    }
  }
}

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
      panel.customTrafficLights = true
      panel.backgroundColor = .textBackgroundColor
      panel.collectionBehavior.insert(.fullScreenPrimary)
      panel.contentView = workspaceView()
      panel.fitForReading(.discussion)
      panel.commandHandler = { action in
        if action == .newChat { controls.openIndependent() }
        else { NotificationCenter.default.post(name: .relayCommand, object: action) }
      }
      panel.composingRoom = { [weak self] in self?.active }
      panel.becameKey = { [weak self] in
        if let active = self?.active { self?.clearUnread(active.id) }
      }
      panel.onClose = { [weak self] in
        guard let self else { return true }
        if let active { save(active) }
        if window?.styleMask.contains(.fullScreen) == true {
          window?.hideAfterExitingFullScreen = true
          window?.toggleFullScreen(nil)
        } else {
          window?.orderOut(nil)
        }
        return false
      }
    }
    window?.hideAfterExitingFullScreen = false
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
    renameAsync(entry.id, to: field.stringValue)
  }
}

// Animate the running dot in Core Animation so the sidebar never ticks SwiftUI's ViewGraph.
struct PulsingRunningDot: NSViewRepresentable {
  let animating: Bool
  var size: CGFloat = 7

  final class DotView: NSView {
    private static let pulseKey = "relay.sidebar.running.pulse"
    private var shouldAnimate = false

    override init(frame frameRect: NSRect) {
      super.init(frame: frameRect)
      wantsLayer = true
      setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
      guard let layer else { return }
      layer.cornerRadius = min(bounds.width, bounds.height) / 2
      effectiveAppearance.performAsCurrentDrawingAppearance {
        layer.backgroundColor = NSColor.systemGreen.cgColor
      }
    }

    func configure(animating: Bool) {
      if shouldAnimate != animating {
        shouldAnimate = animating
        syncOpacityPulse(active: shouldAnimate, key: Self.pulseKey, toValue: 0.25, duration: 0.9)
      }
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      needsDisplay = true
      syncOpacityPulse(active: shouldAnimate, key: Self.pulseKey, toValue: 0.25, duration: 0.9)
    }
  }

  func makeNSView(context: Context) -> DotView {
    let view = DotView()
    view.configure(animating: animating)
    return view
  }

  func updateNSView(_ view: DotView, context: Context) {
    view.configure(animating: animating)
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView view: DotView, context: Context) -> CGSize? {
    CGSize(width: size, height: size)
  }

  static func dismantleNSView(_ view: DotView, coordinator: ()) {
    view.layer?.removeAllAnimations()
  }
}

private struct RoomActivity: View {
  let room: Room
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  var body: some View {
    if room.waitingForChoice != nil {
      Image(systemName: "questionmark.bubble.fill").foregroundStyle(.orange).help("等你选择")
    } else if !room.pending.isEmpty {
      if room.pending.values.allSatisfy({ $0.paused != nil }) {
        Image(systemName: "pause.circle").foregroundStyle(.secondary).help("已暂停")
      } else {
        PulsingRunningDot(animating: !reduceMotion)
          .frame(width: 7, height: 7)
          .accessibilityElement(children: .ignore)
          .accessibilityLabel("正在回复").help("正在回复")
      }
    } else if let next = room.followUps.min(by: { $0.due < $1.due }) {
      Image(systemName: "alarm").foregroundStyle(.secondary)
        .help(next.model.rawValue + " · " + next.due.formatted(date: .abbreviated, time: .shortened))
    }
  }
}

private struct SidebarRowID: Hashable {
  let id: UUID
  let archived: Bool
}

private extension GroupHistory.Entry {
  // Include archived in the LazyVStack row identity so moving between sections rebuilds actions.
  var sidebarRowID: SidebarRowID { SidebarRowID(id: id, archived: archived) }
}

private struct ChatRow<Actions: View>: View {
  let title: String
  let folder: String
  var archived = false
  var unread = false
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
            HStack(spacing: 5) {
              Image(systemName: "folder").font(.system(size: 11))
              Text(verbatim: folder).lineLimit(1).truncationMode(.middle)
            }.font(.system(size: 12)).foregroundStyle(.secondary)
          }.frame(maxWidth: .infinity, alignment: .leading)
          if let room, !room.pending.isEmpty {
            RoomActivity(room: room)
          } else if unread {
            Circle().fill(Color.accentColor).frame(width: 7, height: 7)
              .accessibilityLabel("有新回复").help("有新回复")
          } else if hasUpdate {
            Image(systemName: "text.badge.plus").foregroundStyle(Color.accentColor).help("有新补充")
          } else if let room {
            RoomActivity(room: room)
          }
        }.padding(.leading, 11).frame(height: 53).contentShape(Rectangle())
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

private enum SearchField { case sidebar, conversation }

private struct ConversationSearch: View {
  let room: Room
  let history: GroupHistory
  let focus: FocusState<SearchField?>.Binding
  let dismiss: () -> Void
  @State private var query = ""
  @State private var hits = [MessageMatch]()
  @State private var searched = ""
  @State private var index = 0
  private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var ready: Bool { !term.isEmpty && searched == term }

  private func move(_ step: Int) {
    guard ready, !hits.isEmpty else { return }
    // Results are newest first. Up goes back in time.
    index = (index + step + hits.count) % hits.count
    room.searchMatch = hits[index].id
    room.searchJump = hits[index].id
  }

  var body: some View {
    HStack(spacing: 6) {
      Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
      TextField("搜索当前对话", text: $query)
        .textFieldStyle(.plain).focused(focus, equals: .conversation)
        .onSubmit { move(NSEvent.modifierFlags.contains(.shift) ? 1 : -1) }
        .onExitCommand(perform: dismiss)
      if ready {
        Text(hits.isEmpty ? "无结果" : "\(hits.count - index) / \(hits.count)")
          .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
          .fixedSize().help(hits.isEmpty ? "" : hits[index].snippet)
      }
      Group {
        Button { move(1) } label: { Image(systemName: "chevron.up").frame(width: 22, height: 26) }
          .help("上一条匹配消息").accessibilityLabel("上一条匹配消息")
        Button { move(-1) } label: { Image(systemName: "chevron.down").frame(width: 22, height: 26) }
          .help("下一条匹配消息").accessibilityLabel("下一条匹配消息")
      }.disabled(!ready || hits.count < 2)
      Button(action: dismiss) { Image(systemName: "xmark").frame(width: 22, height: 26) }
        .help("关闭搜索").accessibilityLabel("关闭搜索")
    }.buttonStyle(.plain).padding(.horizontal, 9).frame(height: 32)
      .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9))
      .onAppear {
        room.suggestion = nil
        // Wait until AppKit has installed the new field in the key window.
        DispatchQueue.main.async {
          if history.active === room { focus.wrappedValue = .conversation }
        }
      }
      .onDisappear { room.searchMatch = nil }
      .task(id: term) {
        let text = term
        room.searchMatch = nil
        hits = []
        searched = ""
        guard !text.isEmpty else { return }
        do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
        guard history.active === room else { return }
        let result = await history.messageSearch(currentOnly: true).matches(text, limit: .max)
        guard !Task.isCancelled, history.active === room else { return }
        hits = result
        searched = text
        index = 0
        move(0)
      }
  }
}

struct Workspace: View {
  @ObservedObject var history: GroupHistory
  @State private var query = ""
  @State private var hits = [MessageMatch]()
  @State private var finding = false
  @State private var searched: SearchKey?
  @State private var hitLimit = 50
  private struct SearchKey: Equatable {
    let text: String
    let limit: Int
    let entries: Int
  }
  @State private var hidden = false
  @State private var drawer = false
  @State private var showArchived = false
  @State private var editingModels: ModelSettingsTarget?
  @State private var modelLoadTicket = UUID()
  @State private var resizing = false
  @State private var narrow = false
  @State private var wideHeader = true
  @Environment(\.colorScheme) private var scheme
  @FocusState private var searchFocus: SearchField?
  private var key: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var matchingEntries: [GroupHistory.Entry] {
    let filtered = history.entries.values.filter {
      key.isEmpty || $0.title.localizedCaseInsensitiveContains(key)
        || $0.folders.contains { $0.lastPathComponent.localizedCaseInsensitiveContains(key) }
    }
    return filtered.sorted { $0.date > $1.date }
  }
  private func open(_ action: () -> Void) {
    searchFocus = nil
    drawer = false
    action()
  }
  private func toggleSidebar() {
    if narrow { drawer.toggle() } else { hidden.toggle() }
  }
  private func headerIcon(
    _ systemName: String, label: String, size: CGFloat = 15, width: CGFloat = 28,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: systemName).font(.system(size: size))
        .foregroundStyle(.secondary).frame(width: width, height: 30).contentShape(Rectangle())
    }.buttonStyle(.plain).help(label).accessibilityLabel(label)
  }
  private var sidebarToggle: some View {
    headerIcon("sidebar.left", label: "切换侧边栏", size: 16, width: 30, action: toggleSidebar)
  }
  private func editModels(_ entry: GroupHistory.Entry) {
    let ticket = UUID()
    modelLoadTicket = ticket
    history.loadConfig(for: entry.id) { result in
      guard modelLoadTicket == ticket, history.entries[entry.id] != nil else { return }
      switch result {
      case .success(let config):
        editingModels = ModelSettingsTarget(id: entry.id, title: entry.title, current: config)
      case .failure(let error):
        ask("无法读取模型设置", error.localizedDescription)
      }
    }
  }
  @ViewBuilder private func actions(_ entry: GroupHistory.Entry) -> some View {
    Button("模型与思考强度…") { editModels(entry) }
    Button("重命名…") { history.editTitle(entry) }
    Button(entry.archived ? "取消归档" : "归档") {
      history.setArchivedAsync(entry.id, !entry.archived)
    }
    Divider()
    Button("删除对话…", role: .destructive) {
      if ask("删除这条对话？", entry.title + "\n将停止这场对话的任务并删除本机记录。两端的会话仍会保留。", confirm: "删除") {
        history.forgetAsync(entry.id)
      }
    }
  }
  private func section<Rows: View>(_ title: String, @ViewBuilder rows: () -> Rows)
    -> some View
  {
    Section {
      rows()
    } header: {
      Text(verbatim: title)
        .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 24, alignment: .leading).padding(.horizontal, 11)
        .padding(.top, 10)
    }
  }
  @ViewBuilder private func entryRow(_ entry: GroupHistory.Entry) -> some View {
    ChatRow(
      title: entry.title, folder: entry.folderLabel, archived: entry.archived,
      unread: history.unread.contains(entry.id), hasUpdate: entry.hasUpdate,
      selected: history.active?.id == entry.id, room: history.rooms[entry.id]
    ) {
      open { history.open(entry.id) }
    } actions: {
      actions(entry)
    }.id(entry.sidebarRowID)
  }
  private var list: some View {
    let request = SearchKey(text: key, limit: hitLimit, entries: history.entries.count)
    let allMatches = matchingEntries
    let matches = allMatches.filter { !$0.archived }
    let archivedMatches = allMatches.filter(\.archived)
    return ScrollViewReader { reader in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 2) {
          if !matches.isEmpty {
            section("最近对话") {
              ForEach(matches, id: \.sidebarRowID) { entryRow($0) }
            }
          }
          if !archivedMatches.isEmpty {
            if key.isEmpty {
              Section {
                if showArchived {
                  ForEach(archivedMatches, id: \.sidebarRowID) { entryRow($0) }
                }
              } header: {
                Button {
                  showArchived.toggle()
                } label: {
                  HStack(spacing: 6) {
                    Image(systemName: showArchived ? "chevron.down" : "chevron.right")
                      .font(.system(size: 10, weight: .semibold)).frame(width: 10)
                    Text("已归档（\(archivedMatches.count)）")
                      .font(.system(size: 12, weight: .medium)).lineLimit(1)
                    Spacer()
                  }.foregroundStyle(.secondary).frame(height: 24).padding(.horizontal, 11)
                    .padding(.top, 10)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
              }
            } else {
              section("已归档") {
                ForEach(archivedMatches, id: \.sidebarRowID) { entryRow($0) }
              }
            }
          }
          if !key.isEmpty && searched?.text != key {
            Text("正在搜索消息…").foregroundStyle(.secondary).padding(.top, 12)
          } else if !key.isEmpty && !hits.isEmpty {
            section("消息") {
              ForEach(hits.prefix(hitLimit)) { hit in
                Button {
                  query = ""
                  finding = false
                  open { history.open(hit.roomID, at: hit.id) }
                } label: {
                  VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: hit.title).lineLimit(1).fontWeight(.medium)
                    Text(verbatim: hit.snippet).lineLimit(2).font(.callout).foregroundStyle(.secondary)
                  }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 11).padding(.vertical, 7).contentShape(Rectangle())
                }.buttonStyle(.plain)
              }
              if hits.count > hitLimit {
                Button("显示更多结果") { hitLimit += 50 }.buttonStyle(.link).padding(.horizontal, 11)
              }
            }
          } else if matches.isEmpty && archivedMatches.isEmpty {
            Text(key.isEmpty ? "还没有对话" : "没有匹配结果").foregroundStyle(.secondary)
              .frame(maxWidth: .infinity).padding(.top, 20)
          }
        }.padding(.horizontal, 12).padding(.top, 2).padding(.bottom, 12)
      }
      .onChange(of: key) { hitLimit = 50 }
      .task(id: request) {
        let term = request.text
        guard !term.isEmpty else { hits = []; searched = nil; return }
        do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
        let result = await history.messageSearch().matches(term, limit: request.limit + 1)
        guard !Task.isCancelled, term == key else { return }
        hits = result
        searched = request
      }
      .onChange(of: history.active?.id) { _, id in
        guard let id, let entry = history.entries[id] else { return }
        reader.scrollTo(entry.sidebarRowID)
      }
    }
  }
  private var sidebar: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        Text("Relay").font(.system(size: 16, weight: .semibold))
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
          .overlay { TitleDragArea() }
        sidebarToggle
      }.padding(.leading, 92).padding(.trailing, 14).frame(height: 40)
      Button {
        open { controls.openIndependent() }
      } label: {
        Label("新对话", systemImage: "square.and.pencil").font(.system(size: 15, weight: .medium))
          .frame(maxWidth: .infinity, alignment: .leading).frame(height: 37).contentShape(
            Rectangle())
      }.buttonStyle(.plain).padding(.horizontal, 21)
      HStack(spacing: 7) {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
        TextField("搜索对话、消息或文件夹", text: $query)
          .textFieldStyle(.plain).focused($searchFocus, equals: .sidebar)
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
      .onChange(of: searchFocus) { _, value in
        if value == .sidebar { history.active?.suggestion = nil }
      }
  }
  private func findInConversation() {
    drawer = false
    if finding { searchFocus = .conversation } else { finding = true }
  }
  private func revealFolder(_ folder: URL) {
    if !NSWorkspace.shared.open(folder) { ask("无法打开文件夹", folder.path) }
  }
  @ViewBuilder private func folderControl(_ entry: GroupHistory.Entry) -> some View {
    let label = HStack(spacing: 4) {
      Image(systemName: "folder").font(.system(size: 11))
      Text(verbatim: entry.folderLabel).lineLimit(1).truncationMode(.middle)
    }.font(.system(size: 12)).foregroundStyle(.secondary)
      .padding(.horizontal, 6).padding(.vertical, 3)
      .contentShape(RoundedRectangle(cornerRadius: 6))
    if entry.folders.count == 1, let folder = entry.folders.first {
      Button { revealFolder(folder) } label: { label }
        .buttonStyle(.plain).fixedSize(horizontal: false, vertical: true)
        .help(folder.path + "\n点击在访达中打开")
        .accessibilityLabel("在访达中打开 " + folder.lastPathComponent)
    } else if !entry.folders.isEmpty {
      Menu {
        ForEach(entry.folders, id: \.path) { folder in
          Button { revealFolder(folder) } label: {
            Label(folder.lastPathComponent, systemImage: "folder")
          }
        }
      } label: { label }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .help(entry.folders.map(\.path).joined(separator: "\n") + "\n点击选择在访达中打开")
        .accessibilityLabel("工作文件夹")
    }
  }
  private func header(sidebarVisible: Bool) -> some View {
    HStack(spacing: 12) {
      if !sidebarVisible { sidebarToggle }
      if finding, let room = history.active {
        if wideHeader {
          Text(verbatim: history.entries[room.id]?.title ?? "")
            .font(.system(size: 14, weight: .semibold)).lineLimit(1)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .overlay { TitleDragArea() }
        }
        ConversationSearch(room: room, history: history, focus: $searchFocus) {
          finding = false
          room.focusDraft = true
        }.frame(maxWidth: wideHeader ? 400 : .infinity).layoutPriority(1).id(room.id)
      } else if let room = history.active, let entry = history.entries[room.id] {
        HStack(spacing: 8) {
          Text(verbatim: entry.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
            .frame(maxHeight: .infinity)
            .overlay { TitleDragArea() }
          folderControl(entry)
          if entry.archived {
            Label("已归档", systemImage: "archivebox")
              .font(.system(size: 12)).foregroundStyle(.secondary)
              .fixedSize()
          }
          TitleDragArea().frame(minWidth: 2, maxWidth: .infinity, maxHeight: .infinity)
        }.frame(maxHeight: .infinity)
        headerIcon("magnifyingglass", label: "搜索当前对话", action: findInConversation)
        Menu {
          actions(entry)
        } label: {
          Image(systemName: "ellipsis").font(.system(size: 15))
            .foregroundStyle(.secondary).frame(width: 28, height: 30).contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("更多操作")
      } else {
        TitleDragArea()
      }
      if !sidebarVisible && !finding {
        headerIcon("square.and.pencil", label: "新对话", action: controls.openIndependent)
      }
    }.padding(.leading, sidebarVisible ? 27 : 92).padding(.trailing, 24).frame(height: 40)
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
    let visible = !narrow && !hidden
    HStack(spacing: 0) {
      if visible {
        sidebar
        Color.primary.opacity(0.065).frame(width: 1)
      }
      VStack(spacing: 0) {
        header(sidebarVisible: visible)
        if history.loading != nil {
          ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let active = history.active {
          RoomView(room: active, resizing: resizing).id(active.id)
        } else {
          welcome
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Color(nsColor: .textBackgroundColor))
      .onGeometryChange(for: Bool.self) { $0.size.width >= 680 } action: {
        if wideHeader != $0 { wideHeader = $0 }
      }
      .onReceive(NotificationCenter.default.publisher(for: NSWindow.willStartLiveResizeNotification)) { event in
        if event.object as? NSWindow === history.window { resizing = true }
      }
      .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndLiveResizeNotification)) { event in
        if event.object as? NSWindow === history.window { resizing = false }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .onGeometryChange(for: Bool.self) { $0.size.width < 830 } action: {
      if narrow != $0 { narrow = $0 }
    }
    .overlay(alignment: .leading) {
      if narrow && drawer {
        Color.black.opacity(0.14).onTapGesture { drawer = false }
        sidebar.background(Color(nsColor: .windowBackgroundColor))
      }
    }
    .onChange(of: narrow) { _, _ in drawer = false }
    .onChange(of: history.active?.id) { _, id in
      finding = false
      if let id, let entry = history.entries[id] {
        if entry.archived { showArchived = true }
        if !matchingEntries.contains(entry) { query = "" }
      }
    }
    .onRelayCommand { action in
      switch action {
      case .search:
        if history.active != nil {
          findInConversation()
        } else {
          if narrow { drawer = true } else { hidden = false }
          DispatchQueue.main.async {
            if history.active == nil { searchFocus = .sidebar }
          }
        }
      case .sidebar: toggleSidebar()
      default: break
      }
    }
    .ignoresSafeArea().frame(minWidth: 480, minHeight: 510)
      .sheet(item: $editingModels) { target in
        ModelSettings(target: target) { gpt, gemini in
          history.updateModelsAsync(target.id, gpt: gpt, gemini: gemini)
        }
      }
  }
}
