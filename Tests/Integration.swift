import Carbon
import SwiftUI
do {
  let suite = "RelayKeys-\(UUID().uuidString)"
  let defaults = UserDefaults(suiteName: suite)!
  let initial = keyBindings
  defer {
    defaults.removePersistentDomain(forName: suite)
    keyBindings = initial
  }
  keyBindings = ShortcutMap.load(defaults)
  check(RelayAction.sections.flatMap { $0.1 } == RelayAction.allCases, "所有操作都能在设置页找到")
  for action in RelayAction.allCases {
    check(keyBindings.workspaceAction(for: action.standard) == action && !action.standard.reserved,
      "默认快捷键唯一且不占用编辑键：\(action.title)")
  }

  let panel = RelayWindow(title: "快捷键测试")
  func press(_ code: Int, _ text: String, _ flags: NSEvent.ModifierFlags = [.command]) -> NSEvent {
    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
      windowNumber: panel.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
      isARepeat: false, keyCode: UInt16(code))!
  }
  let settings = KeySettings()
  settings.record(.search)
  for badKey in [press(kVK_ANSI_N, "n"), press(kVK_ANSI_C, "c"), press(kVK_ANSI_Z, "Z", [.command, .shift]),
    press(kVK_ANSI_K, "k", [])] {
    check(settings.handle(badKey) == nil && !settings.warning.isEmpty && settings.recording == .search,
      "拒绝重复、系统编辑键和单字母，继续录制")
  }
  _ = settings.handle(press(kVK_Escape, "", []))
  check(settings.recording == nil && settings.draft == keyBindings, "Esc 取消录制")
  settings.record(.search)
  let search = press(kVK_ANSI_K, "k")
  _ = settings.handle(search)
  check(settings.recording == nil && settings.draft[.search].title == "⌘K", "录制新的搜索键")
  check(keyBindings[.search] == RelayAction.search.standard, "保存前不改变当前按键")
  try settings.draft.save(defaults)
  keyBindings = ShortcutMap.load(defaults)
  check(keyBindings == settings.draft, "保存后恢复主窗口快捷键")
  var received: [RelayAction] = []
  panel.commandHandler = { received.append($0) }
  _ = panel.performKeyEquivalent(with: press(kVK_ANSI_F, "f"))
  check(panel.performKeyEquivalent(with: search) && received == [.search], "只有新键触发搜索")
  panel.sendEvent(press(kVK_ANSI_S, "s", [.command, .control]))
  check(received == [.search, .sidebar], "直接派发按键只切换一次侧边栏")
  settings.reset()
  try settings.draft.save(defaults)
  check(ShortcutMap.load(defaults) == ShortcutMap(), "恢复全部默认快捷键")
}

