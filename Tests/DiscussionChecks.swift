var count = 0
func check(_ condition: Bool, _ message: String) {
  precondition(condition, message)
  count += 1
}
check(!FileManager.default.fileExists(atPath: base.path), "首次启动前没有数据目录")
try prepareStorage()
check(try CodexReader().models().first?.id == "gpt-test", "首次启动无需配对即可读取 GPT 模型")
check(try geminiOptions().first?.id == "gemini-test", "首次启动无需配对即可读取 Gemini 模型")
try prepareStorage()
check(try FileManager.default.attributesOfItem(atPath: base.path)[.posixPermissions] as? Int == 0o700, "重复启动保留私有目录")
let fixture = Pair(thread: "test", conversation: "test", codexName: "A", agName: "B")
let long = String(repeating: "数据\n", count: 3300) + "最终结果为测量值"
var testRoom = Discussion([DiscussionLine("我", "开始问题"), DiscussionLine("GPT", long)])
let first = testRoom.begin(Participant.allCases, "讨论证据")
check(first.count == 2 && testRoom.lines.count == 3, "双问只追加一条问题")
check(first.allSatisfy { $0.prompt.contains("最终结果为测量值") && $0.prompt.contains("开始问题") }, "带上完整选中历史")
check(first[0].marker != first[1].marker && first[0].shared == first[1].shared, "同一起点独立标记")
testRoom.accept(first[0], reply: "A先返回")
let second = testRoom.begin([.gpt], "请补充样本量")[0]
check(!second.prompt.contains("A先返回") && !second.prompt.contains("开始问题"), "GPT 排除自己已知的背景")
testRoom.accept(first[1], reply: "B慢回复")
check(testRoom.lines.last?.regarding == first[1].line.text, "晚返回必须指向原问题")
testRoom.accept(second, reply: "A补充样本量")
let next = testRoom.begin(Participant.allCases, "")[0...1]
check(next[0].prompt.contains("B慢回复") && !next[0].prompt.contains("A先返回"), "GPT 仍获得另一边的慢回复")
check(
  next[1].prompt.contains("A先返回") && next[1].prompt.contains("请补充样本量")
    && next[1].prompt.contains("A补充样本量"), "慢回复不能漏掉期间的追问")
