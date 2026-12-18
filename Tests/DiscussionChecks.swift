import SQLite3

// Keep the exact ordering and quoting assertions independent of the wall clock.
extension String {
  var withoutRelayTimes: String {
    replacingOccurrences(
      of: #"(?m)^(【第 \d+ 轮 · [^】\n]+) · \d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:Z|[+-]\d\d:\d\d)】$"#,
      with: "$1】", options: .regularExpression)
  }
}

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
let testOption = ModelOption(id: "test", name: "Test", effort: "")
let testConfig = IndependentConfig(directory: base, gpt: testOption, gemini: testOption)
func makeRoom(_ lines: [DiscussionLine] = []) -> Room {
  let room = Room(independent: testConfig)
  room.discussion = Discussion(lines)
  return room
}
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
let ui = makeRoom()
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
let withHistory = makeRoom([DiscussionLine("GPT", "上文")])
check(!withHistory.canSend, "有内容但没点名")
withHistory.input = "@Gemini "
check(!withHistory.canSend, "纯点名无正文、引用或附件时不能发送")
withHistory.draftQuotes = [ReplyQuote(sourceID: withHistory.discussion.lines[0].id, author: .gpt, text: "上文")]
check(withHistory.canSend, "点名带引用允许发送")
do {
  let picker = makeRoom()
  picker.setRecipient(.gpt)
  check(picker.input == "@GPT " && picker.explicitRecipients == [.gpt] && picker.focusDraft, "空草稿选择 GPT 预填点名")
  picker.setRecipient(.gpt)
  check(picker.input == "@GPT " && picker.explicitRecipients == [.gpt], "重复点击已选中的 GPT 保持不变")
  picker.setRecipient(nil)
  check(picker.input.isEmpty && picker.explicitRecipients.isEmpty, "切回全部清除点名")
  picker.input = "第一行\n第二行 "
  picker.setRecipient(.gpt)
  check(picker.input == "@GPT 第一行\n第二行 " && picker.recipients == [.gpt], "选择只发一方并保留正文与尾部空格")
  picker.setRecipient(.gemini)
  check(picker.input == "@Gemini 第一行\n第二行 " && picker.recipients == [.gemini], "切换另一方直接替换点名")
  picker.setRecipient(nil)
  check(picker.input == "第一行\n第二行 " && picker.recipients == Set(Participant.allCases), "切回全部恢复问两位")
  picker.input = "@GPT @Gemini 复核"
  picker.setRecipient(.gpt)
  check(picker.input == "@GPT 复核" && picker.recipients == [.gpt], "双点名切单选移除另一方点名")
  picker.input = "@G"
  check(picker.suggestion != nil, "输入前缀打开候选")
  picker.setRecipient(.gemini)
  check(picker.input == "@Gemini " && picker.suggestion == nil && picker.recipients == [.gemini], "候选中点击目标直接补全")
}
ui.skip(.gemini)
check(ui.input == "@GPT 追问" && ui.pending.isEmpty, "保留未发内容")
let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(
  "Discussion.swift"
).standardizedFileURL
check(linkedFiles("[链接](https://example.org) [文档](\(url.path)#L1)") == [url], "网络链接不另附")
check(extraPaths([url], in: "[文档](\(url.path)#L1)").isEmpty, "不在末尾重复路径")
var pairRoom = Discussion([])
let shared = pairRoom.begin([.gpt, .gemini], "观点")
check(shared.allSatisfy { $0.prompt.contains("同时问了双方") && $0.prompt.hasSuffix("观点") }, "同题说明")
pairRoom.accept(shared[1], reply: "G先答")
pairRoom.accept(shared[0], reply: "C后答")
let pairGroups = ResponseGroup.make(pairRoom.lines)
check(pairGroups.count == 2 && pairGroups.last?.second?.text == "C后答", "同题并列")
let solo = pairRoom.begin([.gpt], "你认可吗？")[0]
check(
  solo.prompt.withoutRelayTimes.contains("【第 1 轮 · Gemini】") && !solo.prompt.contains("观点") && solo.prompt.contains("G先答") && !solo.prompt.contains("C后答"),
  "同题后续转述")
pairRoom.accept(solo, reply: "另一个问题")
check(ResponseGroup.make(pairRoom.lines).count == 4, "单问单独排列")

