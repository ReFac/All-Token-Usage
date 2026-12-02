"""Synthetic fixtures for documented local/portable log formats."""
import datetime
import json
import os
from pathlib import Path
import plistlib
import sys
import subprocess
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent / "reference"))

import extended_logs
import extended_scan
import lmstudio_reader


STAMP = "2026-11-28T10:00:00Z"


def write(home, relative, payload):
    destination = home / relative
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_text(payload, encoding="utf-8")
    return destination


def write_json(home, relative, data):
    return write(home, relative, json.dumps(data))


def write_lines(home, relative, items):
    return write(home, relative, "\n".join(map(json.dumps, items)) + "\n")


class SourceLogTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.home = Path(self.temp.name)
        self.addCleanup(self.temp.cleanup)

    def scan(self, name, *, count=None, override=None):
        if binary := os.environ.get("TOKEN_USAGE_FRONTEND"):
            request = {"home": str(self.home), "sources": [{"id": name, "path": override}]}
            reply = subprocess.check_output([binary, "__scan-logs"], input=json.dumps(request).encode(), timeout=15)
            reading = json.loads(reply)[name]
            rows, files, failures, note = (reading[k] for k in ("records", "files", "failures", "note"))
        else:
            rows, files, failures, note = extended_logs.scan(name, self.home, {}, override)
        self.assertEqual(failures, 0)
        self.assertIsNone(note)
        if count is not None:
            self.assertEqual(files, count)
        return rows

    def test_batch_detects_unambiguous_installations_without_reading_usage(self):
        executable = ".cmd" if os.name == "nt" else ""
        for program in ("code", "coder", "kiro-cli"):
            command = write(self.home, f"bin/{program}{executable}", "fixture must not be executed")
            command.chmod(0o700)
        app = self.home / "Applications/kIrO.aPP/Contents"
        (app / "MacOS").mkdir(parents=True)
        (app / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "Kiro"}))
        (app / "MacOS/Kiro").touch(mode=0o700)

        specs = [{"id": name, "read": False, "installedOnly": True}
                 for name in ("dots", "every-code", "kiro", "gemini", "copilot-chat")]
        env = {"PATH": str(self.home / "bin"), "GEMINI_CLI_HOME": str(self.home / "gemini-settings")}
        write_json(self.home, "gemini-settings/.gemini/settings.json", {"fixture": "configured"})
        write(self.home, "gemini-settings/.gemini/tmp/one/chats/session-one.json", "INVALID LOG MUST STAY UNREAD")
        extension = ".vscode/extensions/GitHub.Copilot-Chat-1.0.0/package.json"
        write_json(self.home, extension, {"publisher": "wrong-name", "name": "copilot-chat"})
        def discover():
            with patch.object(extended_logs, "scan", side_effect=AssertionError("metadata-only scans must not read history")):
                return extended_scan.batch({"home": str(self.home), "environment": env, "sources": specs})

        batch = discover()
        self.assertTrue(batch["kiro"]["detected"])
        self.assertTrue(batch["gemini"]["detected"])
        self.assertFalse(batch["every-code"]["detected"])
        self.assertFalse(batch["dots"]["detected"])
        self.assertFalse(batch["copilot-chat"]["detected"])
        self.assertEqual(batch["gemini"]["files"], 0)
        self.assertEqual(batch["gemini"]["records"], [])
        with patch.object(extended_scan.sys, "platform", "darwin"):
            self.assertTrue(extended_scan.InstallationDiscovery(self.home, {}).has("kiro"))
        write_json(self.home, "bin/node_modules/@just-every/code/package.json", {"name": "@just-every/code"})
        write_json(self.home, extension, {"publisher": "GitHub", "name": "copilot-chat"})
        batch = discover()
        self.assertTrue(batch["every-code"]["detected"])
        self.assertTrue(batch["copilot-chat"]["detected"])

    def test_batch_does_not_promote_pi_files_to_dots(self):
        path = ".pi/agent/sessions/project/one.jsonl"
        entries = [{"type": "session", "id": "shared"}, {"type": "message", "id": "one", "timestamp": STAMP,
                    "message": {"role": "assistant", "provider": "anthropic", "usage": {"input": 3, "output": 2}}}]
        write_lines(self.home, path, entries)
        def scan():
            return extended_scan.batch({"home": str(self.home), "sources": [{"id": "pi"}, {"id": "dots"}]})
        batch = scan()
        self.assertTrue(batch["pi"]["detected"])
        self.assertEqual(batch["dots"]["files"], 0)
        self.assertFalse(batch["dots"]["detected"])
        entries[1]["message"]["provider"] = "dots"
        write_lines(self.home, path, entries)
        self.assertTrue(scan()["dots"]["detected"])

    def test_lm_studio_final_records_and_mirror_identity(self):
        initial = {"id": "chatcmpl-1", "created": 1795860000, "model": "lmstudio-community/gpt-local",
                   "choices": [{"message": {"content": 'PRIVATE OUTPUT } "usage": {"prompt_tokens": 999}'}}],
                   "usage": {"prompt_tokens": 70, "completion_tokens": 20, "total_tokens": 90,
                             "prompt_tokens_details": {"cached_tokens": 30},
                             "completion_tokens_details": {"reasoning_tokens": 8}}}
        followup = {"id": "resp_2", "model": "lmstudio-community/gpt-local", "previous_response_id": "chatcmpl-1",
                    "output": [{"type": "message", "content": "PRIVATE BODY"}],
                    "usage": {"input_tokens": 15, "output_tokens": 9, "total_tokens": 24,
                              "input_tokens_details": {"cached_tokens": 4, "cache_creation_input_tokens": 3},
                              "output_tokens_details": {"reasoning_tokens": 4}}}
        empty = {"id": "resp_unmeasured", "output": [{"usage": {"input_tokens": 99}}]}
        header = "[2026-11-28 10:25:10][INFO][local-model]"
        wrapped = lambda value: header + "\nFinal response: " + json.dumps(value, indent=2) + "\n"
        home = ".lmstudio/server-logs/2026-11"
        log = write(self.home, home + "/one.log",
                    wrapped(initial) + header + '\nFinal response: {"id":"truncated",\n' + wrapped(followup) + wrapped(empty))
        # A mirror can add the server's actual conversation ID without creating another response.
        mirror = dict(initial, conversation={"id": "server-conversation"})
        write(self.home, home + "/mirror.log", wrapped(mirror))
        rows = list(lmstudio_reader.read(log))
        self.assertEqual([row["eventID"] for row in rows], ["chatcmpl-1", "resp_2"])
        self.assertEqual(rows[1]["parentConversationID"], "chatcmpl-1")
        self.assertEqual(rows[1]["tokens"],
                         {"input": 15, "output": 9, "total": 24, "cachedInput": 4, "cacheWrite": 3, "reasoning": 4})
        stored = {row["eventID"]: row for row in self.scan("lmstudio", count=2)}
        self.assertEqual(stored["chatcmpl-1"]["conversationID"], "server-conversation")
        self.assertEqual(stored["chatcmpl-1"]["tokens"]["input"], 70)
        self.assertEqual([row["reportedCostUSD"] for row in stored.values()], [0, 0])
        self.assertNotIn("PRIVATE", json.dumps(stored))

    def test_gemini_per_message_counters_and_final_message_updates(self):
        session = "test-session"
        first = {"id": "first", "type": "gemini", "model": "gemini-3-pro-preview", "timestamp": STAMP,
                 "content": "PRIVATE RESPONSE", "tokens": {"input": 10, "cached": 3, "output": 4, "thoughts": 2, "tool": 1, "total": 17}}
        second = {"id": "second", "type": "gemini", "model": "gemini-3-flash-preview", "timestamp": STAMP,
                  "tokens": {"input": 12, "cached": 5, "output": 9, "thoughts": 3, "tool": 2, "total": 26}}
        revision = {"type": "message_update", "id": "second", "tokens": dict(second["tokens"], output=10, total=27)}
        header = {"sessionId": session, "projectHash": "test-project"}
        root = ".gemini/tmp/fixture/chats/session-fixture"
        write_json(self.home, root + ".json", dict(header, messages=[first, second]))
        write_lines(self.home, root + ".jsonl", [header, first, second, revision,
                    {"type": "user", "id": "request", "tokens": {"input": 900}}])
        rows = {row["eventID"]: row for row in self.scan("gemini", count=2)}
        self.assertEqual(set(rows), {"first", "second"})
        self.assertEqual(rows["first"]["tokens"], {"input": 11, "output": 6, "total": 17, "cachedInput": 3, "reasoning": 2})
        self.assertEqual(rows["second"]["tokens"], {"input": 14, "output": 13, "total": 27, "cachedInput": 5, "reasoning": 3})
        self.assertEqual(rows["second"]["model"], "gemini-3-flash-preview")
        self.assertNotIn("reportedCostUSD", rows["second"])
        self.assertNotIn("PRIVATE", json.dumps(rows))

    def test_pi_branched_sessions_and_dots_provider_alias(self):
        root = ".pi/agent/sessions/project/"
        def message(event, vendor, cost):
            return {"type": "message", "id": event, "timestamp": STAMP,
                    "message": {"role": "assistant", "model": "tracked-model", "provider": vendor,
                                "usage": {"input": 8, "cacheRead": 2, "cacheWrite": 1, "output": 4,
                                          "totalTokens": 15, "cost": {"total": cost}}}}
        original = message("shared", "anthropic", 0.1)
        write_lines(self.home, root + "original.jsonl", [{"type": "session", "id": "pi-original"}, original,
                    message("dots-event", "dots", 0)])
        write_lines(self.home, root + "branch.jsonl",
                    [{"type": "session", "id": "pi-branch", "parentSession": "C:\\Example\\original.jsonl"},
                     original, message("branch-only", "anthropic", 0.2)])
        rows = {row["eventID"]: row for row in self.scan("pi", count=2)}
        self.assertEqual(set(rows), {"shared", "branch-only"})
        self.assertEqual(rows["shared"]["conversationID"], "pi-original")
        self.assertEqual(rows["branch-only"]["parentConversationID"], "pi-original")
        self.assertEqual(rows["shared"]["tokens"]["input"], 11)
        self.assertEqual(rows["shared"]["reportedCostUSD"], 0.1)
        self.assertTrue(extended_logs.detect("dots", self.home, {}))
        dots, = self.scan("dots", count=2)
        self.assertEqual((dots["eventID"], dots["reportedCostUSD"]), ("dots-event", 0))

    def test_cumulative_droid_craft_and_reasonix_mirrors(self):
        droid_base = {"sessionId": "dr-session", "model": "factory-model", "providerLock": "anthropic"}
        for folder, count in (("a", 100), ("z", 80)):
            write_json(self.home, ".factory/sessions/" + folder + "/same.settings.json",
                       dict(droid_base, tokenUsage={"inputTokens": count, "cacheReadTokens": 15,
                                                    "cacheCreationTokens": 2, "outputTokens": 5, "thinkingTokens": 1}))
        droid, = self.scan("droid", count=2)
        self.assertEqual(droid["tokens"], {"input": 117, "output": 6, "cachedInput": 15, "cacheWrite": 2, "reasoning": 1})
        self.assertNotIn("reportedCostUSD", droid)
        craft = {"id": "craft-session", "model": "craft-model", "lastMessageAt": 1795860000000,
                 "tokenUsage": {"inputTokens": 10, "outputTokens": 2, "cacheReadTokens": 5, "totalTokens": 17, "costUsd": 0.2}}
        write_lines(self.home, ".craft-agent/workspaces/a/sessions/b/session.jsonl", [craft, {"content": "PRIVATE"}])
        craft_row, = self.scan("craft", count=1)
        self.assertEqual(craft_row["reportedCostUSD"], 0.2)
        self.assertEqual(craft_row["tokens"]["input"], 15)
        reason_path = ".reasonix/history/fixture.jsonl."
        write_json(self.home, reason_path + "telemetry.json", {"usage": {"promptTokens": 90, "cacheMissTokens": 50,
                   "cacheHitTokens": 1, "cacheWriteTokens": 6, "completionTokens": 12, "reasoningTokens": 4}})
        write_json(self.home, reason_path + "meta", {"sessionId": "reasonix-test", "model": "reasonix-route", "updated_at": STAMP})
        reason, = self.scan("reasonix", count=1)
        self.assertEqual(reason["tokens"]["cachedInput"], 40)
        self.assertEqual(reason["tokens"]["output"], 12)

    def test_cline_reported_cost_fork_boundary_and_fallback(self):
        base = ".cline/data/sessions/cline-session/"
        def message(id_, model, stamp, cost=None):
            metrics = {"inputTokens": 50, "outputTokens": 10, "cacheReadTokens": 4,
                       "cacheWriteTokens": 2, "reasoningTokenCount": 3}
            if cost is not None:
                metrics["cost"] = cost
            return {"id": id_, "role": "assistant", "ts": stamp, "modelInfo": {"id": model, "provider": "cline"},
                    "metrics": metrics}
        write_json(self.home, base + "cline-session.json", {"metadata": {"importedFrom": {"importedAt": STAMP}}})
        next_stamp = "2026-11-28T11:00:00Z"
        write_json(self.home, base + "root.messages.json", {"messages": [
            message("inherited", "priced", STAMP, 50), message("reported", "priced", next_stamp, 0.25),
            message("free", "cline-free/test", next_stamp), message("unknown", "gpt-test", next_stamp),
        ]})
        rows = {row["eventID"]: row for row in self.scan("cline", count=1)}
        self.assertEqual(set(rows), {"reported", "free", "unknown"})
        self.assertEqual(rows["reported"]["reportedCostUSD"], 0.25)
        self.assertEqual(rows["reported"]["tokens"]["input"], 50)
        self.assertEqual(rows["reported"]["tokens"]["output"], 10)
        self.assertEqual(rows["free"]["reportedCostUSD"], 0)
        self.assertNotIn("reportedCostUSD", rows["unknown"])

    def test_muse_wrapped_and_subagent_identifiers(self):
        micros = int(datetime.datetime.fromisoformat(STAMP.replace("Z", "+00:00")).timestamp() * 1e6)
        config = {"payload_type": "run.model.configured", "payload": {"record": {"model_id": "model",
                  "run_stream": {"id": "run"}}}}
        def item(id_):
            return {"recorded_at": micros, "payload_type": "runtime.session", "payload": {"run_id": "run",
                    "event": {"kind": "goal_usage_attribution", "record": {"usage_id": id_, "usage_family": "provider",
                    "quantity": {"reported": True, "input_tokens": 20, "output_tokens": 10,
                                 "cached_tokens": 4, "reasoning_tokens": 3}}}}}
        base = ".local/share/muse/sessions/main/"
        wrapped = {"retained_frame": True, "children": [{"record_json": json.dumps(x)} for x in [config, item("root")]]}
        write_lines(self.home, base + "session.jsonl", [wrapped])
        write_lines(self.home, base + "subagent/one/session.jsonl", [config, item("root"), item("child")])
        rows = {row["eventID"]: row for row in self.scan("muse", count=2)}
        self.assertEqual(rows["root"]["conversationID"], "main")
        self.assertEqual(rows["child"]["parentConversationID"], "main")
        self.assertEqual(rows["child"]["model"], "model")

    def test_dsh_active_revision_and_seeded_copy(self):
        root = ".dsh/sessions/test/project/"
        def assistant(ident, sequence):
            return {"type": "assistant/message", "seq": sequence, "time": STAMP, "data": {
                "message": {"id": ident, "source": {"model": "deepseek-v4"}},
                "usage": {"inputTokens": 10, "cacheReadTokens": 5, "outputTokens": 2, "reasoningTokens": 1}}}
        header = {"type": "session/start", "data": {"id": "new", "parentSession": {"id": "parent"}, "isSeeded": True, "seedLength": 2}}
        old = write_lines(self.home, root + "session.jsonl", [header, assistant("old-only", 3)])
        new = write_lines(self.home, root + "session.v3.jsonl", [header, assistant("inherited", 1), assistant("fresh", 2)])
        os.utime(old, (100_000, 100_000))
        os.utime(new, (200_000, 200_000))
        write(self.home, root + "session-not-telemetry.jsonl", '{"junk": true}')
        row, = self.scan("dsh", count=1)
        self.assertEqual((row["eventID"], row["parentConversationID"]), ("fresh", "parent"))
        self.assertEqual(row["tokens"]["input"], 15)
        self.assertEqual(row["tokens"]["output"], 3)


if __name__ == "__main__":
    unittest.main()