check(!next[1].prompt.contains("最终结果") && !next[1].prompt.contains("B慢回复"), "不嵌套历史")
check(next[0].prompt.contains("请只发表看法"), "留空仅讨论")
let me: JSON = ["type": "userMessage", "content": [["text": first[0].prompt]]]
let progress: JSON = ["type": "agentMessage", "phase": "commentary", "text": "工作中"]
let complete: JSON = ["type": "agentMessage", "phase": "final_answer", "text": "终稿"]
let done: JSON = ["status": "completed", "items": [me, progress, complete]]
check(try codexReply([done], question: first[0]) == "终稿", "只返回最终回答")
check(try codexReply([done], question: second) == nil, "不接旧回复")
for status in ["inProgress", "interrupted", "completed"] {
  check(
    try codexReply([["status": status, "items": [me, progress]]], question: first[0]) == nil,
    "不能收进度")
}
do {
  _ = try codexReply([["status": "completed", "items": [me, me, complete]]], question: first[0])
  fatalError("steer")
} catch { count += 1 }
let ui = Room(fixture, [])
check(!ui.canSend, "空白不能发")
ui.input = "没有点名"
check(ui.canSend && ui.recipients == Set(Participant.allCases), "默认双问")
ui.input = "他说 @GPT 是谁"
check(ui.canSend && ui.recipients.count == 2, "正文里提及不算点名")
ui.input = "@GPT2"
check(!ui.canSend, "相似昵称不算点名")
ui.input = "@Gemini你认可吗？"
check(ui.recipients == [.gemini] && ui.canSend, "直接点名")
ui.input = "@GPT " + ui.input
check(ui.recipients == [.gpt, .gemini] && ui.canSend, "两位点名后再删去点名")
ui.input = "你认可吗？"
check(ui.explicitRecipients.isEmpty && ui.recipients.count == 2 && ui.canSend, "取消后默认双问")
ui.input = "@GPT @Gemini 追问"
check(ui.recipients.count == 2 && ui.canSend, "两位点名")
ui.pending[.gemini] = Pending(question: first[1])
check(!ui.canSend, "两位点名，不可偷偷只发一个")
ui.input = "@GPT 追问"
check(ui.canSend && ui.recipients == [.gpt], "另一位仍可问")
let withHistory = Room(fixture, [DiscussionLine("GPT", "上文")])
check(!withHistory.canSend, "有内容但没点名")
withHistory.input = "@Gemini "
check(withHistory.canSend, "只点名允许接话")
let stamp = ui.pending[.gemini]?.token
ui.pauseReading(.gemini)
check(ui.pending[.gemini]?.token != stamp && ui.pending[.gemini]?.paused != nil, "旧轮询失效")
ui.skip(.gemini)
check(ui.input == "@GPT 追问" && ui.pending.isEmpty, "保留未发内容")
let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(
  "Discussion.swift"
).standardizedFileURL
let msg = Message("GPT", "[链接](https://example.org) [文档](\(url.path)#L1)")
check(msg.files.count == 1, "网络链接不另附")
var choices = FileChoice()
choices.update(msg.files, previously: [])
check(choices.checked == [url], "自动选中本机链接")
check(Draft(text: msg.hint, files: choices.checked).body == msg.hint, "不在末尾重复路径")
choices.toggle(url, on: false)
choices.update(msg.files, previously: [url])
check(choices.checked.isEmpty, "手动取消后不覆盖")
choices.update([], previously: [url])
choices.update(msg.files, previously: [])
check(choices.checked == [url], "再次勾选消息同步选择链接")
choices.update([], previously: [url])
check(choices.checked.isEmpty, "取消消息取消附件")
var pairRoom = Discussion([])
let shared = pairRoom.begin([.gpt, .gemini], "观点")
check(shared.allSatisfy { $0.prompt.contains("同时问了双方") && $0.prompt.hasSuffix("观点") }, "同题说明")
pairRoom.accept(shared[1], reply: "G先答")
pairRoom.accept(shared[0], reply: "C后答")
let pairGroups = ResponseGroup.make(pairRoom.lines)
check(pairGroups.count == 2 && pairGroups.last?.second?.text == "C后答", "同题并列")
let solo = pairRoom.begin([.gpt], "你认可吗？")[0]
check(
  solo.prompt.contains("同题分别作答") && solo.prompt.contains("G先答") && !solo.prompt.contains("C后答"),
  "同题后续转述")
pairRoom.accept(solo, reply: "另一个问题")
check(ResponseGroup.make(pairRoom.lines).count == 4, "单问单独排列")

let plain = pairRoom.begin([.gpt], "请继续")[0]
check(plain.body == "请继续" && plain.prompt == plain.marker + "\n请继续", "无新增消息仅发送原文，原生端保留标记")
let firstForGemini = DiscussionLine("GPT", "已有背景")
var separate = Discussion([firstForGemini])
let g1 = separate.begin([.gpt], "第一次")[0]
separate.accept(g1, reply: "好了")
let m1 = separate.begin([.gemini], "接着说")[0]
check(m1.body.contains("这是我和 GPT、Gemini 的群聊") && m1.body.contains("好了"), "首次参与按模型判断")
check(!solo.body.contains("这是我和") && solo.body.contains("仅供参考"), "后续有新消息只加引用")
let failure = Room(fixture, [])
let failed = failure.discussion.begin([.gemini], "未送达的私有提问")[0]
failure.pending[.gemini] = Pending(question: failed, paused: "未粘贴")
failure.input = "@GPT "
check(!failure.canSend, "不能对未送达的问题空白接话")
failure.input = "另一件事"
var branch = failure.discussion
let follow = branch.begin([.gpt], failure.input)[0]
check(!follow.prompt.contains(failed.text) && !follow.shared.contains(failed.line.id), "失败时不转发")
failure.skip(.gemini)
check(
  failure.input == "另一件事" && failure.discussion.lines.first?.text.contains(failed.text) == true,
  "保留新输入与失败问题")
