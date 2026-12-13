import AppKit
import SwiftUI

struct MessageSelection {
  var indices = IndexSet()
  var anchor: Int?
  mutating func tap(_ index: Int, shift: Bool) {
    if shift, let anchor {
      indices.insert(integersIn: min(anchor, index)...max(anchor, index))
    } else if indices.contains(index) {
      indices.remove(index)
      anchor = nil
    } else {
      indices.insert(index)
      anchor = index
    }
  }
  func picked(_ messages: [Message]) -> [Message] {
    indices.map { messages[$0] }
  }
}

struct TranscriptRow: View {
  let message: Message
  let selected: Bool
  let toggle: () -> Void
  @State private var expanded = false
  @State private var hovered = false
  private var mine: Bool { message.speaker == "我" }
  private var snippet: String {
    var breaks = 0
    let start = message.hint.prefix(440).prefix { ch in
      if ch.isNewline { breaks += 1 }
      return breaks < 7
    }
    return start.endIndex == message.hint.endIndex ? message.hint : String(start) + "…"
  }
  private func preview(_ text: String) -> Text {
    guard !mine,
      let rich = try? AttributedString(
        markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
    else {
      return Text(verbatim: text)
    }
    var display = rich
    display.link = nil
    return Text(display)
  }
  private var mark: some View {
    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
      .font(.system(size: 17, weight: .medium))
      .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(hovered ? 0.9 : 0.46))
      .padding(.top, mine ? 9 : 0)
  }
  var body: some View {
    let short = snippet
    VStack(alignment: mine ? .trailing : .leading, spacing: 6) {
      Button(action: toggle) {
        HStack(alignment: .top, spacing: 10) {
          if mine { Spacer(minLength: 32) } else { mark }
          VStack(alignment: .leading, spacing: 5) {
            if !mine {
              Text(message.speaker).font(.system(size: 12, weight: .semibold)).foregroundStyle(
                .secondary)
            }
            preview(expanded ? message.hint : short)
              .font(.system(size: 16)).lineSpacing(5)
              .multilineTextAlignment(.leading)
              .fixedSize(horizontal: false, vertical: true)
              .padding(.horizontal, mine ? 15 : 0)
              .padding(.vertical, mine ? 10 : 0)
              .background(
                mine ? Color.blue.opacity(0.11) : Color.clear,
                in: RoundedRectangle(cornerRadius: 17, style: .continuous))
          }
          if mine { mark } else { Spacer(minLength: 14) }
        }.contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityValue(selected ? "已选" : "未选")
      if !message.files.isEmpty && !selected {
        Label(
          message.files.map(\.lastPathComponent).joined(separator: "、"), systemImage: "paperclip"
        )
        .font(.callout).lineLimit(1).foregroundStyle(.secondary).padding(
          mine ? .trailing : .leading, 29)
      }
      if short != message.hint {
        Button(expanded ? "收起" : "展开") { expanded.toggle() }
          .buttonStyle(.link).font(.callout).padding(mine ? .trailing : .leading, 29)
      }
    }
    .padding(.horizontal, 9).padding(.vertical, 7)
    .background(
      selected
        ? Color.accentColor.opacity(0.065) : hovered ? Color.secondary.opacity(0.06) : Color.clear,
      in: RoundedRectangle(cornerRadius: 13)
    )
    .onHover { hovered = $0 }
  }
}

struct Picked {
  let messages: [Message]
  let files: [URL]
  var discuss = false
}
struct FileChoice {
  var added = [URL]()
  var checked = [URL]()
  mutating func add(_ urls: [URL]) {
    added = uniqueFiles(added + urls)
    checked = uniqueFiles(checked + urls)
  }
  mutating func update(_ suggestions: [URL], previously: Set<URL>) {
    keep(suggestions)
    let automatic = suggestions.filter { file in
      !previously.contains(file)
        && (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        && FileManager.default.isReadableFile(atPath: file.path)
    }
    checked = uniqueFiles(checked + automatic)
  }
  mutating func keep(_ suggestions: [URL]) {
    let visible = Set(added + suggestions)
    checked.removeAll { !visible.contains($0) }
  }
  mutating func toggle(_ url: URL, on: Bool) {
    if on {
      checked = uniqueFiles(checked + [url])
    } else {
      checked.removeAll { $0 == url }
      added.removeAll { $0 == url }
    }
  }
}
struct ConversationPicker: View {
  let messages: [Message]
  let model: String
  let pair: Pair
  let finish: (Picked?) -> Void
  @State var selection = MessageSelection()
  @State var files = FileChoice()
  @State private var problem = ""
  private var target: String { model == "GPT" ? "Gemini" : "GPT" }
  private var targetName: String { model == "GPT" ? pair.agName : pair.codexName }
  private var sourceName: String { model == "GPT" ? pair.codexName : pair.agName }
  private var suggestions: [URL] { uniqueFiles(selection.picked(messages).flatMap(\.files)) }
  private func pickFile() {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = false
    if panel.runModal() == .OK {
      files.add(panel.urls)
      problem = ""
    }
  }
  private func confirm(_ discuss: Bool = false) {
    guard !selection.indices.isEmpty else { return }
    do {
      try Draft.validateFiles(files.checked)
      finish(
        Picked(
          messages: selection.picked(messages), files: files.checked, discuss: discuss))
    } catch { problem = (error as? Fail)?.description ?? error.localizedDescription }
  }
  private var selectionSummary: String {
    let count = "\(selection.indices.count) 条消息"
    return files.checked.isEmpty ? count : count + " · \(files.checked.count) 个附件"
  }
  private var header: some View {
    HStack(spacing: 10) {
      VStack(alignment: .leading, spacing: 4) {
        Text(pair.nickname ?? (sourceName.isEmpty ? "我和 \(model) 的对话" : sourceName))
          .font(.system(size: 15, weight: .semibold)).lineLimit(1)
        HStack(spacing: 6) {
          Text(model).fixedSize()
          Image(systemName: "arrow.right").imageScale(.small)
          Text(target).fontWeight(.medium).fixedSize()
          if !targetName.isEmpty { Text("· " + targetName).lineLimit(1).truncationMode(.middle) }
        }.font(.callout).foregroundStyle(.secondary)
      }
      Spacer()
      Text("⇧ 连选").font(.callout).foregroundStyle(.secondary).fixedSize()
    }.padding(.horizontal, 20).padding(.vertical, 12).help(pair.details)
  }
  private var transcript: some View {
    ScrollView {
      LazyVStack(spacing: 9) {
        ForEach(messages.indices, id: \.self) { i in
          TranscriptRow(message: messages[i], selected: selection.indices.contains(i)) {
            let previous = Set(suggestions)
            selection.tap(i, shift: NSEvent.modifierFlags.contains(.shift))
            files.update(suggestions, previously: previous)
            problem = ""
          }
        }
      }.padding(.horizontal, 18).padding(.vertical, 14).frame(maxWidth: 1120).frame(
        maxWidth: .infinity)
    }.defaultScrollAnchor(.bottom, for: .initialOffset)
      .background(Color(nsColor: .textBackgroundColor))
  }
  @ViewBuilder private var attachments: some View {
    let candidates = uniqueFiles(suggestions + files.added)
    if !candidates.isEmpty {
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Text("附件").font(.headline)
          Text("共 \(candidates.count) 个").font(.callout).foregroundStyle(.secondary)
          Spacer()
          Text("群聊只附文件路径").font(.callout).foregroundStyle(.secondary)
        }.frame(height: 23)
        ScrollView {
          VStack(spacing: 0) {
            ForEach(candidates, id: \.self) { url in
              HStack(spacing: 12) {
                Toggle(
                  isOn: Binding(
                    get: { files.checked.contains(url) },
                    set: { on in
                      files.toggle(url, on: on)
                      problem = ""
                    })
                ) {
                  Text(verbatim: url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                }.toggleStyle(.checkbox).layoutPriority(1)
                Spacer(minLength: 0)
                Text(verbatim: url.deletingLastPathComponent().path).font(.caption).foregroundStyle(
                  .secondary
                )
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: 205, alignment: .trailing)
              }.frame(height: 26).help(url.path)
            }
          }
        }.frame(height: CGFloat(min(4, candidates.count)) * 26)
      }.padding(.horizontal, 20).padding(.vertical, 9)
      Divider()
    }
  }
  var body: some View {
    VStack(spacing: 0) {
      header
      Divider()
      transcript
      Divider()
      attachments
      if !problem.isEmpty {
        Text(problem).foregroundStyle(.red).font(.callout).lineLimit(2).help(problem).padding(
          .horizontal, 20
        ).padding(.top, 8)
      }
      HStack(spacing: 10) {
        Button(action: pickFile) { Label("添加附件", systemImage: "paperclip") }.buttonStyle(
          .borderless)
        if !selection.indices.isEmpty || !files.checked.isEmpty {
          Divider().frame(height: 14)
          Text(selectionSummary).lineLimit(1).font(.callout).foregroundStyle(.secondary)
          Button("清空") {
            selection = MessageSelection()
            files = FileChoice()
            problem = ""
          }.buttonStyle(.link)
        }
        Spacer(minLength: 4)
        Button("取消") { finish(nil) }.keyboardShortcut(.cancelAction).controlSize(.large)
        if !selection.indices.isEmpty {
          let current = groups.room(for: pair)
          let busy = current?.pending.isEmpty == false
          Button(current == nil ? "开始群聊" : "添加到群聊") { confirm(true) }
            .controlSize(.large).fixedSize().disabled(busy)
            .help(busy ? "请等本轮结束后再添加内容。" : files.checked.isEmpty ? "带着选中的消息一起聊。" : "群聊会附上文件路径。")
        }
        Button("发给 \(target)", action: { confirm() }).keyboardShortcut(.defaultAction).buttonStyle(
          .borderedProminent
        ).controlSize(.large)
          .disabled(selection.indices.isEmpty).help("在 \(target) 中按回车发送")
      }.padding(.horizontal, 20).padding(.vertical, 13)
    }.frame(minWidth: 630, minHeight: files.added.isEmpty && suggestions.isEmpty ? 290 : 380)
      .background(Color(nsColor: .windowBackgroundColor))
  }
}
func selectMessages(_ messages: [Message], pair: Pair, model: String) throws -> Picked? {
  guard !messages.isEmpty else { throw Fail("没有可转发的消息") }
  let window = RelayWindow(title: "转发消息", resizable: true)
  var result: Picked?
  let picker = ConversationPicker(
    messages: messages, model: model, pair: pair,
    finish: { choice in
      result = choice
      NSApp.stopModal()
    })
  log("转发 · 选择消息")
  window.present(picker, reading: .picker)
  return result
}
