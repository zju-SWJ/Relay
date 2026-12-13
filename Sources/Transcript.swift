import Cocoa

struct Message {
  let speaker: String
  let hint: String
  let files: [URL]
  let read: () throws -> String
  init(_ speaker: String, _ text: String, files: [URL] = [], read: (() throws -> String)? = nil) {
    self.speaker = speaker
    self.files = uniqueFiles(files + linkedFiles(text))
    self.hint = text.trimmingCharacters(in: .whitespacesAndNewlines)
    self.read = read ?? { text }
  }

  // For multi-selection, keep the file references next to their original speaker.
  func body(included: Set<URL> = [], showPaths: Bool = false) throws -> String {
    let text = try read().trimmingCharacters(in: .newlines)
    guard !text.isEmpty else { throw Fail("有消息未读到正文，请重新选择") }
    let paths = extraPaths(files.filter(included.contains), in: text)
    guard !paths.isEmpty else { return text }
    let names = paths.map { showPaths ? $0 : URL(fileURLWithPath: $0).lastPathComponent }
    let prefix = text == "〔附件〕" ? "" : text + "\n"
    return prefix + "〔附件〕" + names.joined(separator: "、")
  }
}
func userText(_ raw: String) -> String {
  let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
  let open = "<send_user_message_question_reply>"
  let close = "</send_user_message_question_reply>"
  if text.hasPrefix(open), text.hasSuffix(close) {
    let body = text.dropFirst(open.count).dropLast(close.count)
    guard let replies = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [JSON],
      !replies.isEmpty, replies.allSatisfy({ $0["answer"] is String })
    else { return "〔无法解析问答卡片〕" }
    return replies.compactMap { $0["answer"] as? String }.joined(separator: "\n")
  }
  if text.hasPrefix("# Files mentioned by the user:")
    || text.hasPrefix("# Files pasted by the user:")
  {
    let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    guard let marker = lines.firstIndex(of: "## My request:") else { return "〔仅附件〕" }
    let request = lines.dropFirst(marker + 1).joined(separator: "\n").trimmingCharacters(
      in: .whitespacesAndNewlines)
    return request.isEmpty ? "〔仅附件〕" : request
  }
  return raw
}

func codexHistory(_ info: JSON) throws -> [Message] {
  guard let turns = info["turns"] as? [JSON] else { throw Fail("无法读取 Codex 对话记录") }
  var result = [Message]()
  // Keep each user input (including steer) even if its turn is still active.
  for turn in turns {
    for item in (turn["items"] as? [JSON] ?? []) {
      if item["type"] as? String == "userMessage" {
        let content = item["content"] as? [JSON] ?? []
        let parts = content.filter { $0["type"] as? String == "text" }
          .compactMap { $0["text"] as? String }.map(userText).filter { !$0.isEmpty }
        let files = sourceFiles(content)
        var text = parts.joined(separator: "\n")
        if !files.isEmpty {
          if text.isEmpty { text = "〔附件〕" }
        } else if text.isEmpty {
          text = "〔仅附件或非文本内容〕"
        } else if parts.count < content.count && text != "〔仅附件〕" {
          text += "\n〔非文本内容省略〕"
        }
        result.append(Message("我", text, files: files))
      } else if turn["status"] as? String == "completed",
        item["type"] as? String == "agentMessage", item["phase"] as? String == "final_answer",
        let text = item["text"] as? String, !text.isEmpty,
        !text.hasPrefix("::browser-complete{")
      {
        result.append(Message("GPT", text))
      }
    }
  }
  return result
}

func excerpt(_ messages: [Message], model: String, files: [URL] = []) throws -> String {
  guard !messages.isEmpty else { throw Fail("没有选中消息") }
  let included = messages.count > 1 ? Set(files) : []
  let blocks = try messages.map { m in
    let text = try m.body(included: included)
    return "【\(m.speaker)】\n> " + text.components(separatedBy: .newlines).joined(separator: "\n> ")
  }
  return "【以下是我和 \(model) 的对话摘录，仅供讨论】\n\n" + blocks.joined(separator: "\n\n")
    + "\n\n【历史对话摘录结束】\n\n"
}

private func isTimestamp(_ text: String) -> Bool {
  text.range(
    of: #"^(?:[0-9]+(?:s|m|h|d|w|mo|y) ago|just now|now)$"#,
    options: [.regularExpression, .caseInsensitive]) != nil
}