let restore = Room(fixture, [])
let notSent = restore.discussion.begin([.gpt], "退回输入框")[0]
restore.pending[.gpt] = Pending(question: notSent, paused: "不可用")
restore.skip(.gpt)
check(
  restore.input == "@GPT " + notSent.text && restore.discussion.lines.isEmpty
    && restore.recipients == [.gpt],
  "回填不重发")
var mixed = Discussion([])
let both = mixed.begin([.gpt, .gemini], "首次双问")
mixed.confirm(both[1])
check(mixed.hasContext && mixed.begin([.gpt], "继续")[0].prompt.contains("首次双问"), "双问确认一端后保留")
let sent = Room(fixture, [])
let delivered = sent.discussion.begin([.gemini], "已发送")[0]
sent.discussion.confirm(delivered)
sent.pending[.gemini] = Pending(question: delivered, paused: "暂停接收")
sent.skip(.gemini)
check(sent.input.isEmpty && sent.discussion.hasContext, "略过回复不删除已发消息")
check(!matchesCopy("无关私人记录 123", ["实验结果", "1", "已完成"]), "单字巧合不可串入讨论")
check(matchesCopy("好的", ["好的", "17m ago"]), "短回复精确匹配")
check(matchesCopy("**先做实验**，之后复核结果", ["先做实验", "之后复核结果"]), "富文本核对")
check(
  isAttachmentLabel("Remove image") && isAttachmentLabel("移除附件") && !isAttachmentLabel("Add file"),
  "辨别已有附件")
let isolated = NSPasteboard.withUniqueName()
isolated.clearContents()
isolated.setString("原文字", forType: .string)
func temporaryItem() -> NSPasteboardItem {
  let i = NSPasteboardItem()
  i.setString("中转", forType: .string)
  return i
}
try withPaste(temporaryItem(), on: isolated) {
  check(isolated.string(forType: .string) == "中转", "中转剪贴板")
}
check(isolated.string(forType: .string) == "原文字", "恢复剪贴板")
try withPaste(temporaryItem(), on: isolated) {
  isolated.clearContents()
  isolated.setString("新复制", forType: .string)
}
check(isolated.string(forType: .string) == "新复制", "保留新复制")
isolated.releaseGlobally()
for i in 0...1 {
  var test = Discussion([])
  let q = test.begin([.gpt, .gemini], "测试")
  test.accept(q[i], reply: "先到")
  let partial = ResponseGroup.make(test.lines).last!
  check(
    partial.answer(q[i].target)?.text == "先到" && partial.answer(q[1 - i].target) == nil, "等待中固定列")
  test.accept(q[1 - i], reply: "后到")
  let completeGroup = ResponseGroup.make(test.lines).last!
  check(
    completeGroup.answer(.gpt)?.speaker == "GPT"
      && completeGroup.answer(.gemini)?.speaker == "Gemini", "双答不换边")
}
check(
  codexSetting(["model": "gpt-6.3-astra", "reasoningEffort": "high"]) == "6.3 Astra · High",
  "显示 Codex 配置")
check(codexSetting(["model": "gpt-6.3-astra"]) == "6.3 Astra", "不推测档位")
check(agSetting("Select model, current: Gemini 4 Neon High") == "4 Neon · High", "Gemini 原生档位")
check(agSetting("Select model, current: Gemini 4 Neon (XHigh)") == "4 Neon · XHigh", "Gemini 独立档位")
check(agSetting("Gemini 4 Neon High") == nil, "忽略普通对话里的模型名")
let notebook = NSSize(width: 1470, height: 923)
check(ReadingWindow.discussion.initialSize(notebook) == notebook, "笔记本完整可用区域")
check(ReadingWindow.picker.initialSize(notebook).height > 800, "摘录窗口高度")
check(ReadingWindow.discussion.initialSize(.init(width: 2560, height: 1400)).width == 2304, "外接屏比例")
check(both[0].line.doubleQuestion && !follow.line.doubleQuestion, "记录单问与双问")

