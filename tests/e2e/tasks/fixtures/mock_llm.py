#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
"""L-8 端到端任务闭环回归：确定性 mock LLM（OpenAI chat/completions 兼容）。

设计要点：
  * 由 $MOCK_STATE 目录下的文本文件驱动运行期切换，测试脚本改文件即可注入；
  * 故障模式先发一次无害探针 shell_run，保证 jobs 审计中仍有真实工具调用，
    再在后续轮次注入故障，避免"故障用例没有工具调用"的假绿；
  * 工具调用以 SSE delta.tool_calls 下发，驱动 agent_d -> tool_d 的真实执行。

模式（$MOCK_STATE/mode）：
  text    正常终答（默认）
  install 首轮下发 $MOCK_STATE/command，之后终答
  tool    同 install（别名）
  schema  首轮探针，之后下发缺 command 的非法参数（schema 违例）
  unknown 首轮探针，之后下发不存在的工具名
  deny    始终下发 shell_run（配合 allow_dangerous=false 触发审批拒绝）
  fail500 首轮探针，之后返回 HTTP 500
  empty   首轮探针，之后返回空正文
  hang    首轮下发 command，工具完成后挂起 hang_after_tool 秒再终答
"""

import json
import os
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATE = os.environ.get("MOCK_STATE", "/tmp/mock-state")
PORT = int(os.environ.get("MOCK_PORT", "18135"))
PROBE = "printf l8-probe"
USAGE = {"prompt_tokens": 12, "completion_tokens": 6, "total_tokens": 18}


def _read(key, default=""):
    try:
        with open(os.path.join(STATE, key), encoding="utf-8") as f:
            return f.read().strip() or default
    except OSError:
        return default


def _ntools(messages):
    return sum(1 for m in messages if m.get("role") == "tool")


def _review_kind(messages):
    """think.review 的 t2 / t1-f 两路 system 提示词识别（r91）。

    review_svc 走 llm complete 非流式路径并**严格**校验判决 schema
    （review_schema.c：必须是含数值键 + 非空 reason 的 JSON 对象）。mock 若
    沿用任务侧终答文本（"已完成"）应答，t2/t1-f 均解析失败 → verdict=-1 →
    pipeline SKIP → agent_d O-10 降级为 UNVERIFIED(rc=8)，L-8 restart 的
    "续跑后 completed" 断言必然红。故按角色回合规判决 JSON。
    """
    for m in messages:
        if m.get("role") != "system":
            continue
        c = m.get("content") or ""
        if "t2 语义审查器" in c:
            return "t2"
        if "t1-f 终裁者" in c:
            return "t1f"
    return ""


_REVIEW_REPLY = {
    "t2": json.dumps({"drift": 0, "reason": "产物满足节点目标"}, ensure_ascii=False),
    "t1f": json.dumps({"accept": 1, "reason": "接受产物"}, ensure_ascii=False),
}


def _last_user(messages):
    for m in reversed(messages):
        if m.get("role") == "user":
            return (m.get("content") or "").strip()
    return ""


def _stage_reply(messages):
    """Phase0 分解 / GCCP probe / GCCP confirm 的合规 JSON 应答（r92）。

    L-8 restart 在 hang 模式下首轮即注入工具调用；若 mock 不区分调用方，
    Phase0 指令分解拿到的就是 tool_calls（content 为空）→ 分解失败 →
    GCCP probe 同样失败 → 启发式 5 问 → 两段式交互挂起（返回
    AIRY_ERR_GCCP_INTERACTION），agent_d 以 UNVERIFIED(rc=8) 收敛，续跑
    永远到不了 completed。故按 system 提示词识别三段契约并回 JSON：
      * 分解器要求 {"subtasks":[{id,goal,type}]}；
      * probe 要求 {"need_interaction","confidence","prefill","questions"}，
        need_interaction=0 时不触发交互，直接进入 confirm；
      * confirm 要求 endpoint/start/bottleneck/audience/verify/confidence。
    任务侧 mode（text/tool/deny/…）只约束主对话，不作用于这三段。
    """
    goal = _last_user(messages)[:200] or "执行用户任务"
    for m in messages:
        if m.get("role") != "system":
            continue
        c = m.get("content") or ""
        if "instruction decomposition assistant" in c:
            return json.dumps(
                {"subtasks": [{"id": 1, "goal": goal, "type": "execution"}]},
                ensure_ascii=False)
        if "goal elicitation assistant" in c:
            return json.dumps(
                {"need_interaction": 0, "confidence": 0.95,
                 "prefill": {"endpoint": goal, "start": "当前环境",
                             "bottleneck": "无", "audience": "用户",
                             "verify": goal},
                 "questions": []},
                ensure_ascii=False)
        if "goal completion assistant" in c:
            return json.dumps(
                {"endpoint": goal, "start": "当前环境", "bottleneck": "无",
                 "audience": "用户", "verify": goal, "confidence": 0.95},
                ensure_ascii=False)
    return ""


