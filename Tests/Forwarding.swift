// Synthetic payloads only. The files exist so a leaked link would actually be selected.
func testForwarding() throws {
  let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).standardizedFileURL
  let mine = root.appendingPathComponent("Discussion.swift")
  let agent = root.appendingPathComponent("Conversation.swift")
  let log = root.appendingPathComponent("main.swift")
  let input: JSON = [
    "type": "userMessage",
    "content": [
      ["type": "text", "text": "好"], ["type": "localFile", "path": mine.path],
    ],
  ]
  let steer: JSON = ["type": "userMessage", "content": [["type": "text", "text": "等等"]]]
  let progress: JSON = ["type": "agentMessage", "phase": "commentary", "text": "[日志](\(log.path))"]
  let reply: JSON = [
    "type": "agentMessage", "phase": "final_answer", "text": "[结果](\(agent.path))",
  ]
  let items: [JSON] = [
    input, progress, ["type": "commandExecution", "text": log.path],
    ["type": "reasoning", "text": "Thinking"], steer, reply,
  ]
  for status in ["inProgress", "interrupted", "failed", "completed"] {
    let messages = try codexHistory(["turns": [["items": items, "status": status]]])
    check(
      messages.map(\.speaker) == (status == "completed" ? ["我", "我", "GPT"] : ["我", "我"]),
      "只收正式回复 " + status)
    check(
      messages[0].files == [mine] && messages[1].files.isEmpty && messages[1].hint == "等等", "追问附件隔离"
    )
    check(!messages.flatMap(\.files).contains(log), "不采集工具输出")
    if status == "completed" { check(messages.last?.files == [agent], "正式回复保留链接") }
  }

  func copy(_ fragments: [String]) -> String { fragments.joined(separator: " ") }
  var feed = AGTranscript()
  feed.begin(mine: true)
  feed.file(mine)
  feed.text("好")
  feed.text("just now")
  feed.file(log)
  feed.end(mine: true, read: copy)
  feed.text("Thinking…")
  feed.file(log)
  feed.text("[日志](\(log.path))")
  var before = feed
  let userOnly = before.finish()
  check(
    userOnly.count == 1 && userOnly[0].files == [mine] && userOnly[0].hint == "好", "发送后阶段不拼入用户气泡")
  check(try userOnly[0].read() == "好", "短消息正文独立")
  feed.begin(mine: false)
  feed.text("结果")
  feed.file(agent)
  var partial = feed
  check(partial.finish().count == 1, "没有回复操作栏时不展示半条回复")
  feed.end(mine: false, read: copy)
  feed.text("输入框内容")
  feed.file(log)
  var busy = feed
  busy.running = true
  check(busy.finish().count == 1, "停止按钮仍在时不收最后的模型回复")
  let finished = feed.finish()
  check(finished.count == 2 && finished[1].files == [agent] && finished[1].hint == "结果", "回复只取自身文件")
  feed.begin(mine: true)
  feed.text("再来")
  feed.end(mine: true, read: copy)
  feed.begin(mine: false)
  feed.text("Running")
  feed.file(log)
  feed.running = true
  let active = feed.finish()
  check(active.map(\.hint) == ["好", "结果", "再来"], "新一轮运行保留历史成品和当前问题")
  var files = FileChoice()
  let all = uniqueFiles(finished.flatMap(\.files))
  files.update(all, previously: [])
  check(files.checked == [mine, agent], "实际勾选无日志文件")
  let quoted = try excerpt(finished, model: "Gemini", files: files.checked)
  let parts = quoted.components(separatedBy: "【Gemini】")
  check(
    parts.count == 2 && parts[0].contains(mine.lastPathComponent)
      && !parts[0].contains(agent.lastPathComponent) && parts[1].contains(agent.lastPathComponent),
    "多选按说话人标出附件")
  let groupBody = try finished[0].body(included: Set(files.checked), showPaths: true)
  check(groupBody.contains(mine.path) && !groupBody.contains(agent.path), "群聊路径归属正确")
  files.update(userOnly[0].files, previously: Set(all))
  let draft = Draft(
    text: try excerpt(userOnly, model: "Gemini", files: files.checked), files: files.checked)
  check(
    files.checked == [mine] && !draft.body.contains(log.path) && !draft.body.contains(agent.path)
      && !draft.body.contains("Thinking"), "取消模型回复后不带模型附件")
  var attachmentOnly = AGTranscript()
  attachmentOnly.begin(mine: true)
  attachmentOnly.file(mine)
  attachmentOnly.text("1m ago")
  attachmentOnly.file(log)
  check(attachmentOnly.finish().first?.files == [mine], "仅附件也不混入运行文件")
}
try testForwarding()