do {
  var thread = Discussion([])
  thread.sharing = false
  let q = thread.begin(Participant.allCases, "分别判断")
  var live = [Participant: Pending]()
  for item in q { live[item.target] = Pending(question: item, phase: .searching) }
  let start = ResponseGroup.make(thread.lines, pending: live).last!
  check(start.separate && start.models == [.gpt, .gemini] && start.first == nil, "发送即展示两边进度和独立标记")
  thread.sharing = true
  thread.accept(q[1], reply: "先到")
  live[.gemini] = nil
  let partial = ResponseGroup.make(thread.lines, pending: live).last!
  check(partial.id == start.id && partial.separate && partial.waiting[.gpt]?.phase == .searching
    && partial.answer(.gemini)?.text == "先到", "状态原位变成正文，切换不修改原提问模式")
  let next = thread.begin([.gemini], "继续")[0]
  live[.gemini] = Pending(question: next, phase: .reading)
  let rows = ResponseGroup.make(thread.lines, pending: live)
  check(rows.count == 4 && rows[1].waiting.count == 1 && rows[3].models == [.gemini]
    && !rows[3].separate, "并发追问对应各自的问题")
  thread.accept(q[0], reply: "后到")
  live[.gpt] = nil
  let arrived = ResponseGroup.make(thread.lines, pending: live)
  check(arrived[1].answer(.gpt)?.text == "后到" && arrived.last?.id == rows.last?.id, "迟到回复不会挤走下一轮进度")
  let saved = try JSONEncoder().encode(thread)
  let loaded = try JSONDecoder().decode(Discussion.self, from: saved)
  let history = ResponseGroup.make(loaded.lines)
  check(history.count == 3 && history[1].separate && history.allSatisfy { $0.waiting.isEmpty },
    "重开只显示真实消息，不重放模型活动")
  thread.accept(next, reply: "追问结果")
  check(ResponseGroup.make(thread.lines).last?.id == rows.last?.id, "单独回复保留同一位置")
  thread.lines.append(DiscussionLine("GPT", "从原对话添加"))
  check(ResponseGroup.make(thread.lines).last?.first?.text == "从原对话添加", "配对补充消息保留原顺序")
  let a = thread.begin([.gpt], "甲")[0]
  let b = thread.begin([.gemini], "乙")[0]
  thread.accept(b, reply: "乙的回答")
  thread.accept(a, reply: "甲的回答")
  let end = ResponseGroup.make(thread.lines)
  check(end.suffix(4).compactMap { $0.first?.text } == [a.line.text, "甲的回答", b.line.text, "乙的回答"],
    "两次点名单问乱序到达，仍跟原问题排列")
}
import Textual
try MainActor.assumeIsolated {
  let source = #"""
  #### 标题
  说**“例子”**时，$\rho_{\mathcal{U}}\approx 0.8$。

  | 名称 | 数值 | 来源 |
  | :--- | ---: | :--: |
  | **样本** | 12 | [原文](https://example.org) |
  | 其他 | | 数据 |

  - 一级
    1. 子项

  > 引用

  ---

  `x_y` 和 $\unknown{a}{b}$

  ```txt
  **保留** $x^2$
  ```
  """#
  let equation = #"\[q\propto\frac{x_{\mathrm{ref}}+\Delta\ell}{Z(c)}\]"#
  @MainActor func parse(_ text: String) -> AttributedString {
    let parts = ReplyMarkdown(text).parts
    guard parts.count == 1, case let .markdown(markup, parser) = parts[0] else {
      preconditionFailure("应为连续 Markdown 正文")
    }
    return parser.attributedString(for: markup)
  }
  let parts = ReplyMarkdown("前文\n" + equation + "\n后文").parts
  guard parts.count == 3, case let .display(raw, fraction) = parts[1] else {
    preconditionFailure("紧邻正文的独立公式单独排版")
  }
  check(raw == equation && fraction.image.size.height > 30, "保留原文，SwiftMath 将分式排成上下两层")
  check(Formula.render(equation, size: 19) === fraction, "同一字号的公式复用排版结果")
  for raw in [#"$$\begin{pmatrix}a&b\\c&d\end{pmatrix}$$"#,
              #"\[\begin{aligned}x&=1\\y&=2\end{aligned}\]"#] {
    guard case let .display(original, formula) = ReplyMarkdown(raw).parts.first else {
      preconditionFailure("矩阵和多行公式应交给 SwiftMath")
    }
    check(original == raw && formula.image.size.height > 30, "矩阵和多行公式")
  }
  let mathTable = parse(#"| \(x_i\) | $y$ |"# + "\n|---|---|\n| 1 | 2 |")
  check(mathTable.runs.compactMap { $0.textual.attachment?.description } == [#"\(x_i\)"#, "$y$"],
    "表格内的两种行内公式")
  // A formula must survive exactly once, regardless of its Markdown context.
  for expression in ["x_i", #"\frac{a}{b}"#, #"\alpha + \beta"#, #"\unknown{a}{b}"#] {
    for formula in ["$\(expression)$", "\\(\(expression)\\)"] {
      for template in ["前文 @ 后文", "- @", "> @", "**重点** @", "| A | B |\n|---|---|\n| @ | 1 |"] {
        let parsed = parse(template.replacingOccurrences(of: "@", with: formula))
        let attachments = parsed.runs.compactMap { $0.textual.attachment?.description }
        let visible = String(parsed.characters)
        let literal = visible.components(separatedBy: formula).count - 1
        check(attachments.count + literal == 1 && attachments.allSatisfy { $0 == formula } &&
          !visible.unicodeScalars.contains { $0.value >= 0xF0000 }, "公式完整显示或保留原文")
      }
    }
  }
  let prices = "从 $10 到 $20"
  check(String(parse(prices).characters) == prices, "价格不识别为数学公式")
  let result = parse(source)
  let rawText = String(result.characters)
  let intents = result.runs.flatMap { $0.presentationIntent?.components ?? [] }.map(\.kind)
  check(intents.contains(.header(level: 4)) && intents.contains(.orderedList) &&
    intents.contains(.unorderedList) && intents.contains(.blockQuote) && intents.contains(.thematicBreak),
    "标题、嵌套列表、引用和分隔符")
  check(result.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true } &&
    rawText.contains("说“例子”时") && result.runs.compactMap { $0.textual.attachment?.description } ==
    [#"$\rho_{\mathcal{U}}\approx 0.8$"#], "中文加粗和行内公式")
  check(intents.contains { if case .table(let columns) = $0 { return columns[1].alignment == .right }; return false }
    && result.runs.contains { $0.link?.host == "example.org" } && rawText.contains("\u{200B}"), "表格空格、列对齐和链接")
  check(rawText.contains(#"x_y 和 $\unknown{a}{b}$"#) && rawText.contains("**保留** $x^2$"),
    "未支持的公式和代码保持原文")
  check(parse("![图片](https://example.org/p.png)").runs.allSatisfy { $0.imageURL == nil }, "禁止加载远程图片")
  do {
    let root = base.standardizedFileURL.appendingPathComponent("project")
    let other = base.standardizedFileURL.appendingPathComponent("other")
    let paper = root.appendingPathComponent("paper")
    let pdf = paper.appendingPathComponent("latest.pdf")
    let tex = paper.appendingPathComponent("main.tex")
    let spaced = other.appendingPathComponent("论文 1.pdf")
    let manager = FileManager.default
    try manager.createDirectory(at: paper, withIntermediateDirectories: true)
    try manager.createDirectory(at: other, withIntermediateDirectories: true)
    for file in [pdf, tex, spaced] { try Data().write(to: file) }
    let roots = [root, other]
    let text = "**[查看论文 PDF](./paper/latest.pdf)** ｜ [LaTeX 源码](./paper/main.tex)"
    @MainActor func linked(_ text: String) -> [URL] {
      parse(text).runs.compactMap { $0.link }.compactMap { ReplyFiles.localFile($0, roots: roots) }
    }
    func attached(_ text: String) -> [URL] {
      ReplyFiles().resolve(text, room: UUID(), roots: roots)
    }
    check(linked(text) == [pdf, tex] && attached(text) == [pdf, tex], "正文与附件保留 ./ 相对路径")
    let encoded = "[论文](论文%201.pdf#page=2)"
    check(linked(encoded) == [spaced] && attached(encoded) == [spaced], "附加目录中的中文、空格与片段")
    check(linked("[PDF](\(pdf.path(percentEncoded: true))) [源码](\(tex.absoluteString)#L12)") == [pdf, tex], "绝对路径与文件 URL")
    try Data().write(to: base.appendingPathComponent("outside.pdf"))
    try manager.createSymbolicLink(at: root.appendingPathComponent("outside"), withDestinationURL: base)
    let invalid = "[越界](../outside.pdf) [别名](outside/outside.pdf) [远程](//host\(pdf.path(percentEncoded: true)))"
    check(linked(invalid).isEmpty && attached(invalid).isEmpty, "相对链接不能越过工作目录或指向远程主机")
    try Data().write(to: root.appendingPathComponent(spaced.lastPathComponent))
    check(linked(encoded).isEmpty && attached(encoded).isEmpty, "跨目录同名文件不猜测")
    try manager.removeItem(at: pdf)
    check(linked(text) == [tex] && attached(text) == [tex], "文件移走后重新判断链接")
  }
  for literal in [#"`$x$`"#, "~~~swift\n$x$\n~~~", "```txt\n$x$", "    $x$"] {
    let code = parse(literal)
    check(code.runs.allSatisfy { $0.textual.attachment == nil } && String(code.characters).contains("$x$"),
      "代码区域的美元符号保持原文")
  }
}

let plain = pairRoom.begin([.gpt], "请继续")[0]
check(plain.body.withoutRelayTimes == "【第 3 轮 · 我】\n请继续" && plain.prompt == plain.marker + "\n" + plain.body, "单问也带全局轮次，原生端保留标记")
let firstForGemini = DiscussionLine("GPT", "已有背景")
var separate = Discussion([firstForGemini])
let g1 = separate.begin([.gpt], "第一次")[0]
separate.accept(g1, reply: "好了")
let m1 = separate.begin([.gemini], "接着说")[0]
check(m1.body.contains("这是我和 GPT、Gemini 的群聊") && m1.body.contains("好了"), "首次参与按模型判断")
check(!solo.body.contains("这是我和") && solo.body.contains("仅供参考"), "后续有新消息只加引用")
let failure = makeRoom()
let failed = failure.discussion.begin([.gemini], "未送达的私有提问")[0]
failure.pending[.gemini] = Pending(question: failed, paused: "未发送")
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
let restore = makeRoom()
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
let sent = makeRoom()
let delivered = sent.discussion.begin([.gemini], "已发送")[0]
sent.discussion.confirm(delivered)
sent.pending[.gemini] = Pending(question: delivered, paused: "暂停接收")
sent.skip(.gemini)
check(sent.input.isEmpty && sent.discussion.hasContext, "略过回复不删除已发消息")
let isolated = NSPasteboard.withUniqueName()
let messageSource = "**保留原文**\n第二行"
check(copyMessageText(messageSource, to: isolated) && isolated.string(forType: .string) == messageSource,
      "复制消息保留原始格式和换行，不附加时间")
isolated.releaseGlobally()
for i in 0...1 {
  var test = Discussion([])
  let q = test.begin([.gpt, .gemini], "测试")
  test.accept(q[i], reply: "先到")
  let partial = ResponseGroup.make(test.lines).last!
  check(
    partial.answer(q[i].target)?.text == "先到" && partial.answer(q[1 - i].target) == nil, "等待中各自对应自身回答")
  test.accept(q[1 - i], reply: "后到")
  let completeGroup = ResponseGroup.make(test.lines).last!
  check(
    completeGroup.answer(.gpt)?.speaker == "GPT"
      && completeGroup.answer(.gemini)?.speaker == "Gemini", "双答各自归属正确")
  check(completeGroup.models == [q[i].target, q[1 - i].target], "无流式预览时按先到者排在上方")
}
do {
  let room = makeRoom()
  let qs = room.discussion.begin([.gpt, .gemini], "谁先开口谁在上")
  let gptQ = qs.first { $0.target == .gpt }!
  let gemQ = qs.first { $0.target == .gemini }!
  room.pending[.gpt] = Pending(question: gptQ)
  room.pending[.gemini] = Pending(question: gemQ)
  check(
    ResponseGroup.make(room.discussion.lines, pending: room.pending).last?.models == [.gpt, .gemini],
    "双问都未出正文时保持默认顺序")

  room.recordFirstReply(.gemini, for: gemQ.line.id)
  check(
    ResponseGroup.make(room.discussion.lines, pending: room.pending).last?.models == [.gemini, .gpt],
    "Gemini 先出正文时立刻置顶并锁定顺序")

  final class Flag: @unchecked Sendable { var value = false }
  let refreshed = Flag()
  withObservationTracking {
    _ = ResponseGroup.make(room.discussion.lines, pending: room.pending)
  } onChange: { refreshed.value = true }
  room.recordFirstReply(.gpt, for: gptQ.line.id)
  room.recordFirstReply(.gemini, for: gemQ.line.id)
  check(!refreshed.value, "顺序锁定后后续流式正文不重复触发历史重排")

  room.finish(gptQ, reply: "GPT 后开口但先写完")
  check(
    ResponseGroup.make(room.discussion.lines, pending: room.pending).last?.models == [.gemini, .gpt],
    "另一方提前写完时不打断正在阅读的上方回答")

  room.finish(gemQ, reply: "Gemini 稍后收尾")
  check(
    ResponseGroup.make(room.discussion.lines, pending: room.pending).last?.models == [.gemini, .gpt],
    "双方都完成后维持首开口顺序")

  let encoded = try JSONEncoder().encode(room.discussion)
  let decoded = try JSONDecoder().decode(Discussion.self, from: encoded)
  check(
    ResponseGroup.make(decoded.lines).last?.models == [.gemini, .gpt],
    "重新加载持久化记录后顺序保持不变")
}
do {
  let panel = RelayWindow(title: "Relay", resizable: true)
  panel.styleMask.insert(.fullSizeContentView)
  let area = (panel.screen ?? NSScreen.main)!.visibleFrame
  let original = area.insetBy(dx: 90, dy: 70)
  panel.setFrame(original, display: false)
  let drag = TitleDragArea.Surface(frame: NSRect(x: 0, y: 0, width: 300, height: 50))
  panel.contentView = drag
  let tap = NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [],
    timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 1,
    clickCount: 2, pressure: 1)!
  drag.mouseDown(with: tap)
  check(panel.isZoomed, "标题栏双击放大")
  drag.mouseDown(with: tap)
  check(panel.frame == original, "再次双击恢复原尺寸和位置")
}
do {
  var discussion = Discussion([])
  let old = discussion.begin(Participant.allCases, "第一问")
  for q in old { discussion.accept(q, reply: "旧回答") }
  let current = discussion.begin(Participant.allCases, "第二问")
  for q in current { discussion.accept(q, reply: String(repeating: "长回复", count: 3000)) }
  let rows = ResponseGroup.make(discussion.lines)
  let start = ResponseGroup.pageStart(rows, before: rows.count)
  check(start == 2 && rows[start].id == .message(current[0].line.id), "超长并排回答保留对应提问")
  check(ResponseGroup.pageStart(rows, before: start) == 0, "上翻能读到首轮")
  let short = ResponseGroup.make((0..<1200).map { DiscussionLine("我", String($0)) })
  check(ResponseGroup.pageStart(short, before: short.count) == 1176, "短消息分页有界")
  check(ResponseGroup.pageStart([], before: 0) == 0, "空消息分页")
  let room = makeRoom()
  room.pending[.gpt] = Pending(question: current[0])
  let slot = room.pending[.gpt]!
  final class Flag: @unchecked Sendable { var value = false }
  let refreshed = Flag()
  withObservationTracking {
    _ = ResponseGroup.make(room.discussion.lines, pending: room.pending)
  } onChange: { refreshed.value = true }
  room.input = "输入中"
  slot.phase = .writing
  check(!refreshed.value && room.pending[.gpt]?.phase == .writing, "输入和运行阶段不触发历史重排")
  for phase in [ActivityPhase.thinking, .waiting, .writing, .asking, .waiting, .reading] { slot.phase = phase }
  check(slot.pastActivities.isEmpty, "常规状态不进入列表，当前活动只展示一次")
  for phase in [ActivityPhase.waiting, .reading, .waiting, .searching, .compacting, .waiting] {
    slot.phase = phase
  }
  check(slot.pastActivities.map(\.phase) == [.reading, .searching, .compacting], "等待时保留动态并合并连续同类活动")
  for i in 0..<100 { slot.phase = i.isMultiple(of: 2) ? .running : .editing }
  slot.phase = .waiting
  check(!refreshed.value && slot.pastActivities.count == 50 && slot.pastActivities.last?.phase == .editing,
    "长时间活动只保留最近 50 条且不触发历史重排")
  slot.preview = "临时片段"
  check(!refreshed.value && room.pending[.gpt]?.preview == "临时片段", "流式正文不重排历史")
  room.pause(.gpt, "已暂停")
  check(slot.preview.isEmpty, "出错暂停不保留临时正文")
  check(slot.pastActivities.isEmpty, "暂停清空动态")
  room.pending[.gpt] = nil
  check(refreshed.value, "回答完成会刷新历史")
}
do {
  let pdf = base.appendingPathComponent("摘要.pdf")
  let image = base.appendingPathComponent("插图.png")
  check(AttachmentStrip(files: [pdf]).tileSize == nil, "纯文档保留紧凑排列")
  check(AttachmentStrip(files: [pdf, image]).tileSize == CGSize(width: 112, height: 84), "混合附件与图片等高")
  check(AttachmentStrip(files: [image, pdf], reply: true).tileSize == CGSize(width: 160, height: 112),
    "模型回复的混合附件沿用大图尺寸")
}
check(DraftQuoteLayout.cardWidth(in: 1200, count: 2) == 596, "宽窗两段引用均分可用宽度")
check(DraftQuoteLayout.cardWidth(in: 1000, count: 3) == 328, "三段引用扣除两个间距后均分")
check(DraftQuoteLayout.cardWidth(in: 360, count: 2) == 176, "窄窗仍能并排显示两段引用")
check(DraftQuoteLayout.cardWidth(in: 360, count: 3) == 176, "窄窗多段引用显示两张完整卡片")
check(DraftQuoteLayout.cardWidth(in: 496, count: 4) == 160, "恰好放下三张最小引用卡片")
check(DraftQuoteLayout.cardWidth(in: 495, count: 4) == 243.5, "不足三张时均分为两张")
check(DraftQuoteLayout.cardWidth(in: 0, count: 0) == 0, "清空引用时不计算无效宽度")
check(questionWidth(in: 480) == 280, "窄窗提问保留约三成留白")
check(questionWidth(in: 1400) == 640, "宽窗提问限制行长")
check(questionWidth(in: 0) == 0, "初始测量不产生负宽度")
func transcriptEnd(_ offset: CGFloat, inset: CGFloat) -> Bool {
  ScrollGeometry(contentOffset: CGPoint(x: 0, y: offset), contentSize: CGSize(width: 480, height: 900),
    contentInsets: EdgeInsets(top: 0, leading: 0, bottom: inset, trailing: 0),
    containerSize: CGSize(width: 480, height: 600)).atTranscriptEnd
}
check(transcriptEnd(300, inset: 0), "没有输入区时滚到正文末尾")
check(!transcriptEnd(300, inset: 106), "末尾藏在输入区下方时仍可跳到最新消息")
check(transcriptEnd(406, inset: 106), "正文滚到单行输入框上方")
check(!transcriptEnd(406, inset: 259), "输入框增高后重新计算底部")
check(transcriptEnd(555, inset: 259), "带附件时保留四点滚动容差")
do {
  check(streamingSuffix("初稿", after: "") == "初稿", "流式首段")
  check(streamingSuffix("相同", after: "相同") == "", "流式重复帧")
  check(streamingSuffix("", after: "删除") == nil, "流式缩短重排")
  check(streamingSuffix("改写", after: "原文") == nil, "流式替换重排")
  check(streamingSuffix("e\u{301}🎉", after: "e") == "\u{301}🎉", "流式增量保留组合字符")
  check(streamingSuffix("é🎉", after: "e\u{301}") == nil, "等价但编码不同的前缀需替换")
  var thread = Discussion([])
  let a = thread.begin(Participant.allCases, "问题", explicit: false)
  for q in a { thread.accept(q, reply: "回答") }
  thread.lines.append(DiscussionLine("我", "澄清", regarding: "请确认"))
  let b = thread.begin([.gpt], "问题", explicit: false)[0]
  let rows = ResponseGroup.make(thread.lines)
  check(ResponseGroup.adjacentQuestion(rows, from: nil, forward: false) == b.line.id, "从底部跳到最近提问")
  check(ResponseGroup.adjacentQuestion(rows, from: .message(b.line.id), forward: false) == a[0].line.id, "上一问跳过澄清和双答")
  check(ResponseGroup.adjacentQuestion(rows, from: .replies(a[0].line.id), forward: true) == b.line.id, "回答中跳到下一问")
  check(ResponseGroup.adjacentQuestion(rows, from: .message(a[0].line.id), forward: false) == nil, "首问不循环")
}

let notebook = NSSize(width: 1470, height: 923)
check(ReadingWindow.discussion.initialSize(notebook) == notebook, "笔记本完整可用区域")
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
  standalone.sessions.isEmpty && standalone.discussion.lines.isEmpty,
  "新建群聊初始状态干净")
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
let asyncCard = try ChoicePrompt(["title": "怎么清理？", "options": ["删 14 个", "全删"]])
check(asyncCard.question == "怎么清理？" && asyncCard.options == ["删 14 个", "全删"], "解析 Codex 异步提问")
let asyncFreeText = try ChoicePrompt(["title": "补充说明", "options": NSNull()])
check(asyncFreeText.question == "补充说明" && asyncFreeText.options.isEmpty, "解析 Codex 异步自由输入提问")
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
let autocomplete = makeRoom()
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
let groupFolder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
let tmpStorage = GroupStorage(folder: groupFolder)
defer { try? FileManager.default.removeItem(at: groupFolder) }
let batch = standalone.discussion.begin(Participant.allCases, "查证", explicit: false)
check(batch.count == 2 && batch[0].line.text == "查证", "普通双问不添加点名")
standalone.discussion.accept(batch[0], reply: "已经查证")
standalone.sessions[.gpt] = testID
standalone.pending[.gemini] = Pending(question: batch[1])
standalone.input = "@GPT 请给出出处"
let saved = GroupRecord(standalone)
try tmpStorage.save(saved)
let restored = try tmpStorage.read(saved.id).restored()
check(
  restored.id == standalone.id && restored.sessions == standalone.sessions
    && restored.independent.gemini == cliGemini[1], "还原项目会话和档位")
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
check(standalone.independent.directoryArgs.isEmpty, "单目录群聊不带上次额外目录")

let receipts = makeRoom()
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
check(stillUnconfirmed(verify.line.id) && receipts.receipt(for: quick)?.inFlight == false
  && receipts.receipt(for: quick)?.delivered == false, "发送中仍未确认也不提前着色")
receipts.received(verify)
check(stillUnconfirmed(verify.line.id) && receipts.receipt(for: quick)?.inFlight == true
  && receipts.receipt(for: quick)?.delivered == true, "收到后在途着色但不算最终确认")
receipts.pause(.gemini, "暂停")
check(stillUnconfirmed(verify.line.id) && receipts.receipt(for: quick)?.inFlight == false
  && receipts.receipt(for: quick)?.delivered == false, "暂停后退回灰虚线且仍未确认")
receipts.skip(.gemini)
check(stillUnconfirmed(nil) && receipts.receipt(for: quick)?.delivered == false, "跳过不保留错误的提问关联")
let dual = receipts.discussion.begin(Participant.allCases, "一起看")
for q in dual { receipts.pending[q.target] = Pending(question: q) }
receipts.received(dual[0])
check(receipts.receipt(for: quick)?.inFlight == false && receipts.receipt(for: quick)?.delivered == false,
  "双问里另一方先确认不会提前点亮尚未确认的接收方")
receipts.received(dual[1])
check(receipts.receipt(for: quick)?.inFlight == true && receipts.receipt(for: quick)?.delivered == true,
  "接收方自身确认收到后立即点亮")
receipts.stopJob(.gemini)
check(stillUnconfirmed(nil) && receipts.receipt(for: quick)?.delivered == false, "中途停止退回灰虚线以便下次补发")
receipts.pending[.gpt] = nil
let retry = receipts.discussion.begin([.gemini], "再看一次")[0]
receipts.finish(retry, reply: "复核完毕")
let verified = receipts.receipt(for: receipts.discussion.lines.first { $0.id == quick.id }!)
check(verified?.confirmed == true && verified?.inFlight == false && verified?.delivered == true
  && verified?.questionID == retry.line.id, "实际收到对应回复后才确认")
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
do {
  let root = base.appendingPathComponent("context fixtures")
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  let session = UUID().uuidString.lowercased()
  let path = root.appendingPathComponent(session + ".db").path
  func threshold(_ used: Int, latest: Bool = false) -> Int? {
    GeminiContext.limit(session: session, sample: ContextSample(used: used, capacity: 1_048_576)!,
                        latest: latest, root: root)
  }
  check(threshold(63) == nil && !FileManager.default.fileExists(atPath: path), "缺少会话不创建数据库")
  var db: OpaquePointer?
  check(sqlite3_open(path, &db) == SQLITE_OK, "上下文测试数据库")
  defer { sqlite3_close(db) }
  func execute(_ sql: String) { precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK) }
  // Generation 0: input 10 + output 20 + cached 33, execution A. Generation 1:
  // input 11 + output 20, execution B. Each executor carries its own threshold.
  execute("""
    PRAGMA journal_mode=WAL;
    CREATE TABLE gen_metadata(idx INTEGER PRIMARY KEY,data BLOB);
    CREATE TABLE executor_metadata(idx INTEGER PRIMARY KEY,data BLOB);
    INSERT INTO gen_metadata VALUES(0,x'2201410a082206100a18142821');
    INSERT INTO gen_metadata VALUES(1,x'2201420a062204100b1814');
    INSERT INTO executor_metadata VALUES(0,x'4a0141520812062880a01f3001');
    INSERT INTO executor_metadata VALUES(1,x'4a014252081206288080103001');
    """)
  check(threshold(63) == 512_000 && threshold(31, latest: true) == 262_144, "按调用匹配各自阈值，支持未合并的 WAL")
  check(threshold(63, latest: true) == nil && threshold(62) == nil, "新回答不能误用上一轮记录")
  execute("UPDATE executor_metadata SET data=x'4a014252081206288080103000' WHERE idx=1")
  check(threshold(31) == nil, "禁用自动压缩时不展示阈值")
  execute("UPDATE gen_metadata SET data=x'2201420a082206100a18142821' WHERE idx=1")
  check(threshold(63) == nil, "多轮用量相同且执行标识不同，保留窗口容量")
  execute("UPDATE gen_metadata SET data=x'0affffffffffffffffffffff' WHERE idx=1")
  check(threshold(63) == nil, "截断或溢出的二进制字段安全回退")
  execute("DELETE FROM gen_metadata WHERE idx=1; DELETE FROM executor_metadata WHERE idx=1")
  // SQLite may retain WAL files on close. Use a checkpointed copy to model
  // a session with only the main database on disk.
  check(sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil) == SQLITE_OK,
        "合并测试数据库的 WAL")
  sqlite3_close(db)
  db = nil
  let closed = UUID().uuidString.lowercased()
  let copy = root.appendingPathComponent(closed + ".db")
  try FileManager.default.copyItem(atPath: path, toPath: copy.path)
  check(GeminiContext.limit(session: closed, sample: ContextSample(used: 63, capacity: 1_048_576)!,
                            latest: false, root: root) == 512_000 &&
        !FileManager.default.fileExists(atPath: copy.path + "-wal"),
        "已关闭的会话仍能只读查询，且不创建 WAL")
  var saved = ContextSample(used: 63, capacity: 1_048_576)!
  saved.compactionLimit = 512_000
  check(try JSONDecoder().decode(ContextSample.self, from: JSONEncoder().encode(saved)) == saved,
        "压缩阈值和原始窗口容量分别保存")
}
check(RunReport.time(130) == "2 分 10 秒", "分钟计时")

// Every send gets one durable number. Retracting an earlier unconfirmed send cannot
// renumber a turn the other model has already seen.
do {
  var d = Discussion([])
  let lost = d.begin([.gpt], "未确认")[0]
  let second = d.begin([.gemini], "已收到")[0]
  check(second.body.withoutRelayTimes.hasSuffix("【第 2 轮 · 我】\n已收到") && !second.body.contains("未确认"),
    "未确认的内容不共享，编号保留")
  d.accept(second, reply: "已完成")
  d.discard(lost)
  d = try JSONDecoder().decode(Discussion.self, from: JSONEncoder().encode(d))
  let third = d.begin(Participant.allCases, "一起问", explicit: false)
  check(third.allSatisfy { $0.body.withoutRelayTimes.hasSuffix("【第 3 轮 · 我】\n一起问") && $0.line.text == "一起问" },
    "重开后两端共用原顺序，编号不进入聊天正文")
  check(third[0].body.withoutRelayTimes.contains("【第 2 轮 · Gemini】\n> 已完成")
    && !third[0].body.contains("第 1 轮"), "补历史不受删除影响")
  d.discard(third[0])
  let fourth = d.begin([.gemini], "再发")[0]
  check(fourth.line.turnNumber == 4, "未确认任务被移除后不复用旧编号")
}

// Separate the original turn, its reply, the alarm deadline and the actual check.
do {
  var d = Discussion([])
  d.sharing = false
  let first = d.begin(Participant.allCases, "独立判断", explicit: false)
  let stamp = first[0].line.addedAt!
  check(first.allSatisfy { $0.line.addedAt == stamp && $0.body == "【第 1 轮 · 我 · \(Question.timestamp(stamp))】\n独立判断"
    && $0.prompt == $0.marker + "\n" + $0.body && $0.text == "独立判断" }, "同轮时间一致，正文和原生标记不变")
  check(abs(try Date.ISO8601FormatStyle().parse(Question.timestamp(stamp)).timeIntervalSince(stamp)) < 1,
    "时间戳精确到秒并带时区")
  d.accept(first[0], reply: "已启动")
  let start = Date(timeIntervalSince1970: 1_700_000_000)
  let result = start.addingTimeInterval(180)
  let now = start.addingTimeInterval(90_000)
  d.lines[0].addedAt = start
  d.lines[1].addedAt = result
  let alarm = FollowUp(answer: d.lines[1].id, model: .gpt, session: "mock", due: start.addingTimeInterval(3600))
  d = try JSONDecoder().decode(Discussion.self, from: JSONEncoder().encode(d))
  let follow = alarm.request(in: d, now: now)!
  check(follow.body.contains("原提问时间：\(Question.timestamp(start))\n本次检查时间：\(Question.timestamp(now))")
    && !follow.body.contains(Question.timestamp(alarm.due)), "跨天跟进使用实际检查时间，不用计划时间")
  d.sharing = true
  let next = d.begin([.gemini], "跟进")[0]
  check(next.body.contains("【第 1 轮 · 我的原问题 · \(Question.timestamp(start))】\n> 独立判断")
    && next.body.contains("【第 1 轮 · GPT · \(Question.timestamp(result))】\n> 已启动"), "补发时区分提问与收到答案的时间")
  d.lines[0].addedAt = nil
  let legacy = alarm.request(in: d, now: now)!
  check(!legacy.body.contains("原提问时间") && legacy.body.contains(Question.timestamp(now)), "旧问题不推测时间")
}

// An old recipient did not see a turn label, so keep quoting that original question.
do {
  var d = Discussion([DiscussionLine("我", "导入的背景")])
  let first = d.begin(Participant.allCases, "旧版共同问题", explicit: false)
  d.accept(first[0], reply: "旧版甲答")
  d.accept(first[1], reply: "旧版乙答")
  var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(d)) as! JSON
  json.removeValue(forKey: "lastIssuedTurn")
  var lines = json["lines"] as! [JSON]
  for i in lines.indices { lines[i].removeValue(forKey: "addedAt") }
  lines[1].removeValue(forKey: "turnNumber")
  json["lines"] = lines
  let old = try JSONSerialization.data(withJSONObject: json)
  d = try JSONDecoder().decode(Discussion.self, from: old)
  d.sharing = false
  let second = d.begin(Participant.allCases, "新版共同问题", explicit: false)
  check(second.allSatisfy { $0.body.withoutRelayTimes == "【第 2 轮 · 我】\n新版共同问题" }, "旧记录续号，导入内容不占轮次")
  d.accept(second[0], reply: "新版甲答")
  d.accept(second[1], reply: "新版乙答")
  d.sharing = true
  let joined = d.begin([.gpt], "请比较")[0]
  check(joined.body.contains("【第 1 轮 · 我的原问题】\n> 旧版共同问题\n【第 1 轮 · Gemini】\n> 旧版乙答")
    && joined.body.withoutRelayTimes.contains("【第 2 轮 · Gemini】\n> 新版乙答")
    && !joined.body.contains("新版共同问题") && joined.body.withoutRelayTimes.hasSuffix("【第 3 轮 · 我】\n请比较"),
    "旧版已知问题补原题，新版已知问题仅引用轮次")
}

// Reconnect by original turn, not by arrival order or matching user text.
do {
  var d = Discussion([DiscussionLine("我", "从客户端添加的背景")])
  d.sharing = false
  let a = d.begin(Participant.allCases, "你同意吗？", explicit: false)
  d.accept(a[0], reply: "甲的判断")
  let b = d.begin([.gpt], "理由？\n请举例。")[0]
  d.accept(b, reply: "甲的理由")
  d.accept(a[1], reply: "乙的判断")
  let c = d.begin(Participant.allCases, "你同意吗？", explicit: false)
  d.accept(c[1], reply: "乙的新判断")
  d.accept(c[0], reply: "甲的新判断")
  d = try JSONDecoder().decode(Discussion.self, from: JSONEncoder().encode(d))
  d.sharing = true
  let requests = d.begin(Participant.allCases, "现在比较", explicit: false)
  let toGPT = requests[0].body.withoutRelayTimes
  let toGemini = requests[1].body.withoutRelayTimes
  check(toGPT.contains("【第 1 轮 · Gemini】\n> 乙的判断")
    && toGPT.contains("【第 3 轮 · Gemini】\n> 乙的新判断")
    && !toGPT.contains("你同意吗？") && !toGPT.contains("第 2 轮") && !toGPT.contains("甲的理由"), "相同问题按 ID 区分，迟到的回答不重复引用")
  check(toGemini.contains("【第 2 轮 · 我的原问题】\n> @GPT 理由？\n> 请举例。\n【第 2 轮 · GPT】\n> 甲的理由")
    && toGemini.components(separatedBy: "理由？").count == 2
    && !toGemini.contains("你同意吗？") && toGemini.hasSuffix("【第 4 轮 · 我】\n现在比较"), "未见过的单问只引用一次，原问题保留换行")
  check(!requests[1].shared.contains(a[1].line.id) && requests[1].shared.contains(b.line.id),
    "已知问题只用于定位，不重复算作新送达")
  d.accept(requests[1], reply: "比较完毕")
  let next = d.begin([.gemini], "再看")[0]
  check(next.body.withoutRelayTimes == "【第 5 轮 · 我】\n再看", "补发完成后不再重复问答")
}

do {
  var d = Discussion([])
  d.sharing = false
  let a = d.begin([.gpt], "先问")[0]
  let b = d.begin([.gemini], "后问")[0]
  d.recordChoice(.gpt, prompt: card, answers: ["选项A"], for: a.line.id)
  d.accept(b, reply: "先返回")
  d.accept(a, reply: "后返回")
  d.sharing = true
  let history = d.begin([.gemini], "继续")[0].body.withoutRelayTimes
  check(history.hasSuffix("【第 3 轮 · 我】\n继续"), "模型的选项不占新轮次")
  check(history.contains("第 1 轮 · 我的原问题】\n> @GPT 先问\n【第 1 轮 · GPT 追问】")
    && history.contains("【第 1 轮 · 我的选择】\n> 选项A\n【第 1 轮 · GPT】\n> 后返回")
    && !history.contains("后问"), "插入的选择题随原问题，单问晚到也不串题")
}

do {
  var d = Discussion([])
  d.sharing = false
  let image = URL(fileURLWithPath: "/tmp/photo-tests/sample-proof.png")
  let qs = d.begin(Participant.allCases, "", explicit: false, files: [image], inlineImages: true)
  d.accept(qs[1], reply: "图中有字")
  d.accept(qs[0], reply: "图中是 A")
  d.sharing = true
  let request = d.begin([.gpt], "对照")[0]
  check(request.body.withoutRelayTimes.contains("【第 1 轮 · Gemini】\n> 图中有字")
    && !request.body.contains(image.lastPathComponent) && request.images.isEmpty, "原图已见，只引用轮次，不重新附加")
}

// Switching only changes future requests, including when answers arrive out of order.
do {
  let source = DiscussionLine("GPT", "导入材料 /tmp/mock-attachment.pdf")
  var d = Discussion([source])
  let previous = try JSONEncoder().encode(d)
  check(try JSONDecoder().decode(Discussion.self, from: previous).sharing, "旧会话默认共享")
  d.sharing = false
  let both = d.begin(Participant.allCases, "只发这个问题", explicit: false)
  check(both.allSatisfy { $0.body.withoutRelayTimes == "【第 1 轮 · 我】\n只发这个问题" && $0.shared == [$0.line.id] }, "关闭时首问无背景、导入内容或附件")
  d.accept(both[0], reply: "GPT自己的判断")
  d.recordChoice(.gemini, prompt: card, answers: ["选项回答"], for: both[1].line.id)
  d.accept(both[1], reply: "Gemini自己的判断")
  let privateQ = d.begin([.gpt], "单独追问")[0]
  check(privateQ.body.withoutRelayTimes == "【第 2 轮 · 我】\n单独追问", "关闭共享不转发选择题和另一端回答")
  d.accept(privateQ, reply: "单独回复")
  let followUp = d.begin([.gemini], "继续")[0]
  check(followUp.prompt.withoutRelayTimes == followUp.marker + "\n【第 3 轮 · 我】\n继续", "原生目标也只收到当前问题")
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
  check(fresh.body.withoutRelayTimes == "【第 5 轮 · 我】\n分开", "再次关闭后暂停补齐")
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
  check(restored.lines.map(\.questionMode) == [nil, "隔离", nil, nil, "共享", "隔离"],
        "悬停只显示原提问模式，兼容纯附件和旧记录")
  check(follow[0].line.text == "@Gemini 追问" && last[0].line.text == "@GPT 单问",
        "点名对象仍保留在气泡中，与历史共享开关无关")
  check(qs.allSatisfy { $0.line.text.isEmpty && $0.images == [image] && $0.body.contains("无需调用工具") },
        "独立纯图片双问带图，默认直接看图")
  check(follow[0].body.contains("空白") && last[0].body.withoutRelayTimes == "【第 3 轮 · 我】\n单问", "切换共享不影响编号")
  check(d.begin([.gemini], "检查像素", files: [image], inlineImages: true)[0].body.withoutRelayTimes == "【第 4 轮 · 我】\n检查像素",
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


do {
  let old = [DiscussionLine("GPT", "原始回复")]
  check(FollowUp.delta("原始", after: old, streaming: true).isEmpty
    && FollowUp.delta("原始回复\n[RELAY_NO_", after: old, streaming: true).isEmpty,
    "跟进预览隐藏之前的正文和未完成的控制标记")
  check(FollowUp.delta("原始回复\n新结果", after: old, streaming: true) == "新结果", "只预览新增部分")
}

do {
  var d = Discussion([])
  d.sharing = false
  let qs = d.begin(Participant.allCases, "起点", explicit: false)
  d.accept(qs[0], reply: "蓝色")
  d.accept(qs[1], reply: "紫色")
  let pending = d.begin([.gpt], "未送达")[0]
  let before = d.lines.map(\.id)
  let preview = d.sharingPreview(for: .gemini).text
  check(preview.contains("蓝色") && !preview.contains("紫色") && !preview.contains("未送达"),
        "共享预览仅含对方缺失且已确认的消息")
  check(d.sharingPreview(for: .gpt).text.contains("紫色") && !d.sharing && d.lines.map(\.id) == before,
        "预览不发送、不切换共享、不写回执")
  d.discard(pending)
  d.sharing = true
  let next = d.begin([.gemini], "继续")[0]
  check(next.body.contains("【群聊记录，仅供参考】\n" + preview + "\n\n") && next.line.turnNumber == 3,
        "预览与实际补发记录一致且不占轮次")
  d.accept(next, reply: "收到")
  check(d.sharingPreview(for: .gemini).blocks.isEmpty, "已确认的不再预览")
}

do {
  let a = DiscussionLine("GPT", "选中 A\n未选中 A")
  let b = DiscussionLine("Gemini", "选中 B\n未选中 B")
  let room = makeRoom([a, b])
  room.discussion.sharing = false
  room.quoteSelection("  选中 A  ", from: a.id)
  room.quoteSelection("选中 A", from: a.id)
  room.quoteSelection("  ", from: b.id)
  room.quoteSelection("无来源", from: UUID())
  check(room.draftQuotes.count == 1 && room.input.isEmpty && room.canSend
    && room.recipients == Set(Participant.allCases), "普通引用去重，默认双问，空选区和无来源不追加")
  room.input = "@Gemini  两个建议冲突吗？"
  room.quoteSelection("选中 B", from: b.id)
  let selected = room.draftQuotes
  check(room.input == "@Gemini  两个建议冲突吗？" && room.recipients == [.gemini]
    && selected.map(\.author) == [.gpt, .gemini], "连续引用保留点名、原文和选取顺序")
  room.quoteSelection("未选中 A", from: a.id)
  check(room.draftQuotes.count == 3 && room.recipients == [.gemini], "同一回答可选不同片段，引用不改接收方")
  room.draftQuotes.removeLast()
  let qs = room.discussion.begin(Participant.allCases, "比较", explicit: false, quotes: selected)
  let expected = "【引用 GPT 的回答，仅供参考】\n> 选中 A\n\n【引用 Gemini 的回答，仅供参考】\n> 选中 B\n\n比较"
  check(qs.count == 2 && qs.allSatisfy { $0.body.hasSuffix(expected) && !$0.body.contains("未选中")
    && $0.line.includingQuote == expected && $0.shared == [$0.line.id] }, "双问及复制原文均按顺序带上选区，未共享原回答")
  let restored = try JSONDecoder().decode(DiscussionLine.self, from: JSONEncoder().encode(qs[0].line))
  check(restored.quotes == selected && restored.text == "比较", "多段引用历史可还原")
  room.discussion.accept(qs[0], reply: "答复")
  let preview = room.discussion.sharingPreview(for: .gemini).text
  check(preview.contains("> > 选中 A") && preview.contains("> > 选中 B")
    && !room.discussion.didReceive(a.id, .gemini), "共享预览保留全部引文且不提前确认原回答")
  let batch = room.discussion.begin(Participant.allCases, "未送达", explicit: false, files: [base], quotes: selected)
  room.input = ""
  room.draftQuotes = []
  for q in batch { room.pending[q.target] = Pending(question: q) }
  room.skip(.gpt)
  check(room.draftQuotes.isEmpty, "另一路仍在等确认时不提前恢复")
  room.skip(.gemini)
  check(room.draftQuotes == selected && room.input == "未送达" && room.attachments == [base],
        "两路均未送达，跳过后恢复全部引文、提问和附件")
}
do {
  let original = DiscussionLine("GPT", "@GPT 第一行\n第二行\n没选中的部分")
  let room = makeRoom([original])
  room.input = "@Gemini 还要改吗？"
  room.attachments = [base]
  room.quoteSelection("@GPT 第一行\n第二行", from: original.id)
  check(room.input == "@Gemini 还要改吗？" && room.recipients == [.gemini],
        "引用保留草稿，选区内的点名不改变接收方")
  check(room.attachments == [base] && room.pending.isEmpty && room.discussion.lines.count == 1,
        "选区引用不会自动发送或清空附件")
  check(room.draftQuotes.first?.sourceID == original.id && room.draftQuotes.first?.author == .gpt,
        "来源与接收方各自独立")
  room.discussion.sharing = false
  let request = room.discussion.begin([.gemini], "还要改吗？", quotes: room.draftQuotes)[0]
  check(request.body.contains("引用 GPT") && request.body.contains("> @GPT 第一行\n> 第二行\n\n还要改吗？")
    && !request.body.contains("没选中的部分"), "分别问只附带选中片段")
  check(request.line.text == room.input && request.line.quotes == room.draftQuotes, "问题与选区分别存储")
  room.discussion.accept(request, reply: "建议保留")
  check(!room.discussion.didReceive(original.id, .gemini), "局部引用不代表对方已读全文")
  let preview = room.discussion.sharingPreview(for: .gpt)
  check(preview.text.contains("引用 GPT") && preview.text.contains("还要改吗？"), "共享历史保留引用上下文")
  let board = NSPasteboard.withUniqueName()
  defer { board.releaseGlobally() }
  board.setString("旧文字", forType: .string)
  check(copiedSelection(on: board) { true } == nil, "没有有效选区时不引用原剪贴板")
  let quote = copiedSelection(on: board) {
    board.clearContents()
    board.setString("选区", forType: .string)
    return board.setString("<p>选区</p>", forType: .html)
  }
  check(quote == "选区" && board.string(forType: .string) == "旧文字", "选区引用后还原剪贴板")
}

do {
  var d = Discussion([])
  d.sharing = false
  let start = d.begin([.gemini], String(repeating: "长", count: 4100))[0]
  d.accept(start, reply: "完整回答")
  for i in 0..<35 {
    let q = d.begin([.gpt], "历史问题 \(i)")[0]
    d.accept(q, reply: "历史答复")
  }
  let rows = ResponseGroup.make(d.lines)
  check(ResponseGroup.pageEnd(rows, from: 0) == 2, "搜索历史时，大问题仍保留对应回答")
  check(ResponseGroup.pageEnd(rows, from: 2) == 26, "搜索历史时限制后续渲染量")
  check(ResponseGroup.pageEnd(rows, from: rows.count - 1) == rows.count, "搜索最后一条回答")
}
do {
  let longReply = """
    开头核心结论：双方已经达成共识。

    ## 一、详细推导

    这里有第一段分析过程。

    ```python
    def f(x):

        return x + 1
    ```

    | 指标 | A | B |
    | --- | --- | --- |
    | 准确率 | 96% | 84% |

    $$
    a + b = c
    $$

    最后一段核心建议：直接执行下一轮最小验证实验。
    """
  let midMath = StreamingMarkdown.split("推导如下：\n$$\na^2 + b^2")
  check(midMath.stable == ["推导如下："] && midMath.tail == "$$\na^2 + b^2" && midMath.openFence,
    "未闭合块级公式保留在尾部，前置段落已提交渲染")
  let closedMath = StreamingMarkdown.split("推导如下：\n$$\na^2 + b^2 = c^2\n$$")
  check(closedMath.stable == ["推导如下：", "$$\na^2 + b^2 = c^2\n$$"] && closedMath.tail.isEmpty && !closedMath.openFence,
    "块级公式闭合后立即提交渲染，无需等到回复结束")
  let inlineStream = StreamingMarkdown.split("第一段\n\n公式 $E = mc^2$ 正在输出")
  check(inlineStream.stable == ["第一段"] && inlineStream.tail == "公式 $E = mc^2$ 正在输出" && !inlineStream.openFence,
    "行内公式在当前段落内即可实时渲染")
  let openCode = StreamingMarkdown.split("说明\n```python\nprint(1)")
  check(openCode.stable == ["说明"] && openCode.openFence, "未闭合代码块暂用纯文本流式输出")
  let closedCode = StreamingMarkdown.split("说明\n```python\nprint(1)\n```\n后续")
  check(closedCode.stable == ["说明", "```python\nprint(1)\n```"] && closedCode.tail == "后续" && !closedCode.openFence,
    "闭合后的代码块立即提交富文本渲染")
  let cachedFirst = ReplyMarkdown.cached(longReply)
  let cachedSecond = ReplyMarkdown.cached(longReply)
  check(cachedFirst.count == cachedSecond.count && cachedFirst.count == ReplyMarkdown(longReply).parts.count,
    "Markdown 解析缓存结果与直接解析一致")
  let scrollState = TranscriptScrollState()
  let replyA = UUID()
  scrollState.updateVisibleTop(20)
  check(!scrollState.scrolledDown, "靠近顶部时不显示回到顶部按钮")
  scrollState.updateVisibleTop(180)
  check(scrollState.scrolledDown, "向下滚动后显示回到顶部按钮")
  scrollState.updateVisibleTop(0)
  check(!scrollState.scrolledDown, "滚回顶部后隐藏回到顶部按钮")
  let rowID = ResponseGroup.ID.message(replyA)
  scrollState.rowFrames[rowID] = CGRect(x: 0, y: 200, width: 600, height: 300)
  check(scrollState.readingPosition(at: 250) == ReadingPosition(row: rowID, offset: 50),
    "滚动停止时从静态帧计算阅读位置")

  // Bold containing inline code must not corrupt separator into bold
  let boldCode = ReplyMarkdown("**修改`Conversation.swift`**、**修改`ResponseBody.swift`**").parts
  if case let .markdown(markup, parser) = boldCode.first {
    let rendered = MainActor.assumeIsolated { parser.attributedString(for: markup) }
    check(String(rendered.characters) == "修改Conversation.swift、修改ResponseBody.swift",
      "加粗内含行内代码不破坏粗体边界")
  } else {
    check(false, "加粗内含行内代码应解析为 markdown")
  }

  // Indented code `a || b` must not receive zero-width space
  let indentedOr = ReplyMarkdown("    a || b").parts
  if case let .markdown(markup, parser) = indentedOr.first {
    let rendered = MainActor.assumeIsolated { parser.attributedString(for: markup) }
    check(!String(rendered.characters).contains("\u{200B}"), "缩进代码中的 || 不注入零宽空格")
  } else {
    check(false, "缩进代码应解析为 markdown")
  }

  // Triple-backtick inline code on a single line must not open an unclosed fence
  let inlineTriple = StreamingMarkdown.split("```foo``` is inline\n\n下一段")
  check(!inlineTriple.openFence && inlineTriple.stable.count == 1, "单行三反引号行内代码不误判为未闭合代码块")
  let mathWithTrailing = StreamingMarkdown.split("$$\na + b = c\n$$ where x > 0")
  check(!mathWithTrailing.openFence, "闭合公式后带文字也能正常闭合块级公式")

  // SVG must not be treated as a raster chat image
  check(!isChatImage(URL(fileURLWithPath: "/tmp/diagram.svg")), "SVG 不按位图内联，改为文件引用")

  // Mention completion & recipient replacement
  let mentionRoom = makeRoom()
  mentionRoom.input = "@GPT @ge"
  mentionRoom.complete(.gemini)
  check(mentionRoom.input == "@Gemini @GPT ", "补全第二个点名保留尾部空格")
  mentionRoom.input = "@GPT @g"
  mentionRoom.setRecipient(.gemini)
  check(mentionRoom.input == "@Gemini ", "存在候选项时点击单人切换按钮替换而非追加")

  // CodexApprovals: invalid network.enabled rejected; empty additionalPermissions allowed
  let approvals = CodexApprovals()
  let badNet = approvals.respond(.permissions, [
    "itemId": "p1",
    "permissions": ["network": ["enabled": "always"], "fileSystem": ["read": ["/tmp"]]],
  ]) { _ in ["accept"] }
  check((badNet["permissions"] as? JSON)?.isEmpty == true, "拒绝非布尔值的 network.enabled 权限")
  var prompted = false
  let benignExtra = approvals.respond(.command, [
    "itemId": "c1", "command": "echo ok",
    "additionalPermissions": ["network": ["enabled": false]],
  ]) { _ in prompted = true; return ["accept"] }
  check(prompted && benignExtra["decision"] as? String == "accept", "空的附加权限字段不误拒合法命令")

  // Conversation archiving
  let history = GroupHistory()
  history.isViewingOverride = { _ in false }
  let older = makeRoom()
  older.customTitle = "旧对话"
  older.lastActivity = Date().addingTimeInterval(-60)
  _ = older.discussion.begin([.gpt], "旧内容")
  let newer = makeRoom()
  newer.customTitle = "新对话"
  newer.lastActivity = Date()
  _ = newer.discussion.begin([.gpt], "归档搜索关键词")
  history.select(older)
  history.select(newer)
  history.save(older)
  history.save(newer)
  history.io.sync {}
  history.markUnread(newer)
  check(history.unread.contains(newer.id), "归档前可记未读")
  history.setArchived(newer.id, true)
  history.io.sync {}
  check(history.entries[newer.id]?.archived == true && !history.unread.contains(newer.id),
    "归档后标记已归档并清除未读")
  check(history.active?.id == older.id, "归档当前对话后自动切到最近未归档对话")
  check((try? history.storage.read(newer.id).archived) == true, "归档状态写入磁盘")
  history.markUnread(newer)
  check(!history.unread.contains(newer.id), "已归档对话不标未读")
  history.setArchived(newer.id, false)
  history.io.sync {}
  check(history.entries[newer.id]?.archived == false && (try? history.storage.read(newer.id).archived) == nil,
    "取消归档后恢复正常并落盘")
  history.setArchived(older.id, true)
  history.setArchived(newer.id, true)
  check(history.active == nil, "全部归档后清空当前选中")
  history.forget(older.id)
  history.forget(newer.id)

  // Dual-reply single-card switching, unseen indicator, jump lookup, and viewport selection
  let switchRoom = makeRoom()
  let dualQs = switchRoom.discussion.begin(Participant.allCases, "双答测试", explicit: false)
  let qID = dualQs[0].line.id
  for q in dualQs { switchRoom.pending[q.target] = Pending(question: q) }
  var dualRows = ResponseGroup.make(switchRoom.discussion.lines, pending: switchRoom.pending)
  let liveGroup = dualRows.last!
  check(liveGroup.isDual && switchRoom.activeReply(in: liveGroup) == .gpt,
    "双答默认展示左侧 GPT，避免中途自动跳切")
  switchRoom.finish(dualQs[1], reply: "Gemini 先完成")
  check(switchRoom.hasUnseenReply(.gemini, for: qID) && !switchRoom.hasUnseenReply(.gpt, for: qID),
    "后台另一方先完成时在切换标签上标记未读")
  dualRows = ResponseGroup.make(switchRoom.discussion.lines, pending: switchRoom.pending)
  check(switchRoom.activeReply(in: dualRows.last!) == .gpt, "另一方完成不抢切当前正在看的模型")
  switchRoom.selectReply(.gemini, for: qID)
  check(switchRoom.activeReply(in: dualRows.last!) == .gemini && !switchRoom.hasUnseenReply(.gemini, for: qID),
    "切换到 Gemini 后清除该侧未读提示")
  switchRoom.finish(dualQs[0], reply: "GPT 后完成")
  check(switchRoom.hasUnseenReply(.gpt, for: qID), "正在看 Gemini 时 GPT 完成则标记 GPT 未读")
  dualRows = ResponseGroup.make(switchRoom.discussion.lines)
  let completedGroup = dualRows.last!
  let gptReplyID = completedGroup.answer(.gpt)!.id
  let geminiReplyID = completedGroup.answer(.gemini)!.id
  check(completedGroup.participant(for: gptReplyID) == .gpt && completedGroup.participant(for: geminiReplyID) == .gemini,
    "可根据回答 ID 识别所属模型以支持搜索和引用自动切页")

  // Follow-up addition on hidden peer marks unseen and resolves participant
  let followQ = Question(
    target: .gpt, marker: "m", text: "跟进", body: "跟进", shared: [],
    line: dualQs[0].line, parallel: true, images: [], followUpTo: gptReplyID)
  switchRoom.selectReply(.gemini, for: qID)
  switchRoom.clearUnseenReply(.gpt, for: qID)
  switchRoom.finish(followQ, reply: "GPT 补充进展")
  dualRows = ResponseGroup.make(switchRoom.discussion.lines)
  let addedID = dualRows.last!.additions[.gpt]!.last!.id
  check(switchRoom.hasUnseenReply(.gpt, for: qID) && dualRows.last!.participant(for: addedID) == .gpt,
    "隐藏侧收到定时跟进补充后标记未读并可定位到对应模型")

  // Single-reply turn has no switcher and no unseen peer badge
  let singleQ = switchRoom.discussion.begin([.gemini], "单问测试")[0]
  switchRoom.pending[.gemini] = Pending(question: singleQ)
  switchRoom.finish(singleQ, reply: "单问回答")
  let allRows = ResponseGroup.make(switchRoom.discussion.lines)
  let singleGroup = allRows.last!
  check(!singleGroup.isDual && switchRoom.activeReply(in: singleGroup) == .gemini
    && !switchRoom.hasUnseenReply(.gemini, for: singleQ.line.id),
    "单问轮次不视为双答且不产生未读切换点")
  let turns = switchRoom.discussion.turnNumbers()
  check(turns[qID] == 1 && turns[singleQ.line.id] == 2, "每轮提问均能取到与提示词一致的轮次号")
  check(allRows.last!.hasTurnNumber, "回答分组预计算父问题轮次标记，避免每行扫描历史")

  // Incremental streaming splitter matches full split across chunked updates and resets
  let inc = StreamingMarkdown.Incremental()
  let streamChunks = [
    "第一段开头",
    "第一段开头，继续写。\n\n## 二级标题",
    "第一段开头，继续写。\n\n## 二级标题\n```swift\nlet x = 1",
    "第一段开头，继续写。\n\n## 二级标题\n```swift\nlet x = 1\n```\n$$\na+b=c\n$$\n收尾段落",
  ]
  for chunk in streamChunks {
    check(inc.split(chunk) == StreamingMarkdown.split(chunk), "增量流式切分结果与全量切分完全一致")
  }
  check(inc.split("重置后的新内容") == StreamingMarkdown.split("重置后的新内容"), "流式正文重置时增量切分自动回退重算")
  check(StreamingMarkdown.hasTable("| A | B |\n| --- | --- |\n| 1 | 2 |"), "识别流式表格尾段以走轻量文本渲染")

  // ReplyMarkdown.cached caches parsed AttributedString on repeated mounts
  let cachedParts = ReplyMarkdown.cached("**加粗**与`代码`")
  if case let .markdown(markup, parser) = cachedParts.first {
    let firstAttr = MainActor.assumeIsolated { parser.attributedString(for: markup) }
    let secondAttr = MainActor.assumeIsolated { parser.attributedString(for: markup) }
    check(firstAttr == secondAttr && String(firstAttr.characters) == "加粗与代码", "缓存的 Markdown 解析器复用已构建的 AttributedString")
  } else {
    check(false, "缓存 Markdown 应包含 markdown 分段")
  }
}