def _chunk(delta, finish=None):
    body = {"id": "chatcmpl-l8", "object": "chat.completion.chunk",
            "model": "mock-1", "choices": [{"index": 0, "delta": delta,
                                            "finish_reason": finish}]}
    return "data: " + json.dumps(body, ensure_ascii=False) + "\n\n"


def _call(cmd, name="shell_run", args=None):
    return ("tool", name, args if args is not None else {"command": cmd})


def _decide(messages):
    st = _stage_reply(messages)
    if st:
        return ("text", st)
    rv = _review_kind(messages)
    if rv:
        return ("text", _REVIEW_REPLY[rv])
    mode = _read("mode", "text")
    n = _ntools(messages)
    cmd = _read("command", "printf l8-tool")
    final = _read("final", "已完成")
    if mode == "fail500":
        return ("500",) if n >= 1 else _call(PROBE)
    if mode == "empty":
        return ("empty",) if n >= 1 else _call(PROBE)
    if mode == "schema":
        if n < 1:
            return _call(PROBE)
        # 每轮参数带 nonce：相同失败调用会被 run_repeat_blocked 拦截且不计
        # 连败，只有变化参数才能让三次真实失败触发熔断。
        return _call("", args={"cmd": "%s-%d" % (cmd, n)})
    if mode == "unknown":
        if n < 1:
            return _call(PROBE)
        return _call("", name="airyl8_no_such_tool", args={"command": "printf x-%d" % n})
    if mode == "deny":
        return _call("%s-%d" % (cmd, n))
    if mode == "hang":
        if n == 0:
            return _call(cmd)
        wait = _read("hang_after_tool", "0")
        if wait and float(wait) > 0:
            time.sleep(float(wait))
        return ("text", final)
    if mode in ("tool", "install"):
        if n == 0:
            return _call(cmd)
        return ("text", final)
    return ("text", final)


def _sse_text(text):
    out = _chunk({"role": "assistant", "content": text})
    final = {"id": "chatcmpl-l8", "object": "chat.completion.chunk", "model": "mock-1",
             "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
             "usage": USAGE}
    out += "data: " + json.dumps(final) + "\n\n"
    return out + "data: [DONE]\n\n"


def _sse_tool(name, args):
    fn = {"name": name, "arguments": json.dumps(args, ensure_ascii=False)}
    delta = {"role": "assistant", "content": None,
             "tool_calls": [{"index": 0, "id": "call_l8_1", "type": "function",
                             "function": fn}]}
    out = _chunk(delta)
    final = {"id": "chatcmpl-l8", "object": "chat.completion.chunk", "model": "mock-1",
             "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}],
             "usage": USAGE}
    out += "data: " + json.dumps(final) + "\n\n"
    return out + "data: [DONE]\n\n"


def _json_completion(text, tool=None):
    """OpenAI 兼容非流式响应（r90）：think.review 走 llm complete 非流式路径，
    请求体 stream=false/缺省，端点必须回 chat.completion JSON；恒回 SSE 会被
    llm_d 非流式解析拒为 -55，review 管线全部降级（r89 L-8 restart 红根因）。"""
    msg = {"role": "assistant", "content": text}
    finish = "stop"
    if tool:
        msg["tool_calls"] = [{"id": "call_l8_1", "type": "function",
                              "function": {"name": tool[0],
                                           "arguments": json.dumps(tool[1],
                                                                   ensure_ascii=False)}}]
        finish = "tool_calls"
    body = {"id": "chatcmpl-l8", "object": "chat.completion", "model": "mock-1",
            "choices": [{"index": 0, "message": msg, "finish_reason": finish}],
            "usage": USAGE}
    return json.dumps(body, ensure_ascii=False)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # 静默访问日志，测试日志只留错误
        pass

    def _send(self, code, body, ctype="application/json"):
        raw = body.encode("utf-8") if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        if self.path.rstrip("/").endswith("/models"):
            data = {"object": "list", "data": [{"id": "mock-1", "object": "model"}]}
            self._send(200, json.dumps(data))
            return
        self._send(404, json.dumps({"error": "not found"}))

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0") or "0")
        try:
            req = json.loads(self.rfile.read(n) or b"{}")
        except ValueError:
            self._send(400, json.dumps({"error": "bad json"}))
            return
        verdict = _decide(req.get("messages") or [])
        stream = bool(req.get("stream"))
        if verdict[0] == "500":
            self._send(500, json.dumps({"error": {"message": "mock upstream failure"}}))
            return
        if verdict[0] == "empty":
            if stream:
                self._send(200, _sse_text(""), "text/event-stream")
            else:
                self._send(200, _json_completion(""))
            return
        if verdict[0] == "tool":
            if stream:
                self._send(200, _sse_tool(verdict[1], verdict[2]), "text/event-stream")
            else:
                self._send(200, _json_completion(None, tool=(verdict[1], verdict[2])))
            return
        if stream:
            self._send(200, _sse_text(verdict[1]), "text/event-stream")
        else:
            self._send(200, _json_completion(verdict[1]))


def main():
    os.makedirs(STATE, exist_ok=True)
    srv = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    sys.stderr.write("mock_llm listening on %d state=%s\n" % (PORT, STATE))
    srv.serve_forever()


if __name__ == "__main__":
    main()
