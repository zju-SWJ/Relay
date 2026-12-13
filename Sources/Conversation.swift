import AppKit
import UniformTypeIdentifiers
import SwiftUI

struct Face: View {
  let model: Participant
  var size: CGFloat = 21
  var monochrome = false
  private static let icons: [Participant: NSImage] = {
    var icons = [Participant: NSImage]()
    for model in Participant.allCases {
      let name = model == .gpt ? "openai" : "gemini-color"
      if let url = Bundle.main.url(forResource: name, withExtension: "png"),
        let image = NSImage(contentsOf: url)
      {
        image.isTemplate = model == .gpt
        icons[model] = image
      }
    }
    return icons
  }()
  var body: some View {
    Group {
      if let icon = Self.icons[model] {
        Image(nsImage: icon).resizable().renderingMode(monochrome || model == .gpt ? .template : .original)
          .interpolation(.high)
      } else {
        Image(systemName: model == .gpt ? "circle.hexagongrid.fill" : "sparkle").resizable()
      }
    }.frame(width: size, height: size).accessibilityHidden(true)
  }
}

struct ResponseBody: View, Equatable {
  let text: String
  private var formatted: Text {
    var code = false
    var body = AttributedString()
    for raw in text.components(separatedBy: "\n") {
      if raw.hasPrefix("```") {
        code.toggle()
        continue
      }
      if !body.characters.isEmpty { body.append(AttributedString("\n")) }
      if code {
        var line = AttributedString(raw)
        line.font = .system(size: 13, design: .monospaced)
        body.append(line)
        continue
      }
      let heading = ["### ", "## ", "# "].first(where: { raw.hasPrefix($0) })
      let source =
        heading.map { String(raw.dropFirst($0.count)) }
        ?? (raw.hasPrefix("- ") ? "•  " + raw.dropFirst(2) : raw)
      var line =
        (try? AttributedString(
          markdown: source,
          options: .init(
            interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(source)
      if heading != nil { line.font = .system(size: 16, weight: .semibold) }
      body.append(line)
    }
    return Text(body)
  }
  var body: some View {
    formatted.lineSpacing(6).textSelection(.enabled)
      .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
  }
}

private struct ReceiptButton: View {
  let receipt: Receipt
  let room: Room
  @State private var showing = false
  private var name: String { receipt.target.rawValue }
  private var title: String {
    receipt.confirmed ? "\(name) 已收到" : "尚未确认 \(name) 收到"
  }
  private var detail: String {
    if receipt.confirmed { return "\(name) 已回复包含这条消息全文的提问。" }
    if receipt.questionID != nil { return "提问中附有全文，尚未收到对应回复。" }
    if !room.discussion.sharing { return "共享已关闭。重新开启后，下次问 \(name) 时会附上这条回复。" }
    return "下次在群聊里问 \(name) 时，会附上这条消息的全文。"
  }
  var body: some View {
    Button {
      showing.toggle()
    } label: {
      HStack(spacing: 5) {
        Image(systemName: "arrow.right")
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(Color.secondary.opacity(0.8))
        Face(model: receipt.target, size: 16, monochrome: !receipt.confirmed)
          .foregroundStyle(receipt.confirmed ? Color.primary : Color.secondary.opacity(0.55))
      }.fixedSize().frame(height: 26).padding(.horizontal, 3)
        .contentShape(Rectangle())
    }.buttonStyle(.plain)
      .accessibilityLabel(title)
      .help(title + "。 " + detail)
      .accessibilityHint("查看同步详情")
      .popover(isPresented: $showing, arrowEdge: .bottom) {
        VStack(alignment: .leading, spacing: 10) {
          Text(title).font(.headline)
          Text(detail).fixedSize(horizontal: false, vertical: true)
          if let id = receipt.questionID,
            let item = room.discussion.lines.first(where: { $0.id == id })
          {
            Divider()
            Text(receipt.confirmed ? "随这次提问送达" : "本次提问").font(.caption).foregroundStyle(.secondary)
            Text(verbatim: item.text).lineLimit(6).textSelection(.enabled)
          }
        }.frame(width: 270, alignment: .leading).padding(16)
      }
  }
}

private struct SeparateGlyph: View {
  var body: some View {
    VStack(spacing: 1.5) {
      Path { hat in
        hat.move(to: CGPoint(x: 4, y: 7))
        hat.addLine(to: CGPoint(x: 6, y: 1))
        hat.addQuadCurve(to: CGPoint(x: 8, y: 0.2), control: CGPoint(x: 6.5, y: -0.4))
        hat.addQuadCurve(to: CGPoint(x: 14, y: 0.2), control: CGPoint(x: 11, y: 1.5))
        hat.addQuadCurve(to: CGPoint(x: 16, y: 1), control: CGPoint(x: 15.5, y: -0.4))
        hat.addLine(to: CGPoint(x: 18, y: 7))
        hat.closeSubpath()
      }.fill().frame(width: 22, height: 7)
      Capsule().frame(width: 22, height: 1.5)
      HStack(spacing: 0) {
        Circle().strokeBorder(lineWidth: 1.5)
        Rectangle().frame(width: 2.5, height: 1.5)
        Circle().strokeBorder(lineWidth: 1.5)
      }.frame(width: 17.5, height: 7.5)
    }.fixedSize()
  }
}

extension View {
  @ViewBuilder func questionBorder(_ separate: Bool, radius: CGFloat) -> some View {
    if separate {
      self.overlay {
        RoundedRectangle(cornerRadius: radius)
          .strokeBorder(Color.blue.opacity(0.52), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
          .allowsHitTesting(false)
      }.accessibilityHint("分别问，发送时未附带群聊记录。")
        .help("分别问，发送时未附带群聊记录。")
    } else { self }
  }
}

struct RoomLine: View {
  let files: [URL]
  let speaker: String
  let text: String
  var regarding: String? = nil
  var setting: String? = nil
  var independent = false
  @Environment(\.colorScheme) private var scheme
  var body: some View {
    if let model = Participant(rawValue: speaker) {
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 9) {
          Face(model: model)
          Text(speaker).font(.system(size: 16, weight: .semibold))
          if let setting {
            Text(setting).font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
              .lineLimit(1).help("本轮读取到的模型配置 · " + setting)
          }
          if let regarding {
            Image(systemName: "arrowshape.turn.up.left").font(.caption).foregroundStyle(.secondary)
            Text(regarding).lineLimit(1).font(.callout).foregroundStyle(.secondary).help(regarding)
          }
          Spacer(minLength: 0)
        }
        if !text.isEmpty {
          ResponseBody(text: text).equatable().frame(maxWidth: 892, alignment: .leading)
        }
        if !files.isEmpty { AttachmentStrip(files: files, reply: true) }
      }.frame(maxWidth: .infinity, alignment: .leading)
    } else {
      Text(verbatim: text).textSelection(.enabled).lineSpacing(4)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 15).padding(.vertical, 11)
          .background(Color.blue.opacity(scheme == .dark ? 0.23 : 0.10), in: RoundedRectangle(cornerRadius: 18))
          .questionBorder(independent, radius: 18)
          .padding(.leading, 44).frame(maxWidth: .infinity, alignment: .trailing)
    }
  }
}

// Keep the original timeline for delivery. Only group adjacent sibling answers for display.
struct ResponseGroup: Identifiable {
  let first: DiscussionLine
  var second: DiscussionLine?
  var id: UUID { first.id }
  func answer(_ model: Participant) -> DiscussionLine? {
    if first.speaker == model.rawValue { return first }
    return second?.speaker == model.rawValue ? second : nil
  }
  static func make(_ lines: [DiscussionLine]) -> [ResponseGroup] {
    var rows = [ResponseGroup]()
    for line in lines {
      if let common = line.parallelID, rows.last?.first.parallelID == common {
        rows[rows.count - 1].second = line
      } else {
        rows.append(ResponseGroup(first: line))
      }
    }
    return rows
  }
}

struct RoomView: View {
  @ObservedObject var room: Room
  let sideBySide: Bool
  @State private var position = ScrollPosition(idType: UUID.self)
  @State private var dropping = false
  @FocusState var editing: Bool
  @State private var following = true
  @State private var scrolling = false
  private var paper: Color { Color(nsColor: .textBackgroundColor) }
  private var empty: some View {
    VStack(spacing: 16) {
      HStack(spacing: 15) {
        Face(model: .gpt, size: 32)
        Image(systemName: "arrow.left.arrow.right").font(.system(size: 16, weight: .medium))
          .foregroundStyle(.tertiary)
        Face(model: .gemini, size: 34)
      }.padding(.bottom, 5)
      if room.pair != nil {
        Text("接着两边的对话聊").font(.system(size: 23, weight: .semibold))
        VStack(spacing: 7) {
          Text(room.discussion.sharing
            ? "两边各自保留原对话。问其中一方时，会带上另一方在这里的新回复。"
            : "两边各自保留原对话。共享已关闭，新的问答不会互传。")
          if room.discussion.sharing {
            Text("要分享旧消息，回到原对话按 \(shortcut.title)，选好后点「添加到群聊」。")
          }
        }.font(.system(size: 14)).multilineTextAlignment(.center).lineSpacing(4)
          .foregroundStyle(.secondary).padding(.horizontal, 24)
      } else {
        Text("从一个问题开始").font(.system(size: 23, weight: .semibold))
      }

    }.frame(maxWidth: .infinity, maxHeight: .infinity)
  }
  @ViewBuilder private func footer(_ line: DiscussionLine?) -> some View {
    if let line, line.report != nil || room.receipt(for: line) != nil {
      HStack {
        if let report = line.report { ReplyTime(report: report) }
        Spacer(minLength: 24)
        if let receipt = room.receipt(for: line) { ReceiptButton(receipt: receipt, room: room) }
      }.frame(height: 26)
    } else {
      Color.clear.frame(height: 0)
    }
  }
  private func row(_ line: DiscussionLine, inColumn: Bool = false) -> some View {
    VStack(alignment: .trailing, spacing: 4) {
      if line.speaker == "我", let files = line.files, !files.isEmpty {
        AttachmentStrip(files: files, independent: line.text.isEmpty && line.sharingAtSend == false)
          .frame(maxWidth: 892).frame(maxWidth: .infinity, alignment: .trailing)
      }
      if !line.text.isEmpty || line.speaker != "我" {
        RoomLine(
          files: line.files ?? [],
          speaker: line.speaker, text: line.text, regarding: line.regarding, setting: line.setting,
          independent: line.sharingAtSend == false
        ).frame(
          maxWidth: line.speaker == "我" ? 892 : .infinity, alignment: .trailing
        ).frame(maxWidth: .infinity, alignment: .trailing)
      }
      if !inColumn && line.speaker != "我" {
        footer(line).padding(.top, 6)
      }
      if room.discussion.unconfirmed.contains(line.id) && !room.sending
        && !room.pending.values.contains(where: {
          $0.question.line.id == line.id && $0.paused == nil
        })
      {
        Text("送达未确认 · 暂不共享").font(.caption).foregroundStyle(.secondary)
      }
    }
  }
  @ViewBuilder private func column(_ model: Participant, group: ResponseGroup) -> some View {
    if let answer = group.answer(model) {
      row(answer, inColumn: true)
    } else if let slot = room.pending[model], slot.question.line.id == group.first.parallelID {
      HStack(spacing: 9) {
        Face(model: model)
        Text(model.rawValue).font(.system(size: 16, weight: .semibold))
        Group {
          if slot.paused != nil { Text("已暂停") }
          else if let choice = slot.choice { Text(choice.prompt.permission == nil ? "等你选择" : "等你授权") }
          else { Text(slot.phase.rawValue) }
        }.font(.callout).foregroundStyle(.secondary)
        Spacer()
      }
    } else {
      Color.clear.frame(height: 1)
    }
  }
  @ViewBuilder private func replies(_ group: ResponseGroup) -> some View {
    if sideBySide && group.first.parallelID != nil {
      VStack(spacing: 10) {
        HStack(alignment: .top, spacing: 64) {
          column(.gpt, group: group).frame(minWidth: 0, maxWidth: .infinity)
          column(.gemini, group: group).frame(minWidth: 0, maxWidth: .infinity)
        }
        HStack(spacing: 64) {
          footer(group.answer(.gpt)).frame(minWidth: 0, maxWidth: .infinity)
          footer(group.answer(.gemini)).frame(minWidth: 0, maxWidth: .infinity)
        }
      }.overlay { Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1).allowsHitTesting(false) }
    } else if let second = group.second {
      VStack(alignment: .leading, spacing: 20) {
        row(group.first)
        Divider()
        row(second).id(second.id)
      }
    } else {
      row(group.first)
    }
  }
  private var transcript: some View {
    let groups = ResponseGroup.make(room.discussion.lines)
    return ScrollView {
      LazyVStack(spacing: 34) {
        ForEach(groups) { group in
          replies(group)
            .frame(maxWidth: sideBySide ? 1740 : 892)
            .id(group.id)
        }
        Color.clear.frame(height: 1)
      }.scrollTargetLayout().font(.system(size: 16)).padding(.horizontal, 36).padding(.top, 24)
        .frame(maxWidth: .infinity)
    }.defaultScrollAnchor(.bottom, for: .initialOffset)
      .defaultScrollAnchor(following ? .bottom : nil, for: .sizeChanges)
      .scrollPosition($position)
      .onScrollPhaseChange { _, phase, context in
        scrolling = phase == .interacting || phase == .decelerating
        if scrolling || phase == .idle && context.geometry.contentSize.height - context.geometry.visibleRect.maxY <= 4 {
          following = context.geometry.contentSize.height - context.geometry.visibleRect.maxY <= 4
        }
      }
      .onScrollGeometryChange(for: Bool.self) { geo in
        geo.contentSize.height - geo.visibleRect.maxY <= 4
      } action: { _, atEnd in
        if scrolling || atEnd { following = atEnd }
      }
      .overlay(alignment: .bottom) {
        if !following {
          Button {
            following = true
            position.scrollTo(edge: .bottom)
          } label: {
            Image(systemName: "arrow.down").frame(width: 30, height: 30)
              .background(.regularMaterial, in: Circle()).shadow(
                color: .black.opacity(0.12), radius: 4, y: 1)
          }.buttonStyle(.plain).padding(.bottom, 8).help("回到最新消息")
        }
      }
      .onChange(of: room.discussion.lines.last?.id) { _, new in
        guard new != nil, let line = room.discussion.lines.last else { return }
        if line.speaker == "我" && line.regarding == nil { following = true }
        if following { position.scrollTo(edge: .bottom) }
      }
  }
  private func running(_ busy: [Participant]) -> some View {
    ForEach(busy, id: \.self) { model in
      if let slot = room.pending[model] { LiveActivity(model: model, slot: slot) }
    }
  }
  @ViewBuilder private var waiting: some View {
    let busy = Participant.allCases.filter {
      room.pending[$0] != nil && room.pending[$0]?.paused == nil && room.pending[$0]?.choice == nil
    }
    if !busy.isEmpty {
      HStack(spacing: 9) {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 20) { running(busy) }
          VStack(alignment: .leading, spacing: 8) { running(busy) }
        }
        Spacer()
        if room.independent != nil {
          if busy.count == 1, let model = busy.first {
            Button("停止") { room.stopJob(model) }.buttonStyle(.link).foregroundStyle(.secondary)
          } else {
            Menu("停止") { ForEach(busy, id: \.self) { m in Button(m.rawValue) { room.stopJob(m) } } }
              .menuStyle(.borderlessButton).fixedSize()
          }
        } else if !room.sending {
          if busy.count == 1, let model = busy.first {
            Button("暂停接收") { room.pauseReading(model) }.buttonStyle(.link)
          } else {
            Menu("暂停接收") {
              ForEach(busy, id: \.self) { m in Button(m.rawValue) { room.pauseReading(m) } }
            }.menuStyle(.borderlessButton).fixedSize()
          }
        }
      }.font(.callout).help(room.independent == nil ? "暂停接收后，原客户端的任务会继续运行。" : "停止指定模型的本轮任务。")
    }
  }
  @ViewBuilder private var statusBar: some View {
    waiting
    ForEach(Participant.allCases, id: \.self) { target in
      if let message = room.pending[target]?.paused {
        HStack(spacing: 10) {
          Face(model: target, size: 16)
          Text(message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 0)
          if room.independent != nil {
            Button("关闭提示") { room.skip(target) }.fixedSize()
          } else {
            Button("跳过") { room.skip(target) }.fixedSize()
            Button("重新读取") { room.listen(target) }.fixedSize().help("仅读取原回复，不重复发送")
          }
        }.font(.callout).buttonStyle(.link).disabled(room.sending)
      }
    }
    if room.incompleteAddress && room.suggestion == nil {
      Text("请补全 @GPT 或 @Gemini，删除 @ 可问两位。").font(.callout).foregroundStyle(.secondary)
    } else if room.suggestion == nil && !room.input.isEmpty
      && room.recipients.contains(where: { room.pending[$0] != nil })
    {
      Text(
        room.pending.count == 1 && room.explicitRecipients.isEmpty
          ? "还有一位正在回复，可以先 @ 另一位。" : "请等本轮回复后再发送。"
      ).font(.callout).foregroundStyle(.secondary)
    } else if !room.notice.isEmpty {
      Text(room.notice).font(.callout).foregroundStyle(.secondary)
    }
  }
  private var sendKey: some View {
    let enabled = room.canSend
    let selected = Participant.allCases.filter { room.recipients.contains($0) }
    let title =
      selected.isEmpty
      ? "输入问题，默认问两位"
      : selected.contains(where: { room.pending[$0] != nil })
        ? "点名的模型还在回复" : "发送给 " + selected.map(\.rawValue).joined(separator: " 和 ")
    return Button {
      room.send()
      editing = true
    } label: {
      Image(systemName: "arrow.up").font(.system(size: 17, weight: .semibold))
        .foregroundStyle(paper).frame(width: 38, height: 38)
        .background(Color.primary.opacity(enabled ? 1 : 0.31), in: Circle())
        .contentShape(Circle())
    }.buttonStyle(.plain).disabled(!enabled).accessibilityLabel(title).help(title)
  }
  @ViewBuilder private var candidates: some View {
    if let q = room.suggestion {
      VStack(alignment: .leading, spacing: 3) {
        ForEach(q.options.indices, id: \.self) { i in
          let model = q.options[i]
          Button {
            room.complete(model)
            editing = true
          } label: {
            HStack(spacing: 10) {
              Face(model: model, size: 20)
              Text(model.rawValue).font(.system(size: 15, weight: .medium))
              Spacer()
              if room.pending[model] != nil {
                Text("忙碌中").font(.caption).foregroundStyle(.secondary)
              }
              if q.index == i { Image(systemName: "return").foregroundStyle(.secondary) }
            }.padding(.horizontal, 12).frame(height: 38)
              .background(
                q.index == i ? Color.accentColor.opacity(0.13) : Color.clear,
                in: RoundedRectangle(cornerRadius: 9)
              )
              .contentShape(Rectangle())
          }.buttonStyle(.plain).onHover {
            if $0 && room.suggestion?.options == q.options && room.suggestion?.index != i {
              room.suggestion?.index = i
            }
          }
        }
      }.padding(6).frame(width: 215)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.1)))
        .shadow(color: .black.opacity(0.14), radius: 12, y: 3)
        .fixedSize().offset(x: 92, y: -CGFloat(19 + 41 * q.options.count))
    }
  }
  private var sharingButton: some View {
    let on = room.discussion.sharing
    let hint = on
      ? "一起问。点击切换到分别问。"
      : "分别问。重新开启共享后，下次提问会补上此前未共享的消息。"
    return Button {
      room.toggleSharing()
      editing = true
    } label: {
      Group {
        if on {
          Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 17))
        } else {
          SeparateGlyph()
        }
      }.foregroundStyle(.secondary).frame(width: 40, height: 38).contentShape(Rectangle())
    }.buttonStyle(.plain).help(hint).accessibilityLabel("共享对话")
      .accessibilityValue(on ? "已开启" : "已关闭").accessibilityHint(hint)
  }
  private var attachButton: some View {
    Button {
      let panel = NSOpenPanel()
      panel.allowsMultipleSelection = true
      panel.canChooseDirectories = false
      panel.prompt = "添加"
      guard let window = room.window else { return }
      panel.beginSheetModal(for: window) { result in
        if result == .OK { room.addFiles(panel.urls) }
        editing = true
      }
    } label: {
      Image(systemName: "paperclip").font(.system(size: 18))
        .foregroundStyle(.secondary).frame(width: 30, height: 38).contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityLabel("添加附件").help("添加图片或文件，也可以粘贴或拖入")
  }
  private var composer: some View {
    VStack(alignment: .leading, spacing: 10) {
      statusBar.padding(.horizontal, 5)
      if let model = room.waitingForChoice,
        let request = room.pending[model]?.choice
      {
        ChoiceCard(room: room, model: model, request: request).id(request.prompt.id)
      }
      if !room.fileProblem.isEmpty {
        HStack {
          Text(room.fileProblem).font(.callout).foregroundStyle(.red)
          Button { room.fileProblem = "" } label: { Image(systemName: "xmark") }
            .buttonStyle(.plain).accessibilityLabel("关闭附件提示")
        }
      }
      if room.loadingFiles > 0 { ProgressView().controlSize(.small) }
      if !room.attachments.isEmpty {
        AttachmentStrip(files: room.attachments, remove: room.removeAttachment)
        if room.pair != nil || room.attachments.contains(where: { !isChatImage($0) }) {
          Text(room.pair != nil ? "配对对话会附上本机文件路径" : "文档会附上本机文件路径")
            .font(.caption).foregroundStyle(.secondary)
        }
      }
      HStack(alignment: .bottom, spacing: 8) {
        attachButton
        sharingButton
        TextField(
          room.pending.count == 2
            ? "可以先写下一句，不会自动发送"
            : (room.discussion.sharing ? "一起问，或用 @ 点名" : "分别问，或用 @ 点名"),
          text: $room.input, axis: .vertical
        )
        .font(.system(size: 16)).lineLimit(1...7).textFieldStyle(.plain).focused($editing)
        .padding(.vertical, 9)
        .onSubmit { if !room.mentionKey(36) { room.send() } }
        sendKey
      }.padding(12)
        .background(paper, in: RoundedRectangle(cornerRadius: 19, style: .continuous))
        .overlay(
          RoundedRectangle(cornerRadius: 19, style: .continuous).stroke(Color.primary.opacity(0.12))
        )
        .shadow(color: .black.opacity(0.075), radius: 10, y: 3)
        .overlay(alignment: .topLeading) { candidates }
    }
    .contentShape(Rectangle())
    .onDrop(of: [UTType.fileURL, .image], isTargeted: $dropping) { providers in
      editing = true
      return room.dropAttachments(providers)
    }
    .overlay {
      if dropping {
        RoundedRectangle(cornerRadius: 19).stroke(Color.accentColor, lineWidth: 2)
          .allowsHitTesting(false)
      }
    }
    .padding(.horizontal, 24).padding(.bottom, 22).padding(.top, 6).frame(maxWidth: 940)
  }
  var body: some View {
    VStack(spacing: 0) {
      if room.discussion.lines.isEmpty { empty } else { transcript }
      composer
    }.frame(minWidth: 490, minHeight: 450).background(paper)
      .onAppear { editing = true }
      .onChange(of: editing, initial: true) { _, value in room.composing = value }
      .onDisappear { room.composing = false }
  }
}
