import SwiftUI

struct ChoiceCard: View {
  let room: Room
  let model: Participant
  let request: ChoiceWait
  @State private var picks = Set<Int>()
  @State private var custom = ""
  @State private var hovered: Int?
  private var prompt: ChoicePrompt { request.prompt }
  private var answers: [String] {
    let typed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
    let values = picks.sorted().map { prompt.options[$0] }
    return typed.isEmpty ? values : values + [typed]
  }
  private func submit() {
    room.respond(model, request, answers)
  }
  @ViewBuilder private func option(_ i: Int) -> some View {
    let chosen = picks.contains(i)
    Button {
      if prompt.multiple {
        if !picks.insert(i).inserted { picks.remove(i) }
      } else {
        room.respond(model, request, [prompt.options[i]])
      }
    } label: {
      HStack(alignment: .firstTextBaseline, spacing: 10) {
        if prompt.multiple {
          Image(systemName: chosen ? "checkmark.square.fill" : "square").foregroundStyle(
            chosen ? Color.accentColor : Color.secondary)
        } else {
          Text(String(i + 1)).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            .frame(width: 21, height: 21).background(
              .primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 6))
        }
        VStack(alignment: .leading, spacing: 3) {
          Text(verbatim: prompt.options[i]).font(.system(size: 15, weight: .medium))
          if prompt.details.indices.contains(i), !prompt.details[i].isEmpty {
            Text(verbatim: prompt.details[i]).foregroundStyle(.secondary).font(.callout)
          }
        }.fixedSize(horizontal: false, vertical: true)
        Spacer()
        if !prompt.multiple { Image(systemName: "arrow.right").foregroundStyle(.secondary) }
      }.padding(.horizontal, 9).padding(.vertical, 7).contentShape(Rectangle())
        .background(
          Color.accentColor.opacity(chosen || hovered == i ? 0.09 : 0),
          in: RoundedRectangle(cornerRadius: 9))
    }.buttonStyle(.plain).onHover { inside in
      if inside { hovered = i } else if hovered == i { hovered = nil }
    }
  }
  private var stopMenu: some View {
    Menu {
      Button("停止 " + model.rawValue + " 的本轮任务") {
        if room.pending[model] != nil { room.stopJob(model) }
      }
    } label: {
      Image(systemName: "ellipsis.circle").foregroundStyle(.secondary)
    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
  }
  private func permissionCard(_ permission: ToolPermission) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 8) {
        Face(model: model, size: 19)
        Text(prompt.question).font(.system(size: 15, weight: .medium))
        if room.pending[model] != nil { stopMenu }
        let extra = room.pendingChoiceCount - 1
        if extra > 0 {
          Spacer()
          Text("还有 \(extra) 项待确认").font(.callout).foregroundStyle(.secondary)
        }
      }
      ScrollView {
        let preview = permission.action.count > 24_000
          ? String(permission.action.prefix(24_000)) + "\n\n…（内容过长，已省略剩余 \(permission.action.count - 24_000) 字符）"
          : permission.action
        Text(verbatim: preview).font(.system(size: 13, design: .monospaced))
          .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
      }.frame(maxHeight: 154).fixedSize(horizontal: false, vertical: true)
      HStack {
        Spacer()
        Button(permission.rejectTitle) { room.skipQuestion(model, request) }
        if let session = permission.sessionChoice {
          Button("本次会话允许") { room.respond(model, request, [session]) }
            .help("由 Codex 在当前会话内记住这项授权，不写入全局规则。")
        }
        Button(permission.allowTitle) { room.respond(model, request, [permission.allow]) }
      }.controlSize(.large)
    }
  }
  var body: some View {
    Group {
      if let permission = prompt.permission {
        permissionCard(permission)
      } else {
        questionCard
      }
    }.padding(16)
      .background(.background, in: RoundedRectangle(cornerRadius: 17))
      .overlay(RoundedRectangle(cornerRadius: 17).strokeBorder(.primary.opacity(0.13)))
      .shadow(color: .black.opacity(0.055), radius: 8, y: 2)
  }
  private var questionCard: some View {
    VStack(alignment: .leading, spacing: 9) {
      HStack(spacing: 8) {
        Face(model: model, size: 19)
        Text(model.rawValue).font(.system(size: 14, weight: .semibold))
        if prompt.multiple { Text("可多选").foregroundStyle(.secondary) }
        let extra = room.pendingChoiceCount - 1
        if extra > 0 {
          Text("还有 \(extra) 个问题").font(.callout).foregroundStyle(.secondary)
        }
        if room.pending[model] != nil { stopMenu }
        Spacer()
        Button("跳过") { room.skipQuestion(model, request) }.buttonStyle(.link).font(.callout).help(
          request.isAsync ? "忽略这个问题" : "不选任何答案，让模型继续")
      }
      ScrollView {
        VStack(alignment: .leading, spacing: 3) {
          Text(verbatim: prompt.question).font(.system(size: 16, weight: .medium)).textSelection(
            .enabled
          )
          .fixedSize(horizontal: false, vertical: true).padding(.bottom, 5)
          ForEach(prompt.options.indices, id: \.self) { option($0) }
        }.frame(maxWidth: .infinity, alignment: .leading)
      }.scrollBounceBehavior(.basedOnSize).frame(maxHeight: 175).fixedSize(
        horizontal: false, vertical: true)
      Divider()
      HStack {
        TextField("自己填写答案", text: $custom).textFieldStyle(.plain).font(.system(size: 14))
          .onSubmit { submit() }
        Button("回复 " + model.rawValue) { submit() }.disabled(answers.isEmpty)
      }.padding(.leading, 3)
    }
  }
}