var menuBuildCount = 0
let observer = NotificationCenter.default.addObserver(
  forName: NSMenu.didAddItemNotification, object: menu, queue: nil
) { _ in
  if menu.numberOfItems == 1 { menuBuildCount += 1 }
}
let mockPath = base
let fakeOption = ModelOption(id: "test", name: "Test", effort: "")
let mockConfig = IndependentConfig(directory: mockPath, gpt: fakeOption, gemini: fakeOption)
func waitUntil(_ condition: () -> Bool) -> Bool {
  let end = Date().addingTimeInterval(5)
  while !condition() && Date() < end {
    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
  }
  return condition()
}
do {
  let history = GroupHistory()
  let old = Room(independent: mockConfig)
  let q = old.discussion.begin([.gpt], "档案里的问题")[0]
  old.discussion.accept(q, reply: String(repeating: "前文", count: 120) + "SearchKey\n找到")
  let reply = old.discussion.lines.last!
  history.select(old)
  let active = makeRoom([DiscussionLine("Gemini", "SEARCHKEY 临时消息")])
  history.select(active)
  check(waitUntil { history.rooms[old.id] == nil }, "全文检索测试先释放历史群聊")
  let scopedSearch = history.messageSearch(currentOnly: true)
  check(scopedSearch.sources.map(\.id) == [active.id] && scopedSearch.sources.first?.live?.count == 1,
    "只查当前对话时跳过归档和其他对话")
  var scopedHits: [MessageMatch]?
  Task { @MainActor in scopedHits = await scopedSearch.matches("searchkey", limit: .max) }
  check(waitUntil { scopedHits != nil } && scopedHits?.map(\.roomID) == [active.id],
    "当前对话查找不返回其他对话里的同名结果")
  check(active.searchJump == nil && history.rooms[old.id] == nil, "搜索本身不切换对话或打开归档")
  let search = history.messageSearch()
  var results: [MessageMatch]?
  Task { @MainActor in results = await search.matches("searchkey", limit: 10) }
  check(waitUntil { results != nil }, "全文检索异步返回")
  check(results?.map(\.roomID) == [active.id, old.id] && results?.last?.id == reply.id
    && results?.last?.snippet.contains("SearchKey 找到") == true, "先查活动对话，再查归档，截取匹配片段")
  check(history.rooms[old.id] == nil && history.active === active, "只搜索不打开历史会话")
  history.open(old.id, at: reply.id)
  check(waitUntil { history.active?.searchJump == reply.id }, "异步打开归档后定位原回复")
  let rows = ResponseGroup.make(old.discussion.lines)
  check(rows.first(where: { $0.contains(reply.id) })?.id == .replies(q.line.id), "搜索定位到回答所在轮次")
  history.open(old.id, at: q.line.id)
  check(history.active?.searchJump == q.line.id, "当前对话也能再次定位")
  history.forget(old.id)
}
do {
  let history = GroupHistory()
  let room = Room(independent: mockConfig)
  let question = room.discussion.begin([.gpt], "查找测试")[0]
  room.discussion.accept(question, reply: "会话内命中")
  room.input = "保留草稿"
  let panel = RelayWindow(title: "会话内搜索", resizable: true)
  let original = keyBindings
  keyBindings = ShortcutMap()
  defer { panel.orderOut(nil); keyBindings = original }
  panel.contentView = history.workspaceView()
  panel.commandHandler = { NotificationCenter.default.post(name: .relayCommand, object: $0) }
  panel.composingRoom = { room }
  panel.setContentSize(NSSize(width: 1150, height: 650))
  panel.alphaValue = 0
  panel.makeKeyAndOrderFront(nil)
  history.select(room)
  check(waitUntil { room.composing && (panel.firstResponder as? NSTextView)?.string == room.input },
    "侧栏展开时从已有草稿开始查找")
  func press(_ code: Int, _ text: String, _ flags: NSEvent.ModifierFlags) {
    panel.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
      windowNumber: panel.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
      isARepeat: false, keyCode: UInt16(code))!)
  }
  press(kVK_ANSI_F, "f", [.command])
  check(waitUntil {
    guard let field = panel.firstResponder as? NSTextView else { return false }
    return field.string.isEmpty && field.convert(field.bounds, to: nil).minX > 260
  }, "第一次按 ⌘F 将光标移到对话顶部，跳过侧栏搜索框")
  (panel.firstResponder as? NSTextView)?.insertText("会话内命中", replacementRange: NSRange(location: NSNotFound, length: 0))
  check(waitUntil { room.searchMatch == room.discussion.lines.last?.id }, "输入的关键词只定位当前对话里的回答")
  press(kVK_Escape, "\u{1b}", [])
  check(waitUntil { room.composing && room.searchMatch == nil && room.input == "保留草稿" },
    "退出搜索后回到草稿")
}
// A separate Textual selection overlay for a table drops it from a drag
// between paragraphs. Check the live hit targets without using the clipboard.
for width in [340.0, 720.0] {
  let panel = RelayWindow(title: "跨表格选择")
  let text = "表格上方\n\n| 名称 | 数量 |\n|---|---|\n| 示例 | 12 |\n\n表格下方"
  let host = NSHostingView(rootView: ResponseBody(text: text).frame(width: width).fixedSize())
  panel.contentView = host
  panel.alphaValue = 0
  panel.setContentSize(host.fittingSize)
  panel.orderFront(nil)
  defer { panel.orderOut(nil) }
  check(waitUntil {
    panel.setContentSize(host.fittingSize)
    guard host.bounds.height > 80 else { return false }
    func hit(_ y: CGFloat) -> NSView? {
      host.hitTest(host.convert(NSPoint(x: host.bounds.midX, y: y), to: nil))
    }
    guard let top = hit(8), String(reflecting: type(of: top)) == "Textual.NSTextInteractionView"
    else { return false }
    return hit(host.bounds.midY) === top && hit(host.bounds.maxY - 8) === top
  }, "表格与前后段落共用同一选区")
}
do {
  let panel = RelayWindow(title: "并排公式高度")
  var shortHeight: CGFloat = 0
  var tallHeight: CGFloat = 0
  let formula = "上文\n\n$$q^*(y \\mid x) \\propto p_{\\text{new}}(y \\mid x)\\,\\exp\\!\\bigl(\\alpha\\,\\Delta_{\\text{src}}(y \\mid x)\\bigr), \\quad \\text{且只在目标自身轨迹 } s \\sim p_{\\text{new}}(\\cdot \\mid x) \\text{ 上监督。}$$\n\n下文"
  let tall = Array(repeating: "较长一栏的一行正文，用来制造并排高度差。", count: 24).joined(separator: "\n\n")
  let view = ScrollView {
    HStack(alignment: .top, spacing: 64) {
      ResponseBody(text: tall)
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { tallHeight = $0 }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .topLeading)
      ResponseBody(text: formula)
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { shortHeight = $0 }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .topLeading)
    }.padding(40)
  }.frame(width: 960, height: 640)
  panel.contentView = NSHostingView(rootView: view)
  panel.alphaValue = 0
  panel.setContentSize(NSSize(width: 960, height: 640))
  panel.orderFront(nil)
  defer { panel.orderOut(nil) }
  check(waitUntil { tallHeight > 400 && shortHeight > 60 }, "并排公式视图完成布局")
  check(shortHeight < 200 && tallHeight - shortHeight > 250, "较矮一栏的块级公式不被另一栏高度拉伸")
}
do {
  final class ReplySlot: ObservableObject { @Published var reply: String? }
  struct DynamicReplyHost: View {
    @ObservedObject var slot: ReplySlot
    var body: some View {
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          if let text = slot.reply {
            ResponseBody(text: text)
          } else {
            Text("正在回复…")
          }
        }.padding(40)
      }.frame(width: 600, height: 500)
    }
  }
  let slot = ReplySlot()
  let panel = RelayWindow(title: "动态插入选区同步")
  let host = NSHostingView(rootView: DynamicReplyHost(slot: slot))
  panel.contentView = host
  panel.alphaValue = 0
  panel.setContentSize(NSSize(width: 600, height: 500))
  panel.orderFront(nil)
  defer { panel.orderOut(nil) }
  _ = waitUntil { host.bounds.width == 600 }
  RunLoop.main.run(until: Date().addingTimeInterval(0.08))
  slot.reply = "## 结论\n\n刚生成好的回答正文，无需移动或缩放窗口即可立刻选中复制。\n\n1. 第一条\n2. 第二条"
  func interactionView(in root: NSView) -> NSView? {
    if String(reflecting: type(of: root)) == "Textual.NSTextInteractionView" { return root }
    for sub in root.subviews { if let found = interactionView(in: sub) { return found } }
    return nil
  }
  var copied: String?
  check(waitUntil {
    guard let view = interactionView(in: host) else { return false }
    _ = NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: view, from: nil)
    copied = copiedSelection(on: .general) {
      NSApp.sendAction(#selector(NSText.copy(_:)), to: view, from: nil)
    }
    return copied?.contains("刚生成好的回答正文") == true
  }, "刚生成并动态插入的回答无需拖动窗口即可立即选中复制")
}
do {
  let room = Room(independent: mockConfig)
  let panel = RelayWindow(title: "选区引用")
  let line = DiscussionLine("GPT", "这段文字是回答")
  room.discussion = Discussion([line])
  let host = NSHostingView(rootView: ResponseBody(text: line.text, sourceID: line.id))
  panel.contentView = host
  panel.setContentSize(NSSize(width: 340, height: 90))
  panel.composingRoom = { room }
  panel.alphaValue = 0
  panel.orderFront(nil)
  defer { panel.orderOut(nil) }
  var menu: NSMenu?
  check(waitUntil {
    let point = host.convert(NSPoint(x: 15, y: host.bounds.midY), to: nil)
    let click = NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
      timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0)!
    menu = panel.selectionMenu(for: click)
    return menu != nil
  }, "可以从实际渲染的回答中打开选区菜单")
  check(menu?.items.filter { $0.target === panel }.map(\.title) == ["引用"], "只添加一个引用操作")
  check(menu?.items.contains(where: { $0.action == #selector(NSText.copy(_:)) }) == true,
    "引用菜单保留系统复制选项")
  check(menu?.item(withTitle: "引用")?.keyEquivalent == keyBindings[.quote].label.lowercased(),
    "引用菜单展示当前快捷键")
  let add = menu?.item(withTitle: "引用")?.representedObject as? (UUID, UUID)
  check(add?.0 == room.id && add?.1 == line.id, "引用只绑定群聊和原回答")
  room.input = "@Gemini "
  room.quoteSelection("文字", from: line.id)
  let saved = try JSONEncoder().encode(GroupRecord(room))
  let reopened = try JSONDecoder().decode(GroupRecord.self, from: saved).restored()
  check(reopened.input == "@Gemini " && reopened.draftQuotes == room.draftQuotes, "重开时保留引用草稿")
  check(!String(decoding: saved, as: UTF8.self).contains("additionalDraftQuotes"), "单段草稿仍使用原归档字段")
  let peer = DiscussionLine("Gemini", "另一个观点")
  reopened.discussion.lines.append(peer)
  reopened.quoteSelection(peer.text, from: peer.id)
  let history = GroupHistory()
  history.select(reopened)
  reopened.readingPosition = ReadingPosition(row: .message(peer.id), offset: 42)
  history.select(makeRoom())
  check(waitUntil { history.rooms[reopened.id] == nil }, "切走后多段草稿成功保存并释放")
  history.open(reopened.id)
  check(waitUntil { history.active?.id == reopened.id } && history.active?.draftQuotes == reopened.draftQuotes
    && history.active?.input == "@Gemini ", "重新打开后还原多个来源和接收方")
  check(history.active?.readingPosition?.row == .message(peer.id)
    && history.active?.readingPosition?.offset == 42, "释放群聊后仍能恢复阅读位置")
  check(try JSONDecoder().decode(GroupRecord.self, from: JSONEncoder().encode(GroupRecord(reopened)))
    .restored().readingPosition == nil, "阅读位置不写入群聊归档")
  history.forget(reopened.id)
  reopened.draftQuotes.removeAll()
  check(reopened.input == "@Gemini " && reopened.discussion.lines.count == 2, "移除引用保留输入和原回答")
}
do {
  let panel = RelayWindow(title: "Relay", resizable: true)
  panel.styleMask.formUnion([.miniaturizable, .fullSizeContentView])
  let history = GroupHistory()
  panel.contentView = history.workspaceView()
  panel.setContentSize(NSSize(width: 880, height: 650))
  panel.alphaValue = 0
  panel.orderFront(nil)
  defer { panel.orderOut(nil) }
  check(waitUntil { panel.minSize.width == 480 }, "窗口显示后仍有与布局一致的最小宽度")
  panel.setFrame(NSRect(x: 0, y: 0, width: 183, height: 650), display: true)
  // AppKit applies the hosting view's minimum on the next layout pass.
  check(waitUntil { panel.frame.width == 480 && panel.contentView?.bounds.width == 480 },
        "窗口与内容缩到相同的最小宽度")
}
do {
  let r = Room(independent: mockConfig)
  let panel = RelayWindow(title: "Composer")
  let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 80))
  panel.contentView = editor
  panel.composingRoom = { r }
  r.composing = true
  check(panel.makeFirstResponder(editor), "输入框获得焦点")
  for code: UInt16 in [36, 76] {
    editor.string = "问题：替换正文"
    editor.setSelectedRange(NSRange(location: 3, length: 2))
    panel.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero,
      modifierFlags: code == 36 ? [.shift] : [.shift, .numericPad], timestamp: 0,
      windowNumber: panel.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
      isARepeat: false, keyCode: code)!)
    check(editor.string == "问题：\n正文" && editor.selectedRange().location == 4, "Shift + Enter 在选区换行")
  }
}
let releaseFile = mockPath.appendingPathComponent("release")
for initial in Participant.allCases {
  let follow: Participant = initial == .gpt ? .gemini : .gpt
  let r = Room(independent: mockConfig)
  r.input = "@" + initial.rawValue + " FIRST_QUESTION"
  r.send()
  r.input = "@" + follow.rawValue + " FOLLOW_UP"
  check(!r.canSend, "首问尚未确认，不遗漏上下文")
  check(waitUntil { r.canSend } && r.pending[initial] != nil, "原回答尚未结束时可以追问另一端")
  r.send()
  check(waitUntil { r.sessions[follow] != nil }, "第二端已收到追问")
  let prompt = try String(
    contentsOf: mockPath.appendingPathComponent(follow.rawValue), encoding: .utf8)
  check(
    prompt.contains("FIRST_QUESTION") && prompt.contains("FOLLOW_UP") && !prompt.contains("REPLY"),
    "仅共享已送达的问题")
  print(initial.rawValue, "→", follow.rawValue, "shared pending question")
  try Data().write(to: releaseFile)
  check(waitUntil { r.pending.isEmpty } && r.discussion.lines.count == 4, "两个回复都正常完成")
  try FileManager.default.removeItem(at: releaseFile)
}

do {
  let r = Room(independent: mockConfig)
  let q = r.discussion.begin([.gpt], "中止")[0]
  r.pending[.gpt] = Pending(question: q, phase: .searching)
  r.received(q)
  r.pending[.gpt]?.phase = .waiting
  let oldToken = r.pending[.gpt]!.token
  check(r.pending[.gpt]?.pastActivities.count == 1, "停止前保留本轮动态")
  r.stopJob(.gpt)
  check(r.pending.isEmpty, "停止时移除本轮动态")
  let next = r.discussion.begin([.gpt], "新一轮")[0]
  r.pending[.gpt] = Pending(question: next)
  r.report(.editing, for: .gpt, token: oldToken)
  r.report(.waiting, for: .gpt, token: r.pending[.gpt]!.token)
  check(waitUntil { r.pending[.gpt]?.phase == .waiting } && r.pending[.gpt]?.pastActivities.isEmpty == true,
    "迟到的旧动态不能进入下一轮")
  r.finish(next, reply: "完成")
  groups.forget(r.id)
}

