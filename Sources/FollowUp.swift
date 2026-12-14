import Foundation

// Each alarm belongs to one final answer in one specific CLI session.
struct FollowUp: Codable {
  let answer: UUID
  let model: Participant
  let session: String
  let due: Date

  static let unchanged = "[RELAY_NO_UPDATE]"

  static func delta(_ output: String, after previous: [DiscussionLine], streaming: Bool = false) -> String {
    var text = output.trimmingCharacters(in: .whitespacesAndNewlines)
    for line in previous {
      let prior = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
      if text == prior || (streaming && prior.hasPrefix(text)) { return "" }
      if !prior.isEmpty && text.hasPrefix(prior + "\n") {
        text = String(text.dropFirst(prior.count)).trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }
    return text == unchanged || (streaming && unchanged.hasPrefix(text)) ? "" : text
  }

  func request(in discussion: Discussion, now: Date = Date()) -> Question? {
    guard let original = discussion.lines.first(where: { $0.id == answer }),
      original.speaker == model.rawValue, original.followUpTo == nil,
      let id = original.questionID,
      let line = discussion.lines.first(where: { $0.id == id && $0.speaker == "我" }),
      let turn = line.turnNumber else { return nil }
    let originalTime = line.addedAt.map { "原提问时间：\(Question.timestamp($0))\n" } ?? ""
    let body = """
      【第 \(turn) 轮 · 定时跟进】
      \(originalTime)本次检查时间：\(Question.timestamp(now))
      只检查这一轮已启动任务的结果。不要重新执行任务、修改文件或另设定时。
      只补充此前未报告的新进展。没有变化时仅回复 \(Self.unchanged)。无法定位或检查时请直说。
      """
    return Question(
      target: model, marker: UUID().uuidString, text: body, body: body, shared: [],
      line: line, parallel: original.parallelID != nil, images: [], followUpTo: answer)
  }
}

extension Room {
  func scheduleFollowUp(_ line: DiscussionLine, at date: Date) {
    guard independent != nil, groups.rooms[id] === self,
      let model = Participant(rawValue: line.speaker), let session = sessions[model],
      pending[model]?.question.followUpTo != line.id else { return }
    let item = FollowUp(answer: line.id, model: model, session: session, due: date)
    guard item.request(in: discussion) != nil else { return }
    followUps.removeAll { $0.answer == line.id }
    followUps.append(item)
    armFollowUps()
    groups.save(self)
  }

  func cancelFollowUp(_ answer: UUID) {
    followUps.removeAll { $0.answer == answer }
    armFollowUps()
    groups.save(self)
  }

  // One wall-clock timer per room. Re-arm on a busy model's completion, never poll.
  func armFollowUps() {
    followUpTimer?.invalidate()
    followUpTimer = nil
    guard groups.rooms[id] === self,
      let next = followUps.filter({ pending[$0.model] == nil }).min(by: { $0.due < $1.due })
    else { return }
    let timer = Timer(fire: next.due, interval: 0, repeats: false) { [weak self] _ in
      self?.runFollowUp()
    }
    followUpTimer = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  private func runFollowUp() {
    guard groups.rooms[id] === self, let config = independent else { return }
    guard let next = followUps.filter({ pending[$0.model] == nil }).min(by: { $0.due < $1.due }),
      next.due <= Date() else { armFollowUps(); return }
    followUps.removeAll { $0.answer == next.answer }
    guard sessions[next.model] == next.session, let q = next.request(in: discussion) else {
      notice = "原会话已变更，已取消跟进。"
      armFollowUps()
      groups.save(self)
      return
    }
    let slot = Pending(question: q, setting: config.option(next.model).detail)
    pending[next.model] = slot
    // Consume the alarm durably before contacting the CLI. A crash after this
    // write is treated like any other interrupted turn and never auto-retried.
    groups.save(self) { [weak self] saved in
      guard let self, groups.rooms[self.id] === self, self.pending[next.model]?.token == slot.token else { return }
      guard saved, self.sessions[next.model] == next.session else {
        self.pause(next.model, "未能确认跟进记录或原会话，未发送。")
        return
      }
      self.startJob(q, config)
    }
  }
}
