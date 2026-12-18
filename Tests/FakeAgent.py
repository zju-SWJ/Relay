#!/usr/bin/env python3
"""Local stdio fixture. Pause each answer until the test has inspected the next question."""
import json
import pathlib
import sys
import time
import uuid

sid, turn = str(uuid.uuid4()), str(uuid.uuid4())


def emit(**message):
    print(json.dumps(message), flush=True)


def wait_for_release(name="release"):
    for _ in range(500):
        if pathlib.Path(name).exists():
            return
        time.sleep(0.02)
    raise TimeoutError("test did not release reply")


if sys.argv[1:] == ["models"]:
    print("gemini-test\tGemini Test")
    sys.exit(0)

for line in sys.stdin:
    request = json.loads(line)
    if "id" not in request:
        continue
    method = request["method"]
    params = request["params"]
    result = {}
    if method in ("thread/start", "thread/resume", "thread/fork"):
        gpt_model = params["model"]
    if method == "session/set_model":
        assert params["sessionId"] == sid
        gemini_model = params["modelId"]
    if method == "initialize" and "protocolVersion" in params:
        result = {"agentCapabilities": {"sessionCapabilities": {"fork": {}}}}
    elif method == "model/list":
        result = {"data": [{"model": "gpt-test", "displayName": "GPT Test"}]}
    elif method == "thread/archive":
        arch = pathlib.Path("archived-threads")
        ids = set(arch.read_text(encoding="utf-8").splitlines()) if arch.exists() else set()
        ids.add(params["threadId"])
        arch.write_text("\n".join(sorted(ids)) + "\n", encoding="utf-8")
        result = {}
    elif method == "thread/unarchive":
        arch = pathlib.Path("archived-threads")
        ids = set(arch.read_text(encoding="utf-8").splitlines()) if arch.exists() else set()
        ids.discard(params["threadId"])
        arch.write_text("\n".join(sorted(ids)) + ("\n" if ids else ""), encoding="utf-8")
        result = {"thread": {"id": params["threadId"]}}
    elif method == "thread/resume":
        target = params["threadId"]
        arch = pathlib.Path("archived-threads")
        if arch.exists() and target in arch.read_text(encoding="utf-8").splitlines():
            hits = pathlib.Path("resume-archived-hits")
            count = int(hits.read_text(encoding="utf-8").strip() or "0") if hits.exists() else 0
            hits.write_text(str(count + 1), encoding="utf-8")
            emit(id=request["id"], error={"message": f"session {target} is archived. Run `codex unarchive {target}` to unarchive it first."})
            continue
        if pathlib.Path("writer-busy").exists():
            emit(id=request["id"], error={"message": f"thread {target} already has an active writer"})
            continue
        if pathlib.Path("resume-fail").exists():
            emit(id=request["id"], error={"message": "session unavailable"})
            continue
        sid = target
        result = {"thread": {"id": sid}}
    elif method == "thread/fork":
        arch = pathlib.Path("archived-threads")
        if arch.exists() and params["threadId"] in arch.read_text(encoding="utf-8").splitlines():
            emit(id=request["id"], error={"message": f"session {params['threadId']} is archived. Run `codex unarchive {params['threadId']}` to unarchive it first."})
            continue
        if params["threadId"] == sid:
            sid = str(uuid.uuid4())
        assert params.get("deferGoalContinuation") and params["threadId"] != sid
        pathlib.Path("fork-parent").write_text(params["threadId"], encoding="utf-8")
        result = {"thread": {"id": sid}}
    elif method == "session/fork":
        pathlib.Path("fork-parent").write_text(params["sessionId"], encoding="utf-8")
        result = {"sessionId": sid}
    elif method == "session/resume":
        auth_file = pathlib.Path("gemini-auth-fails")
        if auth_file.exists():
            remaining = int(auth_file.read_text(encoding="utf-8").strip() or "0")
            if remaining > 0:
                auth_file.write_text(str(remaining - 1), encoding="utf-8")
                emit(id=request["id"], error={"code": -32000, "message": "Authentication required"})
                continue
        sid = params["sessionId"]
        if pathlib.Path("writer-busy").exists() or pathlib.Path("resume-fail").exists():
            emit(id=request["id"], error={"message": "session busy"})
            continue
        result = {"sessionId": sid}
    elif method == "thread/start":
        result = {"thread": {"id": sid}}
    elif method == "session/new":
        auth_file = pathlib.Path("gemini-auth-fails")
        if auth_file.exists():
            remaining = int(auth_file.read_text(encoding="utf-8").strip() or "0")
            if remaining > 0:
                auth_file.write_text(str(remaining - 1), encoding="utf-8")
                emit(id=request["id"], error={"code": -32000, "message": "Authentication required"})
                continue
        result = {"sessionId": sid}
    elif method == "turn/start":
        assert params["threadId"] == sid and params["model"] == gpt_model
        pathlib.Path("GPT.config").write_text(gpt_model + ":" + params.get("effort", ""), encoding="utf-8")
        pathlib.Path("GPT.parts").write_text(json.dumps(params["input"]), encoding="utf-8")
        pathlib.Path("GPT").write_text(params["input"][0]["text"], encoding="utf-8")
        result = {"turn": {"id": turn}}
    elif method == "session/prompt":
        assert params["sessionId"] == sid
        pathlib.Path("Gemini.config").write_text(gemini_model, encoding="utf-8")
        pathlib.Path("Gemini.parts").write_text(json.dumps(params["prompt"]), encoding="utf-8")
        pathlib.Path("Gemini").write_text(params["prompt"][0]["text"], encoding="utf-8")
        emit(method="session/update", params={"sessionId": sid, "update": {
            "sessionUpdate": "usage_update", "used": 13484, "size": 1048576}})
        emit(method="session/update", params={"sessionId": "unrelated", "update": {
            "sessionUpdate": "usage_update", "used": 12, "size": 13}})
        if "STREAM_CHECK" in params["prompt"][0]["text"]:
            def chunk(session, kind, text):
                emit(method="session/update", params=dict(sessionId=session, update=dict(
                    sessionUpdate=kind, content=dict(type="text", text=text))))
            chunk("other", "agent_message_chunk", "WRONG")
            chunk(sid, "agent_thought_chunk", "HIDDEN")
            chunk(sid, "agent_message_chunk", "Gemini 第一段")
            wait_for_release("stream-next")
            chunk(sid, "agent_message_chunk", "\n\n第二段")
            wait_for_release()
            emit(id=request["id"], result={"stopReason": "end_turn"})
            continue
        if "DOUBLE" in params["prompt"][0]["text"]:
            for session, event in [
                ("unrelated", dict(sessionUpdate="tool_call", kind="execute")),
                (sid, dict(sessionUpdate="tool_call", kind="read", title="PRIVATE_TOOL_DETAIL")),
                (sid, dict(sessionUpdate="tool_call_update", status="in_progress")),
                (sid, dict(sessionUpdate="tool_call_update", status="completed")),
            ]:
                emit(method="session/update", params=dict(sessionId=session, update=event))
        if "RETURN_FILES" in params["prompt"][0]["text"]:
            wait_for_release()
            def chunk(session, kind, **part):
                emit(method="session/update", params=dict(sessionId=session, update=dict(
                    sessionUpdate=kind, content=part)))
            url = pathlib.Path("GPT image.png").absolute().as_uri()
            chunk("wrong", "agent_message_chunk", type="resource_link", uri=url)
            chunk(sid, "agent_thought_chunk", type="resource_link", uri=url)
            chunk(sid, "agent_message_chunk", type="image", mimeType="image/png",
                  data=pathlib.Path("image64").read_text(encoding="utf-8"))
            chunk(sid, "agent_message_chunk", type="resource_link",
                  uri=pathlib.Path("Gemini.pdf").absolute().as_uri())
            emit(id=request["id"], result={"stopReason": "end_turn"})
            continue
        if "PERMISSION_" in params["prompt"][0]["text"]:
            call = dict(toolCallId="test-call", kind="execute", title="check",
                        rawInput={"CommandLine": "python3 -c 'print(1)'", "Cwd": "/tmp"})
            emit(method="session/update", params={"sessionId": sid, "update": dict(call, sessionUpdate="tool_call")})
            options = [dict(optionId="never-pick", kind="allow_always"),
                       dict(optionId="no", kind="reject_once"), dict(optionId="yes", kind="allow_once")]
            for n, session in enumerate(["wrong", sid]):
                emit(id="perm"+str(n), method="session/request_permission",
                     params=dict(sessionId=session, toolCall=dict(toolCallId="test-call"), options=options))
                decision = json.loads(sys.stdin.readline())
                assert decision["id"] == "perm"+str(n)
                outcome = decision["result"]["outcome"]
                if n == 0:
                    assert outcome == {"outcome": "cancelled"}
                else:
                    expected = "yes" if "PERMISSION_OK" in params["prompt"][0]["text"] else "no"
                    assert outcome == {"outcome": "selected", "optionId": expected}
            if "PERMISSION_STOP" in params["prompt"][0]["text"]:
                emit(id=request["id"], result={"stopReason": "end_turn"})
                continue
        text = "REPLY\n\nNEW_GEMINI" if "· 定时跟进】" in params["prompt"][0]["text"] else "REPLY"
        update = {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}
        emit(method="session/update", params={"sessionId": sid, "update": update})
        wait_for_release()
        result = {"stopReason": "end_turn"}
    emit(id=request["id"], result=result)
    if method == "turn/start":
        ids = dict(threadId=sid, turnId=turn)
        if "ASYNC_STEER_REJECT" in params["input"][0]["text"]:
            emit(method="item/completed", params=dict(ids, item=dict(
                id="async-q-rej", type="agentMessage", phase="final_answer", delivery="async",
                text="确认方案？",
                questions=[dict(title="确认方案？", options=["方案 A", "方案 B"])])))
            steer = json.loads(sys.stdin.readline())
            assert steer["method"] == "turn/steer" and steer["params"]["expectedTurnId"] == turn
            emit(id=steer["id"], error={"code": -32000, "message": "activeTurnNotSteerable"})
            emit(method="item/completed", params=dict(ids, item=dict(
                id="final-rej", type="agentMessage", phase="final_answer", text="本轮先总结")))
            emit(method="turn/completed", params=dict(ids, turn=dict(id=turn, status="completed")))
            continue
        if "ASYNC_STEER" in params["input"][0]["text"]:
            emit(method="item/completed", params=dict(ids, item=dict(
                id="async-q-1", type="agentMessage", phase="final_answer", delivery="async",
                text="清理范围？\n- 清理 14 个\n- 全部 15 个",
                questions=[dict(title="清理范围？", options=["清理 14 个", "全部 15 个"])])))
            steer = json.loads(sys.stdin.readline())
            assert steer["method"] == "turn/steer" and steer["params"]["threadId"] == sid and steer["params"]["expectedTurnId"] == turn
            steered = steer["params"]["input"][0]["text"]
            pathlib.Path("GPT.steer").write_text(steered, encoding="utf-8")
            emit(id=steer["id"], result={"turnId": turn})
            emit(method="item/completed", params=dict(ids, item=dict(
                id="final-steer", type="agentMessage", phase="final_answer", text="已按选择处理：" + steered)))
            emit(method="turn/completed", params=dict(ids, turn=dict(id=turn, status="completed")))
            continue
        if "ASYNC_AFTER_DONE" in params["input"][0]["text"]:
            emit(method="item/completed", params=dict(ids, item=dict(
                id="async-q-done", type="agentMessage", phase="final_answer", delivery="async",
                text="先选删除数量",
                questions=[
                    dict(title="先选删除数量", options=["清理 14 个", "只看清单"]),
                    dict(title="是否保留清单", options=["保留", "删除"]),
                ])))
            emit(method="item/completed", params=dict(ids, item=dict(
                id="final-done", type="agentMessage", phase="final_answer", text="清单已整理好，等你确认。")))
            emit(method="turn/completed", params=dict(ids, turn=dict(id=turn, status="completed")))
            continue
        if "ASYNC_ONLY_QUESTION" in params["input"][0]["text"]:
            emit(method="item/completed", params=dict(ids, item=dict(
                id="async-q-only", type="agentMessage", phase="final_answer", delivery="async",
                text="只发提问不发正文\n- 继续",
                questions=[dict(title="只发提问不发正文", options=["继续"])])))
            emit(method="turn/completed", params=dict(ids, turn=dict(id=turn, status="completed")))
            continue
        if "ASYNC_UPDATE_MSG" in params["input"][0]["text"]:
            emit(method="item/completed", params=dict(ids, item=dict(
                id="async-msg-1", type="agentMessage", phase="final_answer", delivery="async",
                text="中途提醒：磁盘快满了")))
            wait_for_release("stream-next")
            emit(method="item/completed", params=dict(ids, item=dict(
                id="final-upd", type="agentMessage", phase="final_answer", text="最终结果：任务完成")))
            emit(method="turn/completed", params=dict(ids, turn=dict(id=turn, status="completed")))
            continue
        if "STREAM_CHECK" in params["input"][0]["text"]:
            def message(item, phase, method, text=""):
                emit(method="item/" + method, params=dict(ids, item=dict(
                    id=item, type="agentMessage", phase=phase, text=text)))
            def delta(item, text, **extra):
                emit(method="item/agentMessage/delta", params=dict(ids, itemId=item, delta=text, **extra))
            message("note", "commentary", "started")
            delta("note", "HIDDEN")
            message("note", "commentary", "completed", "HIDDEN")
            message("body", "final_answer", "started")
            delta("body", "GPT 第一段")
            delta("body", "WRONG", turnId="old")
            delta("body", "WRONG", threadId="other")
            delta("note", "WRONG")
            wait_for_release("stream-next")
            for part in ["\n", "\n", "第", "二", "段"]:
                delta("body", part)
            wait_for_release()
            message("body", "final_answer", "completed", "GPT 定稿")
            emit(method="turn/completed", params=dict(ids, turn=dict(id=turn, status="completed")))
            continue
        if "DOUBLE" in params["input"][0]["text"]:
            for action in ["started", "completed"]:
                emit(method="item/" + action, params=dict(ids, item={"type": "webSearch"}))
        if "CODEX_CANCEL" in params["input"][0]["text"]:
            emit(id=6, method="item/commandExecution/requestApproval",
                 params=dict(ids, itemId="test", command="printf test", availableDecisions=["accept", "cancel"]))
            reply = json.loads(sys.stdin.readline())
            assert reply["id"] == 6 and reply["result"] == {"decision": "cancel"}
            emit(method="turn/completed", params=dict(ids, turn=dict(id=turn, status="interrupted")))
            continue
        if "CODEX_CHECK" in params["input"][0]["text"]:
            def approve(number, kind, data, expected):
                emit(id=number, method="item/" + kind + "/requestApproval",
                     params=dict(ids, itemId="tool-1", startedAtMs=1, **data))
                reply = json.loads(sys.stdin.readline())
                assert reply["id"] == number and reply["result"] == expected

            emit(id="other", method="item/commandExecution/requestApproval",
                 params=dict(ids, turnId="stale", itemId="tool-1", command="wrong"))
            stale = json.loads(sys.stdin.readline())
            assert stale["id"] == "other" and "error" in stale
            approve(80, "commandExecution",
                    dict(command="echo gpt-only", cwd="/tmp", availableDecisions=["accept", "decline"]),
                    {"decision": "accept"})
            def patch(path):
                return [dict(path=path, kind={"type": "update"}, diff="-before\n+after")]
            emit(method="item/started", params=dict(ids, item=dict(type="fileChange", id="tool-1",
                                                                     changes=patch("old.txt"))))
            emit(method="item/fileChange/patchUpdated",
                 params=dict(ids, itemId="tool-1", changes=patch("updated.txt")))
            approve("patch", "fileChange", {}, {"decision": "decline"})
            emit(method="item/completed", params=dict(ids, item=dict(type="fileChange", id="tool-1")))
            approve(82, "fileChange", {}, {"decision": "decline"})
            rights = dict(fileSystem=dict(read=["/tmp/sample"]), network=dict(enabled=True))
            approve("network", "permissions", dict(cwd="/tmp", permissions=rights),
                    {"permissions": rights, "scope": "turn"})
            approve(84, "permissions", dict(cwd="/tmp", permissions=rights),
                    {"permissions": {}, "scope": "turn"})
            approve(85, "commandExecution", dict(command="echo session", availableDecisions=[
                "accept", "acceptForSession", "decline"]), {"decision": "acceptForSession"})
        emit(method="item/started", params=dict(ids, item={"type": "commandExecution"}))
        usage = dict(last=dict(totalTokens=19052, inputTokens=18642, cachedInputTokens=18432,
                               outputTokens=410, reasoningOutputTokens=161),
                     total=dict(totalTokens=99999), modelContextWindow=258400)
        emit(method="thread/tokenUsage/updated", params=dict(ids, tokenUsage=usage))
        emit(method="item/started", params=dict(ids, turnId="wrong", item={"type": "webSearch"}))
        emit(method="thread/tokenUsage/updated", params=dict(ids, threadId="wrong",
             tokenUsage=dict(usage, modelContextWindow=123)))
        wait_for_release()
        text = "NEW_GPT" if "· 定时跟进】" in params["input"][0]["text"] else "REPLY"
        item = dict(type="agentMessage", phase="final_answer", text=text)
        if "RETURN_FILES" in params["input"][0]["text"]:
            for tid, name in [(turn, "GPT image.png"), ("wrong", "Gemini.pdf")]:
                generated = dict(type="imageGeneration", status="completed",
                                 savedPath=str(pathlib.Path(name).absolute()))
                emit(method="item/completed", params=dict(ids, turnId=tid, item=generated))
            item["text"] = "![图](GPT%20image.png) [表](data.csv)"
        emit(method="item/completed", params=dict(ids, item=item))
        emit(method="turn/completed", params=dict(ids, turn=dict(id=turn, status="completed")))