do {
  let r = Room(independent: mockConfig)
  let next = mockPath.appendingPathComponent("stream-next")
  r.input = "STREAM_CHECK"
  r.send()
  check(waitUntil { r.pending[.gpt]?.preview == "GPT 第一段" && r.pending[.gemini]?.preview == "Gemini 第一段" },
    "首段独立可见，不展示其他消息、思考或进度说明")
  let archive = String(decoding: try JSONEncoder().encode(GroupRecord(r)), as: UTF8.self)
  var snapshot = r.discussion
  check(!archive.contains("第一段") && !snapshot.begin([.gpt], "追问")[0].prompt.contains("第一段"),
    "生成时保存与转发均不包含预览")
  try Data().write(to: next)
  check(waitUntil { Participant.allCases.allSatisfy { r.pending[$0]?.preview == $0.rawValue + " 第一段\n\n第二段" } },
    "两边都在完成前拼接后续增量并保留换行")
  try Data().write(to: releaseFile)
  check(waitUntil { r.pending.isEmpty } && r.discussion.lines.count == 3
    && r.discussion.lines.first { $0.speaker == "GPT" }?.text == "GPT 定稿"
    && r.discussion.lines.first { $0.speaker == "Gemini" }?.text == "Gemini 第一段\n\n第二段",
    "只保存一次最终回答，GPT 以完成事件的修订为准")
  for file in [next, releaseFile] { try FileManager.default.removeItem(at: file) }
  r.input = "@GPT STREAM_CHECK"
  r.send()
  check(waitUntil { r.pending[.gpt]?.preview == "GPT 第一段" }, "下一轮重新开始预览")
  let beforeStop = r.discussion.lines.count
  r.stopJob(.gpt)
  RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.16))
  check(r.pending.isEmpty && r.discussion.lines.count == beforeStop, "中途停止不会把半段正文当作回答")
}

do {
  let r = Room(independent: IndependentConfig(
    directory: mockPath, gpt: fakeOption, gemini: fakeOption, additional: [mockPath.deletingLastPathComponent()]))
  groups.select(r)
  r.input = "MODEL_SWITCH"
  r.send()
  check(waitUntil { r.sessions.count == 2 }, "切模型前的两端已送达")
  let ids = r.sessions
  r.input = "保留草稿"
  r.updateModels(gpt: cliGPT[0], gemini: nil)
  check(r.independent.gemini == fakeOption && r.pending.values.allSatisfy { $0.setting == fakeOption.detail },
        "调整一侧不改变另一侧或运行中的模型")
  r.updateModels(gpt: nil, gemini: cliGemini[0])
  check(r.input == "保留草稿" && r.sessions == ids && r.independent.additional == [mockPath.deletingLastPathComponent()],
        "保留原会话、文件夹和草稿")
  try Data().write(to: releaseFile)
  check(waitUntil { r.pending.isEmpty } && r.discussion.lines.suffix(2).allSatisfy { $0.setting == fakeOption.detail },
        "切换前发送的回答仍显示原模型")
  groups.io.sync {}
  let saved = try groups.storage.read(r.id).restored()
  check(saved.independent.gpt == cliGPT[0] && saved.independent.gemini == cliGemini[0] && saved.sessions == ids,
        "切换后的两端配置随群聊保存")
  for i in 0...1 {
    if i == 1 { saved.updateModels(gpt: cliGPT[i], gemini: cliGemini[i]) }
    saved.input = "继续"
    saved.send()
    check(waitUntil { saved.pending.isEmpty } && saved.sessions == ids, "切换型号或强度后原会话继续")
    let gpt = try String(contentsOf: mockPath.appendingPathComponent("GPT.config"), encoding: .utf8)
    let gem = try String(contentsOf: mockPath.appendingPathComponent("Gemini.config"), encoding: .utf8)
    check(gpt == cliGPT[i].key && gem == cliGemini[i].id, "GPT 逐轮传强度，Gemini 切换对应的模型 ID")
    let replies = saved.discussion.lines.suffix(2)
    check(replies.contains { $0.setting == cliGPT[i].detail } && replies.contains { $0.setting == cliGemini[i].detail },
          "回答显示对应轮的配置")
  }
  try FileManager.default.removeItem(at: releaseFile)
}

let double = Room(independent: mockConfig)
groups.select(double)
menuBuildCount = 0
double.input = "DOUBLE"
double.send()
check(waitUntil { double.sessions.count == 2 }, "双问送达")
check(waitUntil { double.pending[.gpt]?.phase == .running && double.pending[.gemini]?.phase == .writing }, "两端运行阶段独立")
check(double.discussion.lines.count == 1 && double.discussion.lines[0].report == nil, "中间事件不合并进消息")
check(double.pending[.gpt]?.pastActivities.map(\.phase) == [.searching]
  && double.pending[.gemini]?.pastActivities.map(\.phase) == [.reading],
  "两端只显示本轮活动，不重复显示当前动作，忽略无关会话和无类型的工具增量")
let liveArchive = String(decoding: try JSONEncoder().encode(GroupRecord(double)), as: UTF8.self)
check(!["PRIVATE_TOOL_DETAIL", "读取文件", "搜索", "pastActivities"].contains(where: liveArchive.contains)
  && GroupRecord(double).restored().pending.isEmpty, "运行时保存不包含活动，重开无临时列表")
let otherRoom = Room(independent: mockConfig)
otherRoom.input = "另一条对话的草稿"
groups.select(otherRoom)
check(groups.rooms[double.id] === double && double.pending.count == 2, "切换时保留运行中的对话")
try Data().write(to: releaseFile)
check(waitUntil { double.pending.isEmpty }, "双问返回")
print("Double question menu rebuilds", menuBuildCount)
check(menuBuildCount == 0, "双问无需重建菜单")
check(
  groups.active === otherRoom && otherRoom.discussion.lines.isEmpty
    && otherRoom.input == "另一条对话的草稿", "后台完成不会抢焦点或串消息")
check(waitUntil { groups.rooms[double.id] == nil }, "已保存的非活动对话释放内存")
groups.open(double.id)
check(
  waitUntil { groups.active?.id == double.id } && groups.active?.discussion.lines.count == 3,
  "切回对话后恢复双问")
let measured = groups.active!.discussion.lines
let gStats = measured.first(where: { $0.speaker == "GPT" })?.report
let mStats = measured.first(where: { $0.speaker == "Gemini" })?.report
check((gStats?.seconds ?? 0) > 0 && (mStats?.seconds ?? 0) > 0, "恢复两端独立的耗时")
check(gStats?.context?.used == 19052 && gStats?.context?.capacity == 258400, "只用最新调用，忽略其他会话")
check(gStats?.context?.cached == 18432 && gStats?.context?.output == 410 && gStats?.context?.reasoning == 161, "用量详情")
check(mStats?.context?.used == 13484 && mStats?.context?.capacity == 1048576 && mStats?.context?.input == nil, "ACP 窗口独立")
var later = groups.active!.discussion
let updateText = later.begin(Participant.allCases, "继续")[0].body
check(!["258400", "13484", "读取文件", "搜索", "PRIVATE_TOOL_DETAIL"].contains(where: updateText.contains),
  "运行信息不会转发")
let older = Room(independent: mockConfig)
older.lastActivity = Date.distantPast
older.input = "测试旧窗口"
groups.select(older)
groups.rename(older, to: "  重命名  ")
groups.open(double.id)
groups.io.sync {}
let reopened = try groups.storage.read(older.id).restored()
check(
  groups.entries[older.id]!.date < groups.entries[double.id]!.date
    && reopened.lastActivity == older.lastActivity, "关闭与恢复不改变排序")
check(try groups.storage.read(double.id).discussion.lines.count == 3, "菜单未刷新时仍持久化回复")

check(reopened.customTitle == "重命名", "自定义标题重启后仍在")
check(waitUntil { groups.rooms[older.id] == nil }, "切换保存草稿")
groups.open(older.id)
groups.open(double.id)
groups.io.sync {}
RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.04))
check(groups.active?.id == double.id, "快速切换时旧的异步读取结果不能抢回窗口")
groups.open(older.id)
groups.forget(older.id)
groups.io.sync {}
RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.04))
check(
  groups.active?.id == double.id && groups.entries[older.id] == nil
    && !FileManager.default.fileExists(atPath: groups.storage.file(older.id).path), "读取过程中删除不会复活")
let legacy = try JSONEncoder().encode(GroupRecord(double))
check(
  try JSONDecoder().decode(GroupRecord.self, from: legacy).restored().customTitle == nil,
  "旧版记录无需自定义标题")
controls.rebuildMenu()
let standbyRoom = makeRoom()
groups.select(standbyRoom)

