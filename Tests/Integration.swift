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
let releaseFile = mockPath.appendingPathComponent("release")
let localReader = CodexReader()
let firstSession = try localReader.info(testID, turns: false)["test"] as? String
let secondSession = try localReader.info(testID, turns: true)["test"] as? String
check(firstSession != nil && firstSession == secondSession, "同一读取器复用进程")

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

let double = Room(independent: mockConfig)
groups.select(double)
menuBuildCount = 0
double.input = "DOUBLE"
double.send()
check(waitUntil { double.sessions.count == 2 }, "双问送达")
check(waitUntil { double.pending[.gpt]?.phase == .running && double.pending[.gemini]?.phase == .writing }, "两端运行阶段独立")
check(double.discussion.lines.count == 1 && double.discussion.lines[0].report == nil, "中间事件不合并进消息")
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
check(!updateText.contains("258400") && !updateText.contains("13484"), "运行信息不会转发")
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
let legacy = try JSONEncoder().encode(GroupRecord(double)!)
check(
  try JSONDecoder().decode(GroupRecord.self, from: legacy).restored().customTitle == nil,
  "旧版记录无需自定义标题")
let longTitle = String(repeating: "同题研究", count: 12)
func samplePair(_ ending: String) -> Pair {
  Pair(
    thread: UUID().uuidString.lowercased(), conversation: UUID().uuidString.lowercased(),
    codexName: longTitle + ending, agName: "Gemini")
}
let pairOne = samplePair("甲")
let pairTwo = samplePair("乙")
try store.bind(pairOne)
try store.bind(pairTwo)
check(Set(store.menuPairs.map(\.title)).count == 2, "长配对名保留尾部")
try store.update(pairOne) { $0.rename("实验") }
try store.update(pairTwo) { $0.rename("实验") }
check(Set(store.menuPairs.map(\.title)).count == 2, "同名配对可区分")
let leftRoom = Room(pairOne, [])
let rightRoom = Room(pairTwo, [])
groups.select(leftRoom)
groups.select(rightRoom)
controls.rebuildMenu()
check(groups.room(for: pairOne) === leftRoom && groups.room(for: pairTwo) === rightRoom, "每组配对分开管理")
check(
  groups.pairs == store.entries && groups.active === rightRoom,
  "名称同步到已打开窗口")
groups.clear(leftRoom)
check(groups.room(for: pairOne) == nil && groups.room(for: pairTwo) === rightRoom, "关闭一组保留另一组")
groups.save(rightRoom)
groups.io.sync {}
check(!FileManager.default.fileExists(atPath: groups.storage.file(rightRoom.id).path), "配对群聊不落盘")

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
  check(initial.contains("群聊") && !initial.contains("【讨论 "), "CLI 首问带背景，不带定位码")
  groups.select(rightRoom)
  check(waitUntil { groups.rooms[r.id] == nil }, "切走释放已完成对话")
  groups.open(r.id)
  check(waitUntil { groups.active?.id == r.id }, "切回已完成的对话")
  let resumed = groups.active!
  resumed.input = "@" + participant.rawValue + " 继续"
  resumed.send()
  check(waitUntil { resumed.pending.isEmpty && resumed.discussion.lines.count == 4 }, "恢复原会话继续提问")
  check(try String(contentsOf: targetFile, encoding: .utf8) == "继续", "CLI 后续没有增量仅带原文")
}
do {
  rightRoom.toggleSharing()
  var reloadedPairs = PairStore(file: store.file)
  try reloadedPairs.load()
  let restoredPair = Room(reloadedPairs.fromCodex(pairTwo.thread)!, [])
  check(!restoredPair.discussion.sharing && leftRoom.discussion.sharing, "配对设置分开保存")
  check(GroupRecord(restoredPair) == nil, "配对设置不保存聊天")
  rightRoom.toggleSharing()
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
  check(try String(contentsOf: endpoint, encoding: .utf8) == "SEPARATE", "模拟 Gemini 未收到 GPT 在途问题")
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
    check(text == "BOTH_SEPARATE", "两端连续多轮只读到同一问题")
  }
  check(recovered.receipt(for: prior)?.confirmed == false, "未传递的回复不亮")
  recovered.toggleSharing()
  recovered.input = "@Gemini CATCH_UP"
  recovered.send()
  check(waitUntil { recovered.pending.isEmpty }, "重新开启后完成追问")
  let carried = try String(contentsOf: endpoint, encoding: .utf8)
  check(carried.contains("PRIVATE_GPT") && carried.contains("REPLY") && !carried.contains("BOTH_SEPARATE"),
        "恢复后收到另一端此前问答，不重发已知问题")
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
  check(GroupRecord(r)?.restored().attachments == r.attachments, "恢复未发附件")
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
  check(isolated.body == "第二问" && isolated.images.isEmpty, "关闭共享隔离旧附件")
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
    let saved = try JSONEncoder().encode(GroupRecord(r)!)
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
  let saved = try JSONEncoder().encode(GroupRecord(r)!)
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
  let restored = GroupRecord(r)!.restored()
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
print("Relay passed \(count) checks")