let cliGPT = ModelOption.codex([
  "data": [
    [
      "displayName": "GPT-6.3-Astra", "model": "gpt-6.3-astra",
      "supportedReasoningEfforts": [["reasoningEffort": "high"], ["reasoningEffort": "xhigh"]],
    ]
  ]
])
let cliGemini = ModelOption.gemini(
  "gemini-4-neon-high\tGemini 4 Neon (High)\ngemini-4-neon-xhigh\tGemini 4 Neon (XHigh)\nother\tOther"
)
check(cliGPT.count == 2 && cliGPT[0].detail == "6.3 Astra · High", "模型标签")
check(cliGemini.count == 2 && cliGemini[1].detail == "4 Neon · XHigh", "Gemini 型号与强度")
check(
  cliGemini[0].name == cliGemini[1].name && cliGemini[0].id != cliGemini[1].id, "同名模型按档位选择准确的 ID")
let standalone = Room(
  independent: IndependentConfig(
    directory: url.deletingLastPathComponent(), gpt: cliGPT[0], gemini: cliGemini[1]))
check(
  standalone.pair == nil && standalone.sessions.isEmpty && standalone.discussion.lines.isEmpty,
  "独立会话不读配对")
standalone.input = "普通文字"
check(standalone.canSend && standalone.recipients.count == 2, "群聊默认发给两位")
let testID = UUID().uuidString.lowercased()
let card = try ChoicePrompt([
  "question": "选哪个", "options": [["label": "A", "description": "详细"], ["label": "B"]],
])
check(card.options == ["A", "B"] && card.details == ["详细", ""], "解析 GPT 原生问题")
check((try? ChoicePrompt(["question": "secret", "isSecret": true])) == nil, "拒绝在群聊中收集秘密")
let multiQuestion = try ChoicePrompt([
  "question": "选多个", "options": ["1", "2"], "is_multi_select": true,
])
check(multiQuestion.multiple && multiQuestion.options.count == 2, "Gemini 多选")
let activeRequest = ChoiceWait(card)
let otherRequest = ChoiceWait(card)
standalone.pending[.gpt] = Pending(choice: activeRequest, question: first[0])
standalone.respond(.gpt, otherRequest, ["A"])
check(standalone.pending[.gpt]?.choice === activeRequest, "过期答案隔离")
standalone.respond(.gpt, activeRequest, ["B"])
check(try activeRequest.wait() == ["B"], "回传实际选择")
let skipped = ChoiceWait(card)
standalone.pending[.gemini] = Pending(choice: skipped, question: first[1])
standalone.input = "未发的草稿"
standalone.skipQuestion(.gemini, skipped)
check(
  try skipped.wait().isEmpty && standalone.pending[.gemini]?.choice == nil
    && standalone.pending[.gemini] != nil, "跳过不停止任务")
check(standalone.input == "未发的草稿", "选择题不改草稿")
otherRequest.cancel()
check((try? otherRequest.wait()) == nil, "停止解除等待")
standalone.pending.removeAll()
check(standalone.discussion.lines.map(\.text) == ["选哪个", "B", "选哪个", "已跳过"], "记录选择和跳过")
standalone.discussion = Discussion([])
var signatureTest = Discussion([])
let named = signatureTest.begin([.gpt, .gemini], "比较结果")
signatureTest.accept(named[0], reply: "第一位", setting: cliGPT[0].detail)
signatureTest.accept(named[1], reply: "第二位", setting: cliGemini[1].detail)
check(
  signatureTest.lines.map(\.setting) == [nil, "6.3 Astra · High", "4 Neon · XHigh"], "配置只在回答署名显示")
let autocomplete = Room(fixture, [])
autocomplete.input = "@"
check(autocomplete.suggestion?.options == Participant.allCases && !autocomplete.canSend, "打 @ 弹出两位")
check(!autocomplete.mentionKey(36, marked: true) && autocomplete.input == "@", "拼音选字不会点名")
check(
  autocomplete.mentionKey(125) && autocomplete.mentionKey(36) && autocomplete.input == "@Gemini "
    && autocomplete.pending.isEmpty, "方向键回车只点名")
autocomplete.input += "请解释"
check(autocomplete.canSend && autocomplete.recipients == [.gemini], "只问 Gemini")
autocomplete.input = "＠gp"
check(
  autocomplete.suggestion?.options == [.gpt] && autocomplete.mentionKey(48)
    && autocomplete.input == "@GPT ", "全角过滤并 Tab 补全")
