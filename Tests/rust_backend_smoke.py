"""Verify the Rust collector and desktop settings against an isolated data store."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def put_log(path, rows):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(json.dumps(row) + "\n" for row in rows), encoding="utf-8")
    return path


def check_transcripts(binary, root):
    def read(name, *paths):
        return json.loads(subprocess.check_output(
            [binary, "__read-transcripts", name],
            input=json.dumps([str(path) for path in paths]).encode(),
            timeout=10,
        ))

    codex = put_log(root / "rollout.jsonl", [
        {"type": "session_meta", "payload": {"id": "session"}},
        {"type": "event_msg", "timestamp": "2026-11-30T23:10:00+02:00",
         "payload": {"type": "task_started", "turn_id": "turn"}},
        {"type": "token_usage_record", "timestamp": 1796073001000,
         "payload": {"response_id": "reply", "usage": {"input_tokens": 80, "output_tokens": 3}}},
    ])
    rollout, missing = read("codex", codex, root / "missing")
    assert missing is None
    assert rollout["turn"]["running"]
    assert rollout["records"][0]["eventID"] == "response:reply"
    assert rollout["records"][0]["timestamp"].endswith("Z")

    claude = put_log(root / "parent/subagents/agent-test.jsonl", [
        {"type": "summary", "leafUuid": "leaf", "summary": "Summary"},
        {"type": "custom-title", "sessionId": "child", "customTitle": "Custom"},
        *({"type": "assistant", "sessionId": "child", "uuid": "leaf", "message": {
            "id": "request", "model": "claude-test",
            "usage": {"input_tokens": 8, "cache_read_input_tokens": 40, "cache_creation_input_tokens": 5,
                      "cache_creation": {"ephemeral_1h_input_tokens": 5}, "output_tokens": output},
        }} for output in (12, 4)),
    ])
    (row,) = read("claude", claude)[0]["records"]
    assert row["tokens"] == {"input": 53, "output": 12, "cachedInput": 40, "cacheWrite": 5}
    assert (row["parentConversationID"], row["agentID"], row["title"], row["cacheWriteLong"]) == ("parent", "test", "Custom", 5)

    kimi = put_log(root / "fork/agents/worker/wire.jsonl", [
        {"type": "usage.record", "usage": {"inputOther": 65}},
        {"type": "forked"},
        {"type": "usage.record", "usage": {"inputOther": 5, "inputCacheRead": 3, "output": 2}},
    ])
    (root / "fork/state.json").write_text('{"title":"Kimi thread"}', encoding="utf-8")
    (row,) = read("kimi", kimi)[0]["records"]
    assert (row["conversationID"], row["eventID"], row["agentID"], row["parentTitle"]) == (
        "fork", "worker:3", "worker", "Kimi thread",
    )
    assert row["tokens"]["total"] == 10


def check_desktop(binary, root):
    env = dict(os.environ, TOKEN_USAGE_DATA_DIR=str(root / "state"), TOKEN_USAGE_PYTHON=sys.executable)
    env["USERPROFILE" if os.name == "nt" else "HOME"] = str(root)
    adapter = root / "unused_adapter.py"
    adapter.write_text("from pathlib import Path\nPath(__file__).with_suffix('.ran').touch()\n"
                       "raise SystemExit('The legacy adapter should not run.')\n", encoding="utf-8")
    patch = {
        "language": "simplifiedChinese", "calendarMonths": 8, "menuCalendarMonths": 3,
        "menuBarOptions": {"label": "quota", "statusQuotaProviders": ["codex"], "textLayout": "double"},
        "surfaceAppearance": {"app": "glass", "widgets": "clearGlass"},
        "dashboardOptions": {"overall": {"sectionWidths": {"usageSummary": "half", "dailyActivity": "full"}}},
    }
    requests = [
        {"id": 1, "method": "settings", "params": {"patch": patch}},
        {"id": 2, "method": "settings", "params": {"patch": {"language": "english", "menuCalendarMonths": 2}}},
        {"id": 3, "method": "snapshot", "params": {}},
        {"id": 4, "method": "settings", "params": {}},
        {"id": 5, "method": "settings", "params": {"patch": {"dashboardOptions": {
            "overall": {"sectionWidths": {"dailyActivity": None}}, "provider": {"sectionWidths": {"usageSummary": "full"}}
        }}}},
    ]
    too_large = b'{"id":0,"method":"' + b"x" * 256_000 + b'"}\n'
    wire = too_large + "".join(json.dumps(request) + "\n" for request in requests).encode()
    for path in (root / "absent.py", adapter):
        output = subprocess.check_output(
            [binary, "__desktop-rpc"], env={**env, "TOKEN_USAGE_DESKTOP_ADAPTER": str(path)}, input=wire,
            timeout=20,
        )
        oversized, saved, rejected, snapshot, reloaded, resized = [json.loads(line) for line in output.splitlines()]
        assert oversized["id"] is None and "too large" in oversized["error"]
        assert [entry["id"] for entry in (saved, rejected, snapshot, reloaded, resized)] == [1, 2, 3, 4, 5]
        assert "error" in rejected
        assert saved["result"] == reloaded["result"]
        for key in ("language", "calendarMonths", "menuCalendarMonths", "surfaceAppearance"):
            assert reloaded["result"][key] == patch[key]
        assert reloaded["result"]["menuBarOptions"]["statusQuotaProviders"] == ["codex"]
        widths = resized["result"]["dashboardOptions"]
        assert widths["overall"]["sectionWidths"] == {"usageSummary": "half"}
        assert widths["provider"]["sectionWidths"] == {"usageSummary": "full"}
        assert snapshot["result"]["settings"]["menuBarOptions"]["textLayout"] == "double"
    assert not adapter.with_suffix(".ran").exists()


if __name__ == "__main__":
    binary = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory(prefix="token-usage-rust-check-") as directory:
        root = Path(directory)
        check_transcripts(binary, root)
        check_desktop(binary, root)
    print("Rust transcript collector and desktop storage checks passed.")