for author in Participant.allCases {
  let other = author.peer
  let r = Room(independent: mockConfig)
  let challenge =
    UUID().uuidString + "\n" + String(repeating: "一段内容\n", count: 2300) + UUID().uuidString
  let source = DiscussionLine(author.rawValue, challenge)
  r.discussion.lines.append(source)
  r.input = "@" + other.rawValue + " 你怎么看？"
  r.send()
  let carried = r.discussion.lines.last!.id
  check(waitUntil { r.pending.isEmpty }, "对端完成")
  let body = try String(contentsOf: base.appendingPathComponent(other.rawValue), encoding: .utf8)
  let full =
    "【" + author.rawValue + "】\n> " + challenge.replacingOccurrences(of: "\n", with: "\n> ")
  check(body.contains(full), "接收进程实际读到对方整条回复")
  let receipt = r.receipt(for: r.discussion.lines[0])
  check(
    receipt?.confirmed == true && receipt?.target == other && receipt?.questionID == carried,
    "对应问题已获得回复")
  print(author.rawValue, "→", other.rawValue, "full multiline message verified")
}
for participant in Participant.allCases {
  let r = Room(independent: mockConfig)
  groups.select(r)
  r.input = "@" + participant.rawValue + " 第一问"
  r.send()
  check(waitUntil { r.pending.isEmpty && r.sessions[participant] != nil }, "首次接收")
  let targetFile = base.appendingPathComponent(participant.rawValue)
  let initial = try String(contentsOf: targetFile, encoding: .utf8)
  let sent = r.discussion.lines[0].addedAt!
  check(initial.contains("群聊") && initial.hasSuffix("【第 1 轮 · 我 · \(Question.timestamp(sent))】\n第一问") && !initial.contains("【讨论 "), "CLI 首问带背景，不带定位码")
  let archivedFile = base.appendingPathComponent("archived-threads")
  if participant == .gpt {
    let archived = (try? String(contentsOf: archivedFile, encoding: .utf8)) ?? ""
    check(archived.contains(r.sessions[.gpt]!), "GPT 回答结束后自动归档，不在 Codex 侧栏展示")
  }
  groups.select(standbyRoom)
  check(waitUntil { groups.rooms[r.id] == nil }, "切走释放已完成对话")
  groups.open(r.id)
  check(waitUntil { groups.active?.id == r.id }, "切回已完成的对话")
  let resumed = groups.active!
  resumed.input = "@" + participant.rawValue + " 继续"
  resumed.send()
  check(waitUntil { resumed.pending.isEmpty && resumed.discussion.lines.count == 4 }, "恢复原会话继续提问")
  if participant == .gpt {
    let archived = (try? String(contentsOf: archivedFile, encoding: .utf8)) ?? ""
    check(archived.contains(resumed.sessions[.gpt]!), "GPT 续聊结束后再次自动归档")
  }
  let continued = resumed.discussion.lines[2].addedAt!
  check(try String(contentsOf: targetFile, encoding: .utf8) == "【第 2 轮 · 我 · \(Question.timestamp(continued))】\n继续", "CLI 恢复后轮次连续，带本轮时间且不重复历史")
}
do {
  let r = Room(independent: mockConfig)
  groups.select(r)
  let original = UUID().uuidString
  r.sessions[.gpt] = original
  let lock = base.appendingPathComponent("writer-busy")
  try Data().write(to: lock)
  defer { try? FileManager.default.removeItem(at: lock) }
  r.input = "@GPT 锁定自动分支"
  r.send()
  check(waitUntil { r.pending.isEmpty && r.discussion.lines.count == 2 }, "GPT 原对话被占用时默认自动分支并完成回复")
  check(r.sessions[.gpt] != nil && r.sessions[.gpt] != original, "自动分支切换到新会话")
  check(try String(contentsOf: base.appendingPathComponent("fork-parent"), encoding: .utf8) == original, "自动分支基于原会话创建")
  check(r.notice.contains("自动转到新分支"), "自动分支后给出明确提示")
  let archived = (try? String(contentsOf: base.appendingPathComponent("archived-threads"), encoding: .utf8)) ?? ""
  check(archived.contains(r.sessions[.gpt]!), "自动分支的新会话结束后同样归档")
}
for model in Participant.allCases {
  for fork in [false, true] {
    let r = Room(independent: mockConfig)
    groups.select(r)
    let original = UUID().uuidString
    r.sessions[model] = original
    let lock = base.appendingPathComponent("resume-fail")
    let targetFile = base.appendingPathComponent(model.rawValue)
    let peerFile = base.appendingPathComponent(model.peer.rawValue)
    try Data().write(to: lock)
    try Data().write(to: targetFile)
    r.input = "问题：\n第二行"
    r.send()
    check(waitUntil { r.pending[model]?.resumeFailure?.canFork == true && r.pending[model.peer] == nil }, "恢复被拒绝，另一方独立完成")
    check(try Data(contentsOf: targetFile).isEmpty, "无法恢复时不发送消息")
    let q = r.pending[model]!.question
    let peer = r.sessions[model.peer]
    try Data().write(to: peerFile)
    if !fork { try FileManager.default.removeItem(at: lock) }
    r.input = "保留输入"
    r.toggleSharing()
    r.updateModels(gpt: cliGPT[1], gemini: cliGemini[1])
    r.retry(model, fork: fork)
    r.retry(model, fork: !fork)
    check(waitUntil { r.pending.isEmpty }, "仅恢复失败的一方")
    check(r.discussion.lines.last?.setting == r.independent.option(model).detail,
          "重试与分支均显示重新发送时的模型")
    check(r.sessions[model] != nil && (r.sessions[model] != original) == fork, "仅分支切换会话")
    check(try String(contentsOf: targetFile, encoding: .utf8) == q.body, "保留原轮次与发送时的共享设置")
    check(try Data(contentsOf: peerFile).isEmpty && r.sessions[model.peer] == peer, "不重发给另一方")
    check(r.discussion.lines.count == 3 && r.input == "保留输入", "不重复追加问题或清空新输入")
    if fork {
      check(try String(contentsOf: base.appendingPathComponent("fork-parent"), encoding: .utf8) == original, "使用原会话创建分支")
      try FileManager.default.removeItem(at: lock)
      check(GroupRecord(r).restored().sessions[model] == r.sessions[model], "后续使用新分支")
    }
  }
}
do {
  let r = Room(independent: mockConfig)
  groups.select(r)
  r.toggleSharing()
  r.input = "@GPT PRIVATE_GPT"
  r.send()
  check(waitUntil { r.sessions[.gpt] != nil }, "关闭共享时发单问")
  let source = r.discussion.lines.last!
  r.input = "@Gemini SEPARATE"
  r.send()
  check(waitUntil { r.sessions[.gemini] != nil }, "关闭时可单独问对方")
  let endpoint = base.appendingPathComponent("Gemini")
  check(try String(contentsOf: endpoint, encoding: .utf8).withoutRelayTimes == "【第 2 轮 · 我】\nSEPARATE", "模拟 Gemini 未收到 GPT 在途问题")
  r.toggleSharing()
  try Data().write(to: releaseFile)
  check(waitUntil { r.pending.isEmpty } && !r.discussion.didReceive(source.id, .gemini), "途中开启不改请求")
  let prior = r.discussion.lines.first { $0.speaker == "GPT" }!
  r.toggleSharing()
  groups.io.sync {}
  let recovered = try groups.storage.read(r.id).restored()
  check(!recovered.discussion.sharing && recovered.sessions == r.sessions, "重开时恢复关闭状态和原会话")
  recovered.input = "BOTH_SEPARATE"
  recovered.send()
  check(waitUntil { recovered.pending.isEmpty }, "多轮各自回答")
  for model in Participant.allCases {
    let text = try String(contentsOf: base.appendingPathComponent(model.rawValue), encoding: .utf8)
    let both = recovered.discussion.lines.first { $0.turnNumber == 3 }!
    check(text == "【第 3 轮 · 我 · \(Question.timestamp(both.addedAt!))】\nBOTH_SEPARATE", "两端连续多轮只读到同一问题")
  }
  check(recovered.receipt(for: prior)?.confirmed == false, "未传递的回复不亮")
  recovered.toggleSharing()
  recovered.input = "@Gemini CATCH_UP"
  recovered.send()
  check(waitUntil { recovered.pending.isEmpty }, "重新开启后完成追问")
  let received = try String(contentsOf: endpoint, encoding: .utf8)
  check(received.contains("【第 1 轮 · 我的原问题 · \(Question.timestamp(source.addedAt!))】")
    && received.contains("【第 1 轮 · GPT · \(Question.timestamp(prior.addedAt!))】"), "重开后补发保留原始问答时间")
  let carried = received.withoutRelayTimes
  check(carried.contains("【第 1 轮 · 我的原问题】\n> @GPT PRIVATE_GPT\n【第 1 轮 · GPT】\n> REPLY")
    && carried.contains("【第 3 轮 · GPT】\n> REPLY")
    && !carried.contains("BOTH_SEPARATE") && !carried.contains("轮 · Gemini】") && !carried.contains("第 2 轮") && carried.hasSuffix("【第 4 轮 · 我】\nCATCH_UP"),
    "Gemini 实际输入包含原题和对应答案，不带自己的旧回答")
  recovered.input = "@GPT REVIEW"
  recovered.send()
  check(waitUntil { recovered.pending.isEmpty }, "另一端接回讨论")
  let reverse = try String(contentsOf: base.appendingPathComponent("GPT"), encoding: .utf8).withoutRelayTimes
  check(reverse.contains("【第 2 轮 · 我的原问题】\n> @Gemini SEPARATE\n【第 2 轮 · Gemini】\n> REPLY")
    && reverse.contains("【第 3 轮 · Gemini】\n> REPLY")
    && reverse.contains("【第 4 轮 · 我的原问题】\n> @Gemini CATCH_UP\n【第 4 轮 · Gemini】\n> REPLY")
    && !reverse.contains("PRIVATE_GPT") && !reverse.contains("BOTH_SEPARATE") && reverse.hasSuffix("【第 5 轮 · 我】\nREVIEW"),
    "GPT 实际输入按提问顺序补齐，追问不嵌套旧记录")
  check(recovered.receipt(for: prior)?.confirmed == true, "补齐后点亮")
  try FileManager.default.removeItem(at: releaseFile)
}
do {
  let r = Room(independent: mockConfig)
  groups.select(r)
  let pasteboard = NSPasteboard.withUniqueName()
  defer { pasteboard.releaseGlobally() }
  pasteboard.setString("保留文字", forType: .string)
  check(!r.pasteAttachments(pasteboard) && r.attachments.isEmpty, "普通文字走原输入框")
  let doc = base.standardizedFileURL.appendingPathComponent("带 空格.pdf")
  let doc2 = base.standardizedFileURL.appendingPathComponent("笔记.md")
  try Data().write(to: doc)
  try Data().write(to: doc2)
  pasteboard.clearContents()
  pasteboard.writeObjects([doc, doc2].map { url in
    let item = NSPasteboardItem()
    item.setString(url.absoluteString, forType: .fileURL)
    return item
  })
  check(r.pasteAttachments(pasteboard) && r.attachments == [doc, doc2], "Finder 批量粘贴")
  r.removeAttachment(doc2)
  check(FileManager.default.fileExists(atPath: doc2.path), "移除附件不删除原件")
  let dropped = NSItemProvider(object: doc2 as NSURL)
  check(r.dropAttachments([dropped]) && !r.canSend, "拖动文件等待解析")
  check(waitUntil { r.loadingFiles == 0 } && r.attachments == [doc,doc2], "拖动得到原文件")
  let icon = NSImage(systemSymbolName:"paperclip",accessibilityDescription:nil)!
  pasteboard.clearContents()
  pasteboard.setData(icon.tiffRepresentation!, forType: .tiff)
  check(r.pasteAttachments(pasteboard) && r.attachments.count == 3, "截图粘贴")
  let image = r.attachments[2]
  check(imagePreview(image,pixels:32) != nil, "截图可解码")
  check(GroupRecord(r).restored().attachments == r.attachments, "恢复未发附件")
  check(r.canSend && r.recipients.count == 2, "可仅发附件")
  r.input = "请看附件"
  try Data().write(to: releaseFile)
  r.send()
  check(waitUntil { r.pending.isEmpty } && r.discussion.lines.count == 3, "带附件双问")
  for model in Participant.allCases {
    let payload = try Data(contentsOf:base.appendingPathComponent(model.rawValue + ".parts"))
    let parts = try JSONSerialization.jsonObject(with:payload) as! [JSON]
    check(parts.count == 2 && (parts[0]["text"] as? String)?.contains(doc.path) == true, "文档路径与图片分开")
    if model == .gpt {
      check(parts[1]["type"] as? String == "localImage" && parts[1]["path"] as? String == image.path, "GPT 图片输入")
    } else {
      let bytes = Data(base64Encoded: parts[1]["data"] as? String ?? "")
      check(parts[1]["type"] as? String == "image" && bytes.flatMap { NSImage(data:$0) } != nil, "Gemini 图片可解码")
    }
  }
  check(r.attachments.isEmpty && r.discussion.lines[0].files == [doc,doc2,image], "附件只绑定当前问题")
  var paired = Discussion([])
  let question = paired.begin([.gpt], "请看", files: [image,doc])[0]
  check(question.prompt.contains(image.path) && question.images.isEmpty,"配对使用路径")
  paired.accept(question,reply:"回复")
  paired.sharing = false
  let isolated = paired.begin([.gemini],"第二问")[0]
  check(isolated.body.withoutRelayTimes == "【第 2 轮 · 我】\n第二问" && isolated.images.isEmpty, "关闭共享隔离旧附件")
  paired.accept(isolated, reply:"回答")
  paired.sharing = true
  check(paired.begin([.gemini],"继续")[0].body.contains(doc.path),"重新开启补充文件引用")
  groups.forget(r.id)
  check(!FileManager.default.fileExists(atPath: image.path) && FileManager.default.fileExists(atPath: doc.path), "删除群聊清理粘贴图片并保留原文档")
  try FileManager.default.removeItem(at: releaseFile)
}
do {
  let raw: JSON = ["rawInput": ["CommandLine": "private-command"]]
  let once: JSON = ["kind": "allow_once", "optionId": "yes"]
  let always: JSON = ["kind": "allow_always", "optionId": "yes"]
  check(ToolPermission(raw, options: [always]) == nil, "不能用永久授权替代单次授权")
  check(ToolPermission(raw, options: [always, once]) == nil, "重复授权 ID 不接受")
  check(ToolPermission([:], options: [once]) == nil, "缺失操作详情不放行")
  try Data().write(to: releaseFile)
  for name in ["OK", "NO", "STOP"] {
    let r = Room(independent: mockConfig)
    r.input = "@Gemini PERMISSION_" + name
    r.send()
    check(waitUntil { r.waitingForChoice == .gemini }, "Gemini 在当前会话等待权限确认")
    let req = r.pending[.gemini]!.choice!
    let perm = req.prompt.permission!
    check(perm.action.contains("python3") && perm.allow == "yes", "取得同一工具的详情和单次选项")
    check(r.discussion.lines.count == 1 && r.sessions[.gemini] != nil, "权限请求不混入讨论")
    if name == "OK" { r.respond(.gemini, req, [perm.allow]) }
    else { r.skipQuestion(.gemini, req) }
    if name == "STOP" {
      check(waitUntil { r.pending[.gemini]?.paused?.contains("拒绝") == true }, "拒绝后无回答明确说明原因")
      r.skip(.gemini)
    } else {
      check(waitUntil { r.pending.isEmpty } && r.discussion.lines.last?.text == "REPLY", "允许或拒绝后可继续")
    }
    let saved = try JSONEncoder().encode(GroupRecord(r))
    check(!String(decoding: saved, as: UTF8.self).contains("python3"), "权限参数不存入聊天")
    groups.forget(r.id)
  }
  try FileManager.default.removeItem(at: releaseFile)
}
do {
  let r = Room(independent: mockConfig)
  groups.select(r)
  try Data().write(to: releaseFile)
  r.input = "CODEX_CHECK PERMISSION_NO"
  r.send()
  func nextApproval(_ old: ChoiceWait? = nil) -> ChoiceWait {
    check(waitUntil {
      guard let req = r.pending[.gpt]?.choice else { return false }
      return req !== old && req.prompt.permission != nil
    }, "收到当前 GPT 审批")
    return r.pending[.gpt]!.choice!
  }
  let first = nextApproval()
  check(waitUntil { r.pending[.gemini]?.choice != nil }, "两个模型同时请求授权")
  let other = r.pending[.gemini]!.choice!
  let command = first.prompt.permission!
  check(command.action.contains("gpt-only") && command.sessionChoice == nil, "命令只显示允许的选项")
  r.respond(.gemini, first, [command.allow])
  check(r.pending[.gemini]?.choice === other, "GPT 不能授权 Gemini")
  r.skipQuestion(.gemini, other)
  check(r.pending[.gpt]?.choice === first, "拒绝 Gemini 不会影响 GPT")
  r.respond(.gpt, first, [command.allow])
  let patch = nextApproval(first)
  let change = patch.prompt.permission!.action
  check(change.contains("updated.txt") && change.contains("+after") && !change.contains("old.txt"),
        "文件审批使用同一项最新差异")
  r.respond(.gpt, first, [command.allow])
  check(r.pending[.gpt]?.choice === patch, "过期按钮不影响新审批")
  r.skipQuestion(.gpt, patch)
  let rights = nextApproval(patch)
  let grant = rights.prompt.permission!
  check(grant.action.contains("/tmp/sample") && grant.action.contains("访问网络") && grant.allowTitle == "仅本轮",
        "明确授权范围")
  r.respond(.gpt, rights, [grant.allow])
  let reject = nextApproval(rights)
  r.skipQuestion(.gpt, reject)
  let session = nextApproval(reject)
  r.respond(.gpt, session, [session.prompt.permission!.sessionChoice!])
  check(waitUntil { r.pending.isEmpty } && r.discussion.lines.count == 3, "双端审批后各自继续")
  let saved = try JSONEncoder().encode(GroupRecord(r))
  check(!String(decoding: saved, as: UTF8.self).contains("gpt-only"), "命令内容不写入群聊")
  groups.forget(r.id)
  try FileManager.default.removeItem(at: releaseFile)
}
do {
  let r = Room(independent: mockConfig)
  groups.select(r)
  r.input = "@GPT CODEX_CANCEL"
  r.send()
  check(waitUntil { r.waitingForChoice == .gpt }, "等待仅能取消的命令")
  let req = r.pending[.gpt]!.choice!
  check(req.prompt.permission?.rejectTitle == "拒绝并结束本轮", "取消会结束本轮时明确提示")
  r.skipQuestion(.gpt, req)
  check(waitUntil { r.pending.isEmpty } && r.notice.contains("GPT 本轮已结束"), "明确拒绝后不误报暂停")
  r.input = "下一题"
  check(r.canSend, "拒绝后可直接继续")
  groups.forget(r.id)
}
do {
  let r = Room(independent: mockConfig)
  groups.select(r)
  let icon = NSImage(systemSymbolName: "paperclip", accessibilityDescription: nil)!
  let png = NSBitmapImageRep(data: icon.tiffRepresentation!)!.representation(using: .png, properties: [:])!
  let file = base.standardizedFileURL.appendingPathComponent("GPT image.png")
  try png.write(to: file)
  try png.base64EncodedString().write(to: base.standardizedFileURL.appendingPathComponent("image64"), atomically: true, encoding: .utf8)
  let pdf = base.standardizedFileURL.appendingPathComponent("Gemini.pdf")
  let csv = base.standardizedFileURL.appendingPathComponent("data.csv")
  try Data().write(to: pdf)
  try Data().write(to: csv)
  r.input = "RETURN_FILES"
  r.send()
  check(waitUntil { r.pending[.gemini]?.phase == .waiting && r.pending[.gpt]?.phase == .running },
    "Gemini 已写入请求时结束发送状态")
  check(r.sessions[.gemini] == nil, "等待首个事件时不提前确认送达")
  try Data().write(to: releaseFile)
  check(waitUntil { r.pending.isEmpty }, "纯附件也可完成回复")
  let rows = ResponseGroup.make(r.discussion.lines)
  let a = rows.last?.answer(.gpt)?.files ?? []
  let b = rows.last?.answer(.gemini)?.files ?? []
  check(a.map(\.path) == [file.path, csv.path], "GPT 生成图与文字链接去重，忽略其他轮")
  check(b.count == 2 && b.last?.path == pdf.path && imagePreview(b[0], pixels: 16) != nil,
    "Gemini 图片与文件仅来自本轮回复，不读思考和其他会话")
  check(rows.last?.answer(.gemini)?.text == "" && r.discussion.lines[0].files == nil,
    "无文字附件不串到用户问题")
  let restored = GroupRecord(r).restored()
  check(restored.discussion.lines.last?.files == r.discussion.lines.last?.files, "恢复后附件仍对应原回复")
  var files = ReplyFiles()
  files.gemini(["type": "image", "mimeType": "image/png", "data": "invalid"])
  files.gemini(["type": "resource_link", "uri": "https://example.org/a.pdf"])
  files.codex(["type": "imageGeneration", "status": "failed", "savedPath": file.path])
  check(files.resolve("[站外](https://example.org/test.pdf) [缺失](no.pdf)", room: r.id, roots: [base]).isEmpty,
    "忽略无效附件、网页与缺失路径")
  files.codex(["type": "imageGeneration", "status": "completed", "result": png.base64EncodedString()])
  let local = files.resolve("[本机](\(file.absoluteString))\n`\(pdf.path)`", room: r.id)
  check(local.count == 3 && imagePreview(local[0], pixels: 16) != nil && local.last?.path == pdf.path,
    "GPT 内嵌图、文件 URL 和本机路径")
  groups.forget(r.id)
  check(!readableFile(local[0]) && readableFile(file) && readableFile(pdf), "清理生成副本保留原件")
  try FileManager.default.removeItem(at: releaseFile)
}