autocomplete.input = "@GPT"
check(autocomplete.mentionKey(36) && autocomplete.input == "@GPT ", "完整点名回车不清空")
autocomplete.input = "在吗？@"
check(
  autocomplete.mentionKey(36) && autocomplete.input == "@GPT 在吗？"
    && autocomplete.recipients == [.gpt], "问题末尾点名")
autocomplete.input = "@"
check(autocomplete.mentionKey(53) && !autocomplete.canSend, "取消时不误发")
autocomplete.input = "me@g"
check(autocomplete.suggestion == nil && autocomplete.recipients.count == 2, "邮件不唤起候选")
autocomplete.pending[.gpt] = Pending(question: first[0])
check(!autocomplete.canSend, "默认双问不自动跳过正在回答的一位")
autocomplete.input = "@Gemini 请先回答"
check(autocomplete.canSend, "可直接问空闲的一位")
check(GroupRecord(autocomplete) == nil, "原对话配对不落正文")
let groupFolder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
let tmpStorage = GroupStorage(folder: groupFolder)
defer { try? FileManager.default.removeItem(at: groupFolder) }
let batch = standalone.discussion.begin(Participant.allCases, "查证", explicit: false)
check(batch.count == 2 && batch[0].line.text == "查证", "普通双问不添加点名")
standalone.discussion.accept(batch[0], reply: "已经查证")
standalone.sessions[.gpt] = testID
standalone.pending[.gemini] = Pending(question: batch[1])
standalone.input = "@GPT 请给出出处"
let saved = GroupRecord(standalone)!
try tmpStorage.save(saved)
let restored = try tmpStorage.read(saved.id).restored()
check(
  restored.id == standalone.id && restored.sessions == standalone.sessions
    && restored.independent?.gemini == cliGemini[1], "还原项目会话和档位")
check(
  restored.pending.isEmpty && restored.jobs.isEmpty && restored.notice.contains("Gemini"), "中断状态不重发"
)
check(restored.input == standalone.input && restored.recipients == [.gpt], "恢复草稿和点名")
let rejoin = restored.discussion.begin(Participant.allCases, "继续")
check(!rejoin[0].prompt.contains("已经查证") && rejoin[1].prompt.contains("已经查证"), "恢复后只转交对方未见的内容")
let attrs = try FileManager.default.attributesOfItem(atPath: tmpStorage.file(saved.id).path)
check(attrs[.posixPermissions] as? Int == 0o600, "仅本机账户可读写")
try tmpStorage.remove(saved.id)
check(!FileManager.default.fileExists(atPath: tmpStorage.file(saved.id).path), "移除本地群聊")
let extra = [
  groupFolder.appendingPathComponent("带空格 a"), groupFolder.appendingPathComponent("项目B"),
]
let folders = projectFolders([groupFolder] + extra + [groupFolder] + extra)
check(
  folders.count == 3 && folders.first?.path == groupFolder.resolvingSymlinksInPath().path,
  "多目录保留顺序和去重")
let multi = IndependentConfig(
  directory: folders[0], gpt: cliGPT[0], gemini: cliGemini[0],
  additional: Array(folders.dropFirst()))
check(
  multi.directoryArgs == ["--add-dir", folders[1].path, "--add-dir", folders[2].path], "额外目录独立传参")
let back = try JSONDecoder().decode(IndependentConfig.self, from: JSONEncoder().encode(multi))
check(
  back.directoryArgs == multi.directoryArgs && back.directory == multi.directory
    && IndependentConfig.label([back.directory] + (back.additional ?? [])).hasSuffix("+2"), "恢复全组目录")
check(standalone.independent?.directoryArgs.isEmpty == true, "单目录群聊不带上次额外目录")

