import Cocoa

func up(_ e: AX) -> AX? {
  guard let p = attr(e, "AXParent") else { return nil }
  return (p as! AX)
}
func isBtn(_ e: AX) -> Bool {
  ["AXButton", "AXPopUpButton", "AXComboBox", "AXMenuButton"].contains(role(e))
}
// A rich message input can split the text around links and expose only a
// portion in AXValue. Only accept an independent read of the entire draft.
func sameDraft(_ actual: String, _ expected: String) -> Bool {
  actual.trimmingCharacters(in: .newlines) == expected.trimmingCharacters(in: .newlines)
}

func fullTextRange(_ field: AX) -> String? {
  guard let count = attr(field, "AXNumberOfCharacters") as? Int, count > 0 else { return nil }
  var r = CFRange(location: 0, length: count)
  guard let range = AXValueCreate(.cfRange, &r) else { return nil }
  var result: CFTypeRef?
  guard
    AXUIElementCopyParameterizedAttributeValue(
      field, "AXStringForRange" as CFString, range, &result) == .success
  else { return nil }
  return result as? String
}

func draftFragments(_ field: AX) -> [String]? {
  var parts = [String]()
  func collect(_ node: AX) -> Bool {
    switch role(node) {
    case "AXStaticText":
      guard let value = attr(node, "AXValue") as? String else { return false }
      parts.append(value)
    case "AXTextArea", "AXGroup", "AXLink":
      let nodes = children(node)
      if nodes.isEmpty, role(node) == "AXLink", let link = attr(node, "AXURL") as? URL {
        parts.append(link.absoluteString)
      } else {
        guard !nodes.isEmpty, nodes.allSatisfy(collect) else { return false }
      }
    default: return false
    }
    return true
  }
  return collect(field) ? parts : nil
}

func matchesText(_ field: AX, _ expected: String) -> Bool {
  guard let value = attr(field, "AXValue") as? String else { return false }
  if sameDraft(value, expected) { return true }
  guard label(field) == "Message input" else { return false }
  if let text = fullTextRange(field), sameDraft(text, expected) { return true }
  guard let parts = draftFragments(field) else { return false }
  return sameDraft(parts.joined(), expected) || sameDraft(parts.joined(separator: "\n"), expected)
}

func isAttachmentLabel(_ value: String) -> Bool {
  let v = value.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
  return v == "remove" || ["移除", "删除附件", "删除图片", "remove "].contains { v.hasPrefix($0) }
}
func fileIndicators(_ area: AX) -> [String] {
  scan(area).filter { isBtn($0) }.map(label).filter(isAttachmentLabel)
}
func requireEmptyAttachments(_ field: AX, _ appID: String) throws {
  guard fileIndicators(editorArea(field, appID)).isEmpty else {
    throw Fail("目标输入框已有附件，请先在原窗口确认。没有发送。")
  }
}
func editorArea(_ editor: AX, _ appID: String) -> AX {
  var e = editor
  for _ in 0..<(appID == codexID ? 2 : 3) {
    guard let p = up(e), role(p) != "AXWebArea" else { break }
    if find(p, 0, { role($0) == "AXHeading" && label($0) == "Conversation Log" }) != nil { break }
    e = p
  }
  return e
}

func pasteImages(
  _ images: [URL], draft: String, root: AX, appID: String, editor: (AX) throws -> AX
)
  throws
{
  for (i, url) in images.enumerated() {
    try autoreleasepool {
      guard let data = NSImage(contentsOf: url)?.tiffRepresentation else {
        throw Fail("图片读取失败，请检查输入框。")
      }

      let field = try editor(root)
      guard matchesText(field, draft), isFront(appID),
        let bar = attr(root, "AXMenuBar"),
        let paste = find(
          bar as! AX, 0, { role($0) == "AXMenuItem" && ["Paste", "粘贴"].contains(label($0)) })
      else { throw Fail("目标已变化，附件未继续添加") }
      let before = fileIndicators(editorArea(field, appID)).count
      AXUIElementSetAttributeValue(field, "AXFocused" as CFString, kCFBooleanTrue)
      pause(0.1)
      let image = NSPasteboardItem()
      guard image.setData(data, forType: .tiff) else { throw Fail("无法复制图片") }
      try withPaste(image) {
        guard isFront(appID), attr(field, "AXFocused") as? Bool == true,
          CFEqual(field, try editor(root)), matchesText(field, draft)
        else { throw Fail("输入框已变化") }
        try press(paste)
        var ok = false
        for _ in 0..<20 {
          pause(0.15)
          guard isFront(appID) else { throw Fail("已切换窗口") }
          let next = try role(field).isEmpty ? editor(root) : field
          guard matchesText(next, draft) else { break }
          if fileIndicators(editorArea(next, appID)).count == before + 1 {
            ok = true
            break
          }
        }
        guard ok else { throw Fail("无法确认第 \(i+1) 张图片，请检查输入框。") }
      }
    }
  }
}