func messageHint(_ strings: [String]) -> String {
  var lines = strings
  if lines.count > 1, let last = lines.last, isTimestamp(last) { lines.removeLast() }
  return lines.isEmpty ? "（无文字预览）" : lines.joined(separator: " ")
}

// The next speaker heading is too late to end a message. A tool log or the
// composer can appear after the message's own actions and before that heading.
struct AGTranscript {
  private struct Block {
    let mine: Bool
    var strings = [String]()
    var files = [URL]()
    var ended = false
  }
  private var block: Block?
  private var messages = [Message]()
  private var turnStart = 0
  var running = false
  var collecting: Bool { block?.ended == false }
  var awaitingUserCopy: Bool { block?.mine == true }

  mutating func begin(mine: Bool) {
    end()
    if mine { turnStart = messages.count }
    block = Block(mine: mine)
  }

  mutating func text(_ value: String) {
    guard collecting, !value.isEmpty else { return }
    if isTimestamp(value), let b = block, b.mine, !b.strings.isEmpty || !b.files.isEmpty {
      block?.ended = true
    } else {
      block?.strings.append(value)
    }
  }
  mutating func file(_ url: URL) {
    if collecting && url.isFileURL { block?.files.append(url) }
  }
  mutating func end(mine: Bool? = nil, read: (([String]) throws -> String)? = nil) {
    guard let b = block else { return }
    block = nil
    let copy = mine == b.mine ? read : nil
    // A native attachment-only question may have no Copy action.
    if b.mine && b.strings.isEmpty && !b.files.isEmpty && (b.ended || copy != nil) {
      messages.append(Message("我", "〔附件〕", files: b.files))
      return
    }
    guard !b.strings.isEmpty else { return }
    guard let copy else {
      if b.mine && b.ended {
        messages.append(Message("我", b.strings.joined(separator: "\n"), files: b.files))
      }
      return
    }
    messages.append(
      Message(b.mine ? "我" : "Gemini", b.strings.joined(separator: " "), files: b.files) {
        try copy(b.strings)
      })
  }
  mutating func finish() -> [Message] {
    end()
    // A response toolbar can appear before generation stops. Keep earlier turns.
    if running {
      while messages.count > turnStart && messages.last?.speaker == "Gemini" {
        messages.removeLast()
      }
    }
    return messages
  }
}

extension Pair {
  func agHistory(_ root: AX) throws -> [Message] {
    var transcript = AGTranscript()
    func reader(_ button: AX) -> ([String]) throws -> String {
      { try self.copyAG(root, button, visible: $0) }
    }
    func visit(_ node: AX, _ depth: Int, inButton: Bool = false) {
      guard depth <= 35 else { return }
      let kind = role(node)
      let name = label(node)
      if name == "Sidebar" { return }
      if kind == "AXHeading", name == "You said" || name == "Agent said" {
        transcript.begin(mine: name == "You said")
        return
      }
      if kind == "AXButton", stopButton(node) {
        transcript.running = true
        return
      }
      if kind == "AXTextArea" {
        transcript.end()
        return
      }
      if name == "Response actions" {
        let button = find(node, 0) { role($0) == "AXButton" && label($0) == "Copy" }
        transcript.end(mine: false, read: button.map(reader))
        return
      }
      if kind == "AXButton", name == "Copy", transcript.awaitingUserCopy {
        transcript.end(mine: true, read: reader(node))
        return
      }
      if kind == "AXProgressIndicator" || kind == "AXDisclosureTriangle"
        || (kind == "AXGroup" && ["Tool calls", "Thinking", "Running"].contains(name))
      {
        return
      }
      if transcript.collecting {
        if kind == "AXStaticText" {
          if !inButton {
            transcript.text(str(node, "AXValue").trimmingCharacters(in: .whitespacesAndNewlines))
          }
          return
        }
        if kind == "AXImage" || kind == "AXLink"
          || (kind == "AXButton" && transcript.awaitingUserCopy)
        {
          if let url = attr(node, "AXURL") as? URL, url.isFileURL {
            transcript.file(url)
          } else {
            let path = str(node, "AXHelp")
            if path.hasPrefix("/"), !path.contains("\n") {
              transcript.file(URL(fileURLWithPath: path))
            }
          }
        }
      }
      if kind == "AXButton" && !transcript.collecting { return }
      for child in children(node) {
        visit(child, depth + 1, inButton: inButton || kind == "AXButton")
      }
    }
    visit(try web(root), 0)
    return transcript.finish()
  }
}