let receipts = Room(fixture, [])
let race = receipts.discussion.begin(Participant.allCases, "先各自判断")
receipts.discussion.accept(race[0], reply: "先完成")
let quick = receipts.discussion.lines.last!
receipts.pending[.gemini] = Pending(question: race[1])
func stillUnconfirmed(_ questionID: UUID?) -> Bool {
  guard let result = receipts.receipt(for: quick) else { return false }
  return !result.confirmed && result.questionID == questionID
}
check(stillUnconfirmed(nil), "同题并发不提前确认")
receipts.finish(race[1], reply: "后完成")
check(stillUnconfirmed(nil), "另一端晚回复不冒充回执")
let verify = receipts.discussion.begin([.gemini], "你同意吗？")[0]
receipts.pending[.gemini] = Pending(question: verify)
check(stillUnconfirmed(verify.line.id), "发送中仍未确认")
receipts.received(verify)
check(stillUnconfirmed(verify.line.id), "仅提交不算确认")
receipts.pause(.gemini, "暂停")
check(stillUnconfirmed(verify.line.id), "暂停仍未确认")
receipts.skip(.gemini)
check(stillUnconfirmed(nil), "跳过不保留错误的提问关联")
let retry = receipts.discussion.begin([.gemini], "再看一次")[0]
receipts.finish(retry, reply: "复核完毕")
let verified = receipts.receipt(for: receipts.discussion.lines.first { $0.id == quick.id }!)
check(verified?.confirmed == true && verified?.questionID == retry.line.id, "实际收到对应回复后才确认")
let onceMore = receipts.discussion.begin([.gemini], "继续")[0]
check(!onceMore.shared.contains(quick.id) && !onceMore.prompt.contains("先完成"), "已经附上且收到回复的内容不会重复")
receipts.finish(onceMore, reply: "补充")
let history = try JSONDecoder().decode(
  Discussion.self, from: JSONEncoder().encode(receipts.discussion))
let prior = history.lines.first(where: { $0.id == quick.id })!
check(prior.sentWith == retry.line.id && history.didReceive(prior.id, .gemini), "保留实际带上消息的那次提问")
check(
  try JSONDecoder().decode(DiscussionLine.self, from: JSONEncoder().encode(quick)).sentWith == nil,
  "兼容无回执字段的历史消息")

var observed = [ActivityPhase]()
var events = ActivityFeed(onChange: { observed.append($0) })
events.codex("item/started", ["item": ["type": "reasoning"]])
for _ in 0..<500 { events.codex("item/agentMessage/delta", [:]) }
check(observed == [.thinking,.writing], "流式文本只在状态变化时刷新")
events.gemini(["sessionUpdate":"tool_call","kind":"read"])
events.gemini(["sessionUpdate":"tool_call_update","status":"completed"])
check(Array(observed.suffix(2)) == [.reading,.waiting], "工具开始与结束")
check(ContextSample(used: nil, capacity: 100) == nil && ContextSample(used: 7, capacity: 0) == nil, "无效用量不显示")
check(ContextSample(used: 0, capacity: 42)?.used == 0, "真实零值")
check(RunReport.time(130,live:true) == "2 分 10 秒", "分钟计时")
let activeNative: JSON = ["status":"inProgress", "items":[me, ["type":"fileChange"]]]
var nativeStatus: ActivityPhase?
_ = try codexReply([activeNative], question: second, activity: { nativeStatus = $0 })
check(nativeStatus == nil, "配对对话不读其他问题的进度")
_ = try codexReply([activeNative], question: first[0], activity: { nativeStatus = $0 })
check(nativeStatus == .editing, "匹配到原生问题才报告阶段")