// The CLI fixture returns a delta for GPT and a repeated prefix for Gemini.
do {
  let r = Room(independent: mockConfig)
  groups.select(r)
  try Data().write(to: releaseFile)
  r.input = "TASK"
  r.send()
  check(waitUntil { r.pending.isEmpty }, "定时任务原回答")
  let question = r.discussion.lines[0]
  let g = r.discussion.lines.first { $0.speaker == "GPT" }!
  let m = r.discussion.lines.first { $0.speaker == "Gemini" }!
  let sessions = r.sessions
  r.input = "LATER"
  r.send()
  check(waitUntil { r.pending.isEmpty } && r.discussion.didReceive(g.id, .gemini), "中途继续聊天和送达")
  r.input = "尚未发出"
  r.scheduleFollowUp(g, at: Date().addingTimeInterval(300))
  r.scheduleFollowUp(g, at: Date().addingTimeInterval(600))
  r.scheduleFollowUp(m, at: Date().addingTimeInterval(300))
  check(r.followUps.count == 2, "同一个回答只保留一个闹钟")
  r.cancelFollowUp(m.id)
  groups.io.sync {}
  let record = try groups.storage.read(r.id)
  check(record.followUps?.count == 1 && record.followUps?.first?.answer == g.id, "取消跟进后存盘")
  let other = Room(independent: mockConfig)
  groups.select(other)
  other.input = "保留焦点"
  groups.io.sync {}
  check(groups.rooms[r.id] === r, "等待期间保留非前台对话")
  // Simulate a fresh launch with a missed deadline, using the real loader.
  r.followUpTimer?.invalidate()
  let resumed = Room(independent: mockConfig)
  resumed.discussion = record.discussion
  resumed.sessions = record.sessions
  resumed.input = record.draft
  resumed.followUps = [FollowUp(answer: g.id, model: .gpt, session: sessions[.gpt]!, due: .distantPast)]
  try groups.storage.save(GroupRecord(resumed))
  groups.forget(r.id)
  try FileManager.default.removeItem(at: releaseFile)
  groups.load()
  check(waitUntil { groups.rooms[resumed.id]?.pending[.gpt]?.phase == .running }, "重启后恢复过期的一次跟进")
  let live = groups.rooms[resumed.id]!
  let inFlight = try groups.storage.read(live.id)
  check(inFlight.followUps == nil && inFlight.interrupted == [.gpt], "发送前移除闹钟，异常中断不重试")
  let inflightRows = ResponseGroup.make(live.discussion.lines, pending: live.pending)
  check(inflightRows[1].waiting[.gpt] != nil && inflightRows[1].answer(.gpt)?.id == g.id, "保留原回答并显示进度")
  live.updateModels(gpt: cliGPT[1], gemini: cliGemini[1])
  live.scheduleFollowUp(m, at: Date().addingTimeInterval(0.05))
  check(waitUntil { live.pending[.gemini]?.phase == .writing }, "两边定时跟进互不阻塞")
  for model in Participant.allCases {
    let body = try String(contentsOf: base.appendingPathComponent(model.rawValue), encoding: .utf8)
    check(body.hasPrefix("【第 1 轮 · 定时跟进】\n原提问时间：\(Question.timestamp(question.addedAt!))\n本次检查时间：") && !body.contains("LATER") && !body.contains("REPLY"),
      "跟进只回原会话，不拼接后续的聊天记录")
  }
  try Data().write(to: releaseFile)
  check(waitUntil { live.pending.isEmpty && groups.rooms[live.id] == nil }, "后台跟进完成后释放房间")
  check(groups.active === other && other.input == "保留焦点", "不抢焦点")
  groups.open(live.id)
  check(waitUntil { groups.active?.id == live.id }, "能打开后台跟进的会话")
  let current = groups.active!
  check(current.input == "尚未发出" && current.sessions == sessions && current.followUps.isEmpty, "恢复原会话、保留输入")
  check(current.discussion.unreadFollowUps == [question.id] && groups.entries[current.id]?.hasUpdate == true,
    "旧问题收到两条补充，只提示一次并指向原轮")
  let rows = ResponseGroup.make(current.discussion.lines)
  check(rows.count == 4 && rows[1].id == .replies(question.id) && rows[1].models.count == 2, "补充不新增问题或覆盖另一列")
  let plus = rows[1].additions[.gpt]![0]
  check(plus.setting == fakeOption.detail && rows[1].additions[.gemini]?.first?.setting == cliGemini[1].detail,
        "运行中的跟进保留原设置，后启动的跟进使用新设置")
  check(plus.text == "NEW_GPT" && rows[1].additions[.gemini]?.first?.text == "NEW_GEMINI", "每侧只追加新内容")
  check(current.receipt(for: plus)?.confirmed == false, "旧回复已送达不代表补充也送达")
  var trial = current.discussion
  trial.sharing = false
  let privateQ = trial.begin([.gemini], "PRIVATE")[0]
  check(!privateQ.body.contains("NEW_GPT"), "关闭共享时不发送补充")
  trial.accept(privateQ, reply: "ok")
  trial.sharing = true
  let shared = trial.begin([.gemini], "REVIEW")[0]
  check(shared.body.contains("【第 1 轮 · GPT 补充 · \(Question.timestamp(plus.addedAt!))】\n> NEW_GPT") && !shared.body.contains("NEW_GEMINI")
    && !shared.shared.contains(g.id) && shared.body.withoutRelayTimes.hasSuffix("【第 4 轮 · 我】\nREVIEW"), "按原轮次只转新增，跟进不消耗轮次")
  trial.accept(shared, reply: "ok")
  check(trial.didReceive(plus.id, .gemini) && !trial.begin([.gemini], "OTHER")[0].body.contains("NEW_GPT"), "补充只传一次")
  let sample = FollowUp(answer: g.id, model: .gpt, session: sessions[.gpt]!, due: Date())
  let q = sample.request(in: current.discussion)!
  for reply in [FollowUp.unchanged, "NEW_GPT", "REPLY\n\nNEW_GPT"] {
    var d = current.discussion
    d.accept(q, reply: reply)
    check(d.lines.count == current.discussion.lines.count, "没有新结论不添加重复回答")
  }
  current.input = "@GPT BUSY"
  try FileManager.default.removeItem(at: releaseFile)
  current.send()
  let existing = current.pending[.gpt]?.token
  current.scheduleFollowUp(g, at: Date())
  check(waitUntil { current.pending[.gpt]?.phase == .running } && current.pending[.gpt]?.token == existing
    && current.followUps.count == 1, "忙时等待不抢占")
  try Data().write(to: releaseFile)
  check(waitUntil { current.followUps.isEmpty && current.pending.isEmpty }, "空闲后执行")
  current.scheduleFollowUp(g, at: Date())
  current.sessions[.gpt] = UUID().uuidString
  check(waitUntil { current.followUps.isEmpty } && current.notice.contains("原会话已变更") && current.pending.isEmpty, "会话变更不误发")
  current.scheduleFollowUp(m, at: Date())
  groups.forget(current.id)
  check(current.followUps.isEmpty && current.followUpTimer?.isValid != true, "删除会话同时取消跟进")
  try FileManager.default.removeItem(at: releaseFile)
}
do {
  let idle = Room(independent: IndependentConfig(directory: testRoot, gpt: cliGPT[0], gemini: cliGemini[0]))
  idle.input = "待改模型的对话"
  groups.select(idle)
  let other = Room(independent: IndependentConfig(directory: testRoot, gpt: cliGPT[0], gemini: cliGemini[0]))
  other.input = "当前对话"
  groups.select(other)
  check(waitUntil { groups.rooms[idle.id] == nil }, "切换后后台对话从内存释放")
  let before = try groups.config(for: idle.id)
  check(before.gpt.key == cliGPT[0].key && before.gemini.key == cliGemini[0].key && groups.rooms[idle.id] == nil,
    "读取未加载对话的模型设置不占用内存")
  groups.updateModels(idle.id, gpt: cliGPT[1], gemini: cliGemini[1])
  let after = try groups.config(for: idle.id)
  check(after.gpt.key == cliGPT[1].key && after.gemini.key == cliGemini[1].key && groups.rooms[idle.id] == nil,
    "修改未加载对话的模型设置直接落盘")
  groups.open(idle.id)
  check(waitUntil { groups.active?.id == idle.id }, "重新打开已改模型的对话")
  check(groups.active?.independent.gpt.key == cliGPT[1].key && groups.active?.independent.gemini.key == cliGemini[1].key,
    "打开后保留修改的模型与思考强度")
  groups.updateModels(idle.id, gpt: cliGPT[0], gemini: nil)
  check(groups.active?.independent.gpt.key == cliGPT[0].key && groups.active?.independent.gemini.key == cliGemini[1].key,
    "已加载对话原地更新模型设置")
  groups.forget(idle.id)
  groups.forget(other.id)
}
do {
  // 1. QuestionCollapse thresholds
  check(!QuestionCollapse.shouldFold(200) && QuestionCollapse.shouldFold(320), "超长用户消息按高度触发折叠")
  check(!QuestionCollapse.likelyLong("短消息")
    && QuestionCollapse.likelyLong(String(repeating: "a", count: 300))
    && QuestionCollapse.likelyLong(Array(repeating: "行", count: 10).joined(separator: "\n")),
    "长文本或多行提问首帧即判定可折叠")

  // 2. RecentFolders record/load/limit/legacy migration
  let suite = "RelayFolders-\(UUID().uuidString)"
  let defaults = UserDefaults(suiteName: suite)!
  defer { defaults.removePersistentDomain(forName: suite) }
  let dirA = testRoot.appendingPathComponent("folderA", isDirectory: true)
  let dirB = testRoot.appendingPathComponent("folderB", isDirectory: true)
  try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
  try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
  defaults.set(dirA, forKey: "freshFolder")
  check(RecentFolders.load(defaults).map(\.path) == [dirA.standardizedFileURL.resolvingSymlinksInPath().path],
    "兼容读取旧版单目录配置")
  RecentFolders.record([dirB], in: defaults)
  check(RecentFolders.load(defaults).map(\.lastPathComponent) == ["folderB", "folderA"],
    "最近使用文件夹按最新顺序记录去重")

  // 3. Interrupted turn restore + manual resend (both GPT and Gemini, no duplicate user bubble)
  let interruptedRoom = Room(independent: IndependentConfig(directory: testRoot, gpt: cliGPT[0], gemini: cliGemini[0]))
  interruptedRoom.discussion.sharing = false
  let qs = interruptedRoom.discussion.begin([.gpt, .gemini], "原始问题", explicit: false)
  let qLine = qs[0].line
  interruptedRoom.discussion.accept(qs[1], reply: "Gemini 已先完成")
  interruptedRoom.pending[.gpt] = Pending(question: qs[0], setting: cliGPT[0].detail)
  let savedRecord = GroupRecord(interruptedRoom)
  let restored = savedRecord.restored()
  check(restored.interruptedTargets == [.gpt] && restored.notice.contains("GPT"),
    "恢复中断对话时识别未回复方")
  let reissued = restored.discussion.reissue([.gpt], for: qLine)
  check(reissued.count == 1 && reissued[0].line.id == qLine.id && reissued[0].parallel
    && !reissued[0].body.contains("群聊记录") && reissued[0].body.contains("原始问题"),
    "重发沿用原问题轮次与隔离设置，不新增重复提问")

  // Interrupted targets survive room switch & save, and dismiss persists
  let persistRoom = Room(independent: mockConfig)
  let pq = persistRoom.discussion.begin([.gpt, .gemini], "切走再切回仍可重发", explicit: false)
  persistRoom.pending[.gpt] = Pending(question: pq[0], setting: fakeOption.detail)
  let restoredPersist = GroupRecord(persistRoom).restored()
  groups.select(restoredPersist)
  let tempOther = Room(independent: mockConfig)
  tempOther.input = "临时切换"
  groups.select(tempOther)
  check(waitUntil { groups.rooms[restoredPersist.id] == nil }, "切换后卸载未重发的对话")
  groups.open(restoredPersist.id)
  check(waitUntil { groups.active?.id == restoredPersist.id }, "切回被中断的对话")
  check(groups.active?.interruptedTargets == [.gpt], "切走再切回后保留中断重发按钮")
  groups.active?.dismissInterrupted()
  groups.select(tempOther)
  check(waitUntil { groups.rooms[restoredPersist.id] == nil }, "忽略后卸载对话")
  groups.open(restoredPersist.id)
  check(waitUntil { groups.active?.id == restoredPersist.id }, "重新打开已忽略的对话")
  check(groups.active?.interruptedTargets.isEmpty == true && groups.active?.notice.isEmpty == true,
    "忽略中断提示会持久化")
  groups.forget(restoredPersist.id)
  groups.forget(tempOther.id)

  // Interleaved turn: GPT interrupted on Q1 while Gemini got explicit Q2 must not reissue Q2 to GPT
  let interleaved = Room(independent: mockConfig)
  let q1 = interleaved.discussion.begin([.gpt], "第一问只给 GPT", explicit: true)[0]
  interleaved.pending[.gpt] = Pending(question: q1, setting: fakeOption.detail)
  let q2 = interleaved.discussion.begin([.gemini], "第二问只给 Gemini", explicit: true)[0]
  interleaved.discussion.accept(q2, reply: "Gemini 答复")
  let restoredInterleaved = GroupRecord(interleaved).restored()
  check(restoredInterleaved.interruptedTargets.isEmpty, "跨轮次中断不把其他模型的提问错发给 GPT")

  // Both sides interrupted: retry Gemini first, then GPT
  try Data().write(to: releaseFile)
  defer { try? FileManager.default.removeItem(at: releaseFile) }
  let bothRoom = Room(independent: mockConfig)
  let bothQs = bothRoom.discussion.begin([.gpt, .gemini], "两边同时被打断", explicit: false)
  for q in bothQs { bothRoom.pending[q.target] = Pending(question: q, setting: cliGPT[0].detail) }
  let restoredBoth = GroupRecord(bothRoom).restored()
  check(restoredBoth.interruptedTargets == [.gpt, .gemini], "两边中断时同时保留 GPT 与 Gemini 重发项")
  groups.select(restoredBoth)
  let lineCountBefore = restoredBoth.discussion.lines.count
  restoredBoth.resendInterrupted([.gemini])
  check(restoredBoth.interruptedTargets == [.gpt] && restoredBoth.notice.contains("GPT")
    && restoredBoth.discussion.lines.count == lineCountBefore,
    "可单独重发 Gemini 且不复制用户消息")
  check(waitUntil { restoredBoth.pending[.gemini] == nil }, "重发给 Gemini 顺利收到回复")
  check(restoredBoth.discussion.lines.contains { $0.speaker == "Gemini" && $0.parallelID == bothQs[0].line.id },
    "重发回复归属原提问轮次")
  restoredBoth.resendInterrupted([.gpt])
  check(restoredBoth.interruptedTargets.isEmpty && restoredBoth.notice.isEmpty, "全部重发后清空提示")
  check(waitUntil { restoredBoth.pending[.gpt] == nil }, "重发给 GPT 顺利收到回复")
  check(restoredBoth.discussion.lines.contains { $0.speaker == "GPT" && $0.parallelID == bothQs[0].line.id },
    "GPT 重发回复归属同一提问轮次")
  groups.forget(restoredBoth.id)
}
do {
  // Double question in background: start in bg, then switch to fg before replies arrive.
  let bg = Room(independent: mockConfig)
  let fg = Room(independent: mockConfig)
  groups.select(bg)
  let dual = bg.discussion.begin(Participant.allCases, "双问测试", explicit: false)
  for q in dual { bg.pending[q.target] = Pending(question: q, setting: fakeOption.detail) }
  groups.select(fg)
  groups.isViewingOverride = { $0 === fg }
  defer { groups.isViewingOverride = nil }

  // First model finishing must NOT set unread; second finishing sets unread.
  bg.finish(dual[0], reply: "GPT 先回完")
  check(!groups.unread.contains(bg.id), "双问只完成一半时不亮未读蓝点")
  bg.finish(dual[1], reply: "Gemini 也回完")
  check(groups.unread.contains(bg.id), "双问全部完成后在后台亮起未读蓝点")

  // Selecting the unread room clears its blue unread dot.
  groups.select(bg)
  check(!groups.unread.contains(bg.id), "切回查看后清除未读蓝点")

  // Foreground room currently being viewed never gets marked unread.
  let fgQ = fg.discussion.begin([.gpt], "前台测试", explicit: true)[0]
  fg.pending[.gpt] = Pending(question: fgQ, setting: fakeOption.detail)
  fg.finish(fgQ, reply: "前台回复")
  check(!groups.unread.contains(fg.id), "正在查看当前对话时不亮未读蓝点")

  // Paused background turn marks unread, and deleting clears unread.
  groups.select(fg)
  let bgQ = bg.discussion.begin([.gpt], "暂停测试", explicit: true)[0]
  bg.pending[.gpt] = Pending(question: bgQ, setting: fakeOption.detail)
  bg.pause(.gpt, "连接断开")
  check(groups.unread.contains(bg.id), "后台任务暂停时标为未读")
  groups.forget(bg.id)
  check(!groups.unread.contains(bg.id), "删除对话同时清理未读标记")
  groups.forget(fg.id)
}
do {
  // Gemini transient Authentication required errors auto-retry with a fresh agy acp process (up to 2 retries).
  let authFile = base.appendingPathComponent("gemini-auth-fails")
  try Data().write(to: releaseFile)
  defer {
    try? FileManager.default.removeItem(at: authFile)
    try? FileManager.default.removeItem(at: releaseFile)
  }
  try "2".write(to: authFile, atomically: true, encoding: .utf8)
  let r = Room(independent: mockConfig)
  groups.select(r)
  r.input = "@Gemini 首次短暂认证失败"
  r.send()
  check(waitUntil { r.pending.isEmpty } && r.discussion.lines.last?.speaker == "Gemini",
    "Gemini 建连遇到 2 次瞬时认证失败后自动重启进程重试成功")
  let savedSession = r.sessions[.gemini]!
  try "2".write(to: authFile, atomically: true, encoding: .utf8)
  r.input = "@Gemini 续聊短暂认证失败"
  r.send()
  check(waitUntil { r.pending.isEmpty } && r.sessions[.gemini] == savedSession
    && r.discussion.lines.filter({ $0.speaker == "Gemini" }).count == 2,
    "Gemini 续聊瞬时认证失败自动重试并保留原会话不分叉")
  // Exhausting all 3 attempts pauses cleanly with a manual retry button.
  try "5".write(to: authFile, atomically: true, encoding: .utf8)
  r.input = "@Gemini 持续未登录"
  r.send()
  check(waitUntil { r.pending[.gemini]?.paused != nil }
    && r.pending[.gemini]?.resumeFailure != nil,
    "连续 3 次认证失败后暂停并提供手动重试按钮")
  groups.forget(r.id)
}
do {
  // Verify GPT follow-up turns proactively unarchive without a wasted failing thread/resume round-trip.
  let hitsFile = base.appendingPathComponent("resume-archived-hits")
  try? FileManager.default.removeItem(at: hitsFile)
  try Data().write(to: releaseFile)
  defer {
    try? FileManager.default.removeItem(at: hitsFile)
    try? FileManager.default.removeItem(at: releaseFile)
  }
  let r = Room(independent: mockConfig)
  groups.select(r)
  r.input = "@GPT 第一轮归档测试"
  r.send()
  check(waitUntil { r.pending.isEmpty && r.sessions[.gpt] != nil }, "GPT 第一轮完成并归档")
  r.input = "@GPT 第二轮主动取消归档"
  r.send()
  check(waitUntil { r.pending.isEmpty && r.discussion.lines.count == 4 }, "GPT 第二轮恢复成功")
  check(!FileManager.default.fileExists(atPath: hitsFile.path),
    "已知归档的 GPT 线程续聊前主动取消归档，不再多发一次必然失败的 thread/resume")
  groups.forget(r.id)
}
do {
  // Async UI operations on unloaded rooms never block main and persist accurately.
  let idle = Room(independent: IndependentConfig(directory: testRoot, gpt: cliGPT[0], gemini: cliGemini[0]))
  idle.input = "异步操作测试对话"
  groups.select(idle)
  let other = Room(independent: IndependentConfig(directory: testRoot, gpt: cliGPT[0], gemini: cliGemini[0]))
  other.input = "占位对话"
  groups.select(other)
  check(waitUntil { groups.rooms[idle.id] == nil }, "异步测试前置：后台对话已释放")

  var loadedConfig: IndependentConfig?
  groups.loadConfig(for: idle.id) { result in
    if case .success(let cfg) = result { loadedConfig = cfg }
  }
  check(waitUntil { loadedConfig != nil } && loadedConfig?.gpt.key == cliGPT[0].key,
    "loadConfig 异步读取未加载对话的模型配置")

  var renamed = false
  groups.renameAsync(idle.id, to: "新异步标题") { ok in renamed = ok }
  check(groups.entries[idle.id]?.title == "新异步标题", "renameAsync 立即乐观更新侧栏标题")
  check(waitUntil { renamed } && groups.rooms[idle.id] == nil, "renameAsync 异步落盘且不加载内存")

  var archived = false
  groups.setArchivedAsync(idle.id, true) { ok in archived = ok }
  check(groups.entries[idle.id]?.archived == true, "setArchivedAsync 立即乐观更新归档状态")
  check(waitUntil { archived }, "setArchivedAsync 异步落盘成功")

  var modelsUpdated = false
  groups.updateModelsAsync(idle.id, gpt: cliGPT[1], gemini: cliGemini[1]) { ok in modelsUpdated = ok }
  check(waitUntil { modelsUpdated }, "updateModelsAsync 异步更新模型设置")
  let verified = try groups.config(for: idle.id)
  check(verified.gpt.key == cliGPT[1].key && verified.gemini.key == cliGemini[1].key,
    "updateModelsAsync 落盘值正确")

  var forgotten = false
  let archivePath = groups.storage.file(idle.id).path
  groups.forgetAsync(idle.id) { ok in forgotten = ok }
  check(groups.entries[idle.id] == nil, "forgetAsync 立即从侧栏移除")
  check(waitUntil { forgotten } && !FileManager.default.fileExists(atPath: archivePath),
    "forgetAsync 异步删除磁盘记录")
  groups.forget(other.id)
}
do {
  // Codex request_user_input_async and send_message_to_user_async end-to-end flows.
  try Data().write(to: releaseFile)
  let steerFile = base.appendingPathComponent("GPT.steer")
  try? FileManager.default.removeItem(at: steerFile)
  let r = Room(independent: mockConfig)
  groups.select(r)

  // 1. Answered while turn is still running -> turn/steer succeeds and records choice.
  r.input = "@GPT ASYNC_STEER"
  r.send()
  check(waitUntil { r.waitingForChoice == .gpt && r.activeChoice(for: .gpt)?.isAsync == true },
    "运行中收到 Codex 异步提问卡片")
  let q1 = r.activeChoice(for: .gpt)!
  check(q1.prompt.question == "清理范围？" && q1.prompt.options == ["清理 14 个", "全部 15 个"],
    "异步提问标题与选项完整")
  r.respond(.gpt, q1, ["清理 14 个"])
  check(waitUntil { r.pending.isEmpty && r.waitingForChoice == nil }, "turn/steer 送达后本轮正常完成")
  check((try? String(contentsOf: steerFile, encoding: .utf8)) == "清理 14 个", "通过 turn/steer 传回所选答案")
  check(r.discussion.lines.last?.text == "已按选择处理：清理 14 个", "本轮最终回复体现 steer 结果")
  check(r.discussion.lines.contains { $0.choiceFor != nil && $0.speaker == "我" && $0.text == "清理 14 个" },
    "steer 成功后记录追问和选择")

  // 2. Answered while running, but turn/steer is rejected -> automatically falls back to next turn.
  r.input = "@GPT ASYNC_STEER_REJECT"
  r.send()
  check(waitUntil { r.activeChoice(for: .gpt)?.prompt.question == "确认方案？" }, "收到待降级异步提问")
  r.respond(.gpt, r.activeChoice(for: .gpt)!, ["方案 B"])
  check(waitUntil {
    r.pending.isEmpty && r.discussion.lines.contains { $0.speaker == "GPT" && $0.text == "本轮先总结" }
      && r.discussion.lines.contains { $0.speaker == "我" && $0.text == "@GPT 方案 B" }
      && r.discussion.lines.last?.text == "REPLY"
  }, "turn/steer 被拒后在本轮结束时自动补发新一轮回复")

  // 3. Turn completes BEFORE user answers (multi-question) -> card stays visible, answering preserves draft.
  r.input = "@GPT ASYNC_AFTER_DONE"
  r.send()
  check(waitUntil { r.pending.isEmpty && r.discussion.lines.last?.text == "清单已整理好，等你确认。" },
    "最终回复不被前面的异步提问覆盖")
  check(r.waitingForChoice == .gpt && r.pendingChoiceCount == 2, "轮次结束后未答异步提问卡仍保留")
  r.input = "我的未发草稿"
  let firstAsync = r.activeChoice(for: .gpt)!
  check(firstAsync.prompt.question == "先选删除数量", "先展示第一题")
  r.respond(.gpt, firstAsync, ["清理 14 个"])
  check(r.pendingChoiceCount == 1 && r.activeChoice(for: .gpt)?.prompt.question == "是否保留清单"
    && r.pending.isEmpty, "多题依次作答，未全部答完前不发送")
  r.respond(.gpt, r.activeChoice(for: .gpt)!, ["保留"])
  check(waitUntil { r.pending.isEmpty && r.waitingForChoice == nil }, "全部答完后发给 GPT 并完成")
  let sentBody = try String(contentsOf: base.appendingPathComponent("GPT"), encoding: .utf8)
  check(sentBody.contains("1. 先选删除数量\n清理 14 个") && sentBody.contains("2. 是否保留清单\n保留"),
    "多题异步回答按题号合并发给 GPT")
  check(r.input == "我的未发草稿", "回答异步提问卡片不破坏输入框草稿")

  // 4. Async question with no separate final_answer -> fallback text succeeds; @Gemini keeps card, @GPT clears it.
  r.input = "@GPT ASYNC_ONLY_QUESTION"
  r.send()
  check(waitUntil { r.pending.isEmpty && r.discussion.lines.last?.text == "只发提问不发正文\n- 继续" },
    "仅有异步提问而无后续正文时回退显示提问正文")
  check(r.waitingForChoice == .gpt, "仅提问轮次结束后仍展示选择卡")
  r.input = "@Gemini 旁问一句"
  r.send()
  check(waitUntil { r.pending.isEmpty }, "问 Gemini 正常完成")
  check(r.waitingForChoice == .gpt, "发给 Gemini 不清除 GPT 的异步提问卡")
  r.input = "@GPT 我直接文字回复"
  r.send()
  check(r.waitingForChoice == nil, "手动发给 GPT 时自动清除旧的异步提问卡")
  check(waitUntil { r.pending.isEmpty }, "手动回复 GPT 完成")

  // 5. Skipping an async question after turn completion dismisses it without starting a new turn.
  r.input = "@GPT ASYNC_ONLY_QUESTION"
  r.send()
  check(waitUntil { r.pending.isEmpty && r.waitingForChoice == .gpt }, "再次收到异步提问")
  let beforeSkipLines = r.discussion.lines.count
  r.skipQuestion(.gpt, r.activeChoice(for: .gpt)!)
  check(r.waitingForChoice == nil && r.pending.isEmpty && r.discussion.lines.count == beforeSkipLines,
    "跳过异步提问直接关闭卡片且不触发新轮次")

  // 6. send_message_to_user_async (delivery=async without questions) previews immediately and stays in final reply.
  let nextGate = base.appendingPathComponent("stream-next")
  try? FileManager.default.removeItem(at: nextGate)
  r.input = "@GPT ASYNC_UPDATE_MSG"
  r.send()
  check(waitUntil { r.pending[.gpt]?.preview.contains("中途提醒：磁盘快满了") == true },
    "异步提醒消息立即显示在流式预览中")
  try Data().write(to: nextGate)
  check(waitUntil { r.pending.isEmpty }, "异步提醒后的最终回复完成")
  let combined = r.discussion.lines.last?.text ?? ""
  check(combined.contains("中途提醒：磁盘快满了") && combined.contains("最终结果：任务完成"),
    "最终回复保留异步提醒且不被覆盖")

  try? FileManager.default.removeItem(at: nextGate)
  try? FileManager.default.removeItem(at: steerFile)
  groups.forget(r.id)
}
print("Relay passed \(count) checks")
