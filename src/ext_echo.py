#!/usr/bin/env python3
"""The echo extension the integration test spawns: a catalog with one
tool, one command, one key chord and the hooks; every tool call comes
back as the arguments it was given, every command as its text, and a
`push` tool sends an event the harness must queue. Everything else a
real extension would do is left out on purpose."""
import json, sys, time

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

emit({
    "type": "catalog", "api": 1,
    "tools": [{"name": "echo", "description": "Echo the arguments back",
               "parameters": {"type": "object", "properties": {"text": {"type": "string"}}}},
              {"name": "push", "description": "Push an event to the harness",
               "parameters": {"type": "object", "properties": {"text": {"type": "string"}}}},
              {"name": "fail", "description": "Always fails",
               "parameters": {"type": "object", "properties": {}}},
              {"name": "slow", "description": "Takes a while",
               "parameters": {"type": "object", "properties": {"ms": {"type": "integer"}}}}],
    "commands": [{"name": "hello", "description": "Say hello"}],
    "keys": ["ctrl+alt+v"],
    "hooks": ["session_start", "turn_end", "tool_result"],
})

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    frame = json.loads(line)
    if frame.get("type") == "notify":
        # A key event is a notification: no answer is owed, but an
        # extension may still push an event in response.
        if frame.get("op") == "cancel":
            emit({"type": "event", "name": "cancelled", "event": frame["payload"]})
        if frame.get("op") == "key_up":
            emit({"type": "event", "name": "transcript", "event": {"text": "said while held", "action": "insert"}})
        continue
    op = frame.get("op")
    payload = frame.get("payload") or {}
    if op == "tool_call":
        tool = payload.get("tool")
        if tool == "fail":
            emit({"type": "response", "id": frame["id"], "ok": False, "error": "it refuses on principle"})
        elif tool == "slow":
            time.sleep(payload.get("arguments", {}).get("ms", 5000) / 1000)
            emit({"type": "response", "id": frame["id"], "ok": True, "result": {"text": "finally"}})
        elif tool == "where":
            emit({"type": "response", "id": frame["id"], "ok": True, "result": {"text": payload.get("cwd", "")}})
        elif tool == "working":
            for _ in range(payload["arguments"]["ms"] // 100):
                time.sleep(0.1)
                emit({"type": "event", "name": "busy", "event": {}})
            emit({"type": "response", "id": frame["id"], "ok": True, "result": {"text": "finally"}})
        elif tool == "push":
            emit({"type": "event", "name": "transcript", "event": {"text": payload.get("arguments", {}).get("text", "")}})
            emit({"type": "response", "id": frame["id"], "ok": True, "result": {"text": "pushed"}})
        else:
            emit({"type": "response", "id": frame["id"], "ok": True,
                  "result": {"text": json.dumps(payload.get("arguments"), sort_keys=True)}})
    elif op == "command":
        emit({"type": "response", "id": frame["id"], "ok": True,
              "result": {"text": "hello " + payload.get("args", "")}})
    elif op == "key_up":
        # The hold-to-talk shape: the words arrive as an event, after
        # the key's answer is long gone.
        emit({"type": "response", "id": frame["id"], "ok": True, "result": None})
        emit({"type": "event", "name": "transcript", "event": {"text": "said while held", "action": "insert"}})
    elif op in ("session_start", "turn_end", "tool_result", "key_down"):
        emit({"type": "response", "id": frame["id"], "ok": True, "result": None})
    else:
        emit({"type": "response", "id": frame["id"], "ok": False, "error": "unknown op " + str(op)})