// Switching only changes future requests, including when answers arrive out of order.
do {
  let source = DiscussionLine("GPT", "导入材料 /tmp/mock-attachment.pdf")
  var d = Discussion([source])
  let previous = try JSONEncoder().encode(d)
  check(try JSONDecoder().decode(Discussion.self, from: previous).sharing, "旧会话默认共享")
  d.sharing = false
  let both = d.begin(Participant.allCases, "只发这个问题", explicit: false)
  check(both.allSatisfy { $0.body == "只发这个问题" && $0.shared == [$0.line.id] }, "关闭时首问无背景、导入内容或附件")
  d.accept(both[0], reply: "GPT自己的判断")
  d.recordChoice(.gemini, prompt: card, answers: ["选项回答"])
  d.accept(both[1], reply: "Gemini自己的判断")
  let privateQ = d.begin([.gpt], "单独追问")[0]
  check(privateQ.body == "单独追问", "关闭共享不转发选择题和另一端回答")
  d.accept(privateQ, reply: "单独回复")
  let followUp = d.begin([.gemini], "继续")[0]
  check(followUp.prompt == followUp.marker + "\n继续", "原生目标也只收到当前问题")
  d.sharing = true
  d.accept(followUp, reply: "晚到回复")
  check(!d.didReceive(source.id, .gemini), "开启不追认先前未传递的内容")
  let catchup = d.begin(Participant.allCases, "综合讨论")
  check(catchup[0].body.contains("选项回答") && catchup[0].body.contains("Gemini自己的判断")
    && catchup[0].body.contains("晚到回复") && !catchup[0].body.contains("单独回复"), "按接收方补齐选择和回复")
  check(catchup[1].body.contains("单独追问") && catchup[1].body.contains("单独回复")
    && catchup[1].body.contains("mock-attachment.pdf") && !catchup[1].body.contains("选项回答"), "补齐单问和导入材料")
  d.sharing = false
  d.accept(catchup[1], reply: "第二位的总结")
  d.accept(catchup[0], reply: "第一位的总结")
  check(d.didReceive(source.id, .gemini) && d.lines[0].sentWith == catchup[1].line.id, "关掉也保留在途确认")
  let fresh = d.begin([.gpt], "分开")[0]
  check(fresh.body == "分开", "再次关闭后暂停补齐")
  d.accept(fresh, reply: "又一轮")
  d.sharing = true
  let resumed = d.begin([.gemini], "回到原题")[0]
  check(resumed.body.contains("又一轮") && !resumed.body.contains("单独回复")
    && !resumed.body.contains("mock-attachment.pdf"), "反复开关只补差额")
}

do {
  var d = Discussion([DiscussionLine("我", "旧版消息")])
  d.sharing = false
  let image = URL(fileURLWithPath: "/tmp/white.png")
  let qs = d.begin(Participant.allCases, "", explicit: false, files: [image], inlineImages: true)
  d.sharing = true
  d.accept(qs[0], reply: "空白")
  d.accept(qs[1], reply: "白色")
  let follow = d.begin([.gemini], "追问")
  d.sharing = false
  let last = d.begin([.gpt], "单问")
  let restored = try JSONDecoder().decode(Discussion.self, from: JSONEncoder().encode(d))
  check(restored.lines.map(\.sharingAtSend) == [nil, false, nil, nil, true, false],
        "发送时记录开关，旧消息、回复不标记，切换和重开后保持")
  check(qs.allSatisfy { $0.line.text.isEmpty && $0.images == [image] && $0.body.contains("无需调用工具") },
        "独立纯图片双问带图，默认直接看图")
  check(follow[0].body.contains("空白") && last[0].body == "单问", "独立标记不进入请求")
  check(d.begin([.gemini], "检查像素", files: [image], inlineImages: true)[0].body == "检查像素",
        "有文字时保留原问题")
}

do {
  let approvals = CodexApprovals()
  let unknown = approvals.respond(.permissions,
    ["itemId": "bad", "permissions": ["unknown": "scope"]]) { _ in fatalError("未知权限不可授权") }
  check((unknown["permissions"] as? JSON)?.isEmpty == true, "不返回未知权限")
  let command = approvals.respond(.command,
    ["itemId": "once", "command": "echo ok", "availableDecisions": ["accept", "decline"]]
  ) { _ in ["acceptForSession"] }
  check(command["decision"] as? String == "decline", "不可扩展授权范围")
  let rights: JSON = ["fileSystem": ["entries": [
    ["access": "write", "path": ["type": "path", "path": "/tmp/mock"]] as JSON
  ]]]
  let session = approvals.respond(.permissions,
    ["itemId": "permissions", "permissions": rights]
  ) { prompt in
    check(prompt.action.contains("/tmp/mock") && prompt.action.contains("写入"), "展示权限路径和类型")
    return [prompt.sessionChoice!]
  }
  check(session["scope"] as? String == "session" &&
    (session["permissions"] as? NSDictionary)?.isEqual(to: rights) == true, "同意时仅回传对应权限")
}
