"""Exercise the installed Terminal launcher with local, synthetic data only."""

import json
import os
from pathlib import Path
import platform
import sqlite3
import subprocess
import sys
import tempfile
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]


def invoke(command, env=None):
    result = subprocess.run(command, env=env, text=True, encoding="utf-8", capture_output=True)
    if result.returncode:
        raise RuntimeError(f"{command!r} exited {result.returncode}\n{result.stdout}\n{result.stderr}")
    return result.stdout


def check_live_polling(root, target):
    runtime = target if os.name == "nt" else target / ".token-usage-runtime"
    sys.path.insert(0, str(runtime))
    try:
        import token_usage as cli
    finally:
        sys.path.pop(0)

    store = cli.Store(root / "watch-state")
    collector = cli.Collector(store)
    observed = []

    def scan(name, status, environment=None):
        observed.append("usage")
        status[name] = {"provider": name, "files": 0, "failures": 0, "events": 0}
        return []

    def quota(name, title, store_root, environment):
        observed.append("quota")
        return {"provider": name, "windows": []}

    def intervals(usage, quota):
        store.mutate("settings.json", {}, lambda config: config.update(polling={
            "codex": {"usageSeconds": usage, "quotaSeconds": quota},
        }))

    with mock.patch.object(cli.agent, "scan", side_effect=scan), \
            mock.patch.object(cli.accounts, "probe", side_effect=quota), \
            mock.patch.object(cli.time, "monotonic", return_value=1_000) as clock:
        collector.tick("codex", mode="all")
        assert observed == ["usage", "quota"]
        clock.return_value = 1_050
        collector.tick("codex", mode="all")
        assert observed == ["usage", "quota"]
        intervals(30, None)
        collector.tick("codex", mode="all")
        assert observed == ["usage", "quota", "usage"]
        intervals(180, 45)
        collector.tick("codex", mode="all")
        assert observed == ["usage", "quota", "usage", "quota"]
        clock.return_value = 1_090
        collector.tick("codex", mode="all")
        assert observed == ["usage", "quota", "usage", "quota"]


def run():
    architecture = platform.machine().lower()
    expected = os.environ.get("TOKEN_USAGE_CHECK_ARCH")
    if expected:
        accepted = {"x64": {"amd64", "x86_64"}, "arm64": {"arm64", "aarch64"}}
        assert architecture in accepted[expected], f"Incorrect Python architecture: {architecture}"

    with tempfile.TemporaryDirectory(prefix="token-usage-check-") as directory:
        root = Path(directory)
        target = root / "CLI Test Bin"
        env = dict(os.environ, TOKEN_USAGE_DATA_DIR=str(root / "state"), PYTHONUTF8="1")
        env["USERPROFILE" if os.name == "nt" else "HOME"] = str(root)
        env.pop("CURSOR_USAGE_COOKIE", None)
        if os.name == "nt":
            invoke(["pwsh", "-NoProfile", "-File", str(ROOT / "remote" / "install.ps1"), str(target)], env)
            launcher = [str(target / "token-usage.cmd")]
        else:
            invoke(["sh", str(ROOT / "remote" / "install.sh"), str(target)], env)
            launcher = [str(target / "token-usage")]
        check_live_polling(root, target)

        def terminal(*arguments):
            return invoke(launcher + list(arguments), env)

        assert terminal("--version").startswith("token-usage ")
        assert "--provider" in terminal("help", "sessions")
        assert "--provider" in terminal("help", "refresh")
        assert "login" in terminal("help", "account")
        assert "--region" in terminal("help", "plan", "configure")
        assert "PROVIDER|all usage|quota|both MINUTES|off|default" in " ".join(
            terminal("help", "settings", "polling").split())
        assert "Codex · Usage 15 min · Quota 15 min" in terminal("settings")
        terminal("settings", "polling", "CoDeX", "QuOtA", "4.5")
        terminal("settings", "polling", "grok", "usage", "off")
        terminal("settings", "polling", "devin", "usage", "7")
        settings_file = root / "state" / "settings.json"
        saved = json.loads(settings_file.read_bytes())
        del saved["polling"]["grok"]["usageSeconds"]  # Swift omits an explicitly disabled interval.
        settings_file.write_text(json.dumps(saved), encoding="utf-8")
        terminal("settings", "polling", "all", "quota", "12")
        settings = json.loads(terminal("settings", "--json"))
        assert settings["polling"]["grok"].get("usageSeconds") is None
        assert settings["polling"]["devin"] == {"usageSeconds": 420, "quotaSeconds": 720}
        terminal("settings", "polling", "ALL", "USAGE", '3"15')
        settings = json.loads(terminal("settings", "--json"))
        assert settings["polling"]["codex"] == {"usageSeconds": 195, "quotaSeconds": 720}
        assert settings["polling"]["devin"]["usageSeconds"] == 420
        terminal("settings", "polling", "ALL", "BOTH", "DEFAULT")
        settings = json.loads(terminal("settings", "--json"))
        assert settings["polling"]["codex"] == {"usageSeconds": 900, "quotaSeconds": 900}
        assert settings["polling"]["devin"] == {"usageSeconds": 420, "quotaSeconds": 900}
        terminal("settings", "polling", "codex", "quota", "4.5")
        terminal("settings", "provider-order", "cursor,codex")
        terminal("settings", "menu-providers", "codex,cursor")
        settings = json.loads(terminal("settings", "--json"))
        assert settings["polling"]["codex"]["quotaSeconds"] == 270
        assert settings["providerOrder"] == ["cursor", "codex"]
        assert settings["menuBarOptions"]["visibleProviders"] == ["codex", "cursor"]

        fixture = root / "usage.json"
        fixture.write_text(json.dumps([{
            "provider": "codex", "conversationID": "conversation", "eventID": "request",
            "model": "gpt-6.2-sol", "tokens": {"input": 100, "output": 5, "cachedInput": 25, "cacheWrite": 0},
        }]), encoding="utf-8")
        terminal("import", str(fixture))
        terminal("import", str(fixture))
        report = json.loads(terminal("overview", "--cached", "--json"))
        assert report["summary"]["total"]["sum"] == 105
        assert report["summary"]["cacheHitRate"] == 0.25
        exported = json.loads(terminal("export", "-", "--cached"))
        assert len(exported) == 1

        desktop = root / "Fixture Cursor"
        env["CURSOR_USER_DATA_DIR"] = str(desktop)
        env["TOKEN_USAGE_CAPTURE_DIR"] = str(root / "captures")
        storage = desktop / "User" / "globalStorage"
        storage.mkdir(parents=True)
        with sqlite3.connect(storage / "conversation-search.db") as database:
            database.execute("CREATE TABLE conversations (id TEXT, title TEXT, updated_at INTEGER, source TEXT)")
            database.executemany("INSERT INTO conversations VALUES (?, ?, ?, ?)", [
                ("metadata-only", "Desktop Conversation", 1_795_867_000_000, "local"),
                ("measured-ide", "Measured Conversation", 1_795_867_000_000, "local"),
                ("bc-remote", "Cloud Conversation", 1_795_867_000_000, "cloud-cache"),
            ])
        database.close()
        with sqlite3.connect(storage / "state.vscdb") as database:
            database.execute("CREATE TABLE cursorDiskKV (key TEXT PRIMARY KEY, value BLOB)")
            database.execute("INSERT INTO cursorDiskKV VALUES (?, ?)", (
                "composerData:metadata-only", json.dumps({"createdAt": 1_795_860_000_000,
                    "workspaceIdentifier": {"uri": {"fsPath": "/fixture/workspace"}}, "tokenCount": {"inputTokens": 0}}),
            ))
        database.close()
        def attr(key, value, kind="stringValue"):
            return {"key": key, "value": {kind: str(value)}}
        capture = root / "captures" / "Cursor"
        capture.mkdir(parents=True)
        (capture / "ide.json").write_text(json.dumps({"resourceLogs": [{
            "resource": {"attributes": [attr("service.name", "cursor"), attr("cursor.surface", "desktop")]},
            "scopeLogs": [{"scope": {"name": "cursor.telemetry"}, "logRecords": [{
                "body": {"stringValue": "api_request"}, "attributes": [
                    attr("cursor.conversation.id", "measured-ide"), attr("cursor.event.id", "request"),
                    attr("cursor.model.name", "composer-2.5"), attr("cursor.api.request.input_tokens", 4, "intValue"),
                    attr("cursor.api.request.output_tokens", 5, "intValue"), attr("cursor.api.request.cache_read_tokens", 8, "intValue"),
                    attr("cursor.api.request.cache_creation_tokens", 2, "intValue"),
                ],
            }]}],
        }]}), encoding="utf-8")
        terminal("settings", "polling", "cursor", "both", "off")
        refreshed = json.loads(terminal("refresh", "--provider", "Cursor", "--json"))
        assert set(refreshed) == {"summary", "rows", "sources", "accounts", "remote"}
        assert refreshed["summary"]["total"]["sum"] == 19
        assert len(refreshed["sources"]) == 1 and refreshed["sources"][0]["provider"] == "cursor"
        assert len(refreshed["accounts"]) == 1 and refreshed["accounts"][0]["provider"] == "cursor"
        assert refreshed["accounts"][0]["checkedAt"] is not None
        assert refreshed["remote"] == {} and not (root / "state" / "prices.json").exists()
        conversations = json.loads(terminal("sessions", "--provider", "cursor", "--json"))
        by_id = {row["conversationID"]: row for row in conversations["rows"]}
        assert set(by_id) == {"metadata-only", "measured-ide"}
        assert by_id["metadata-only"]["project"] == "/fixture/workspace" and by_id["metadata-only"]["usage"] is None
        assert by_id["measured-ide"]["source"] == "ide" and by_id["measured-ide"]["usage"]["total"]["sum"] == 19
        assert conversations["summary"]["total"]["sum"] == 19
        assert json.loads(terminal("sessions", "--provider", "cursor", "--cached", "--json")) == conversations

        observations = root / "state" / "observations.json"
        current = json.loads(observations.read_bytes())
        current["cursorAccountUsage"] = {"startAt": 0, "fetchedAt": 100, "buckets": [
            {"day": 0, "events": 1, "model": "fixture-model", "tokens": {"total": 23}},
        ]}
        observations.write_text(json.dumps(current), encoding="utf-8")
        dashboard = json.loads(terminal("cursor-usage", "--cached", "--json"))["report"]
        assert dashboard["buckets"][0]["day"].startswith("2001-01-01")
        assert dashboard["buckets"][0]["tokens"]["total"] == 23

        identity = terminal("account", "add", "codex", "Fixture").strip()
        terminal("account", "use", "codex", identity)
        profile = json.loads(terminal("account", "list", "codex", "--json"))
        assert profile["active"] == identity
        assert profile["profiles"][0]["name"] == "Fixture"
        terminal("account", "use", "codex", "default")
        terminal("plan", "configure", "glm", "--region", "cn")
        plan = json.loads(terminal("plan", "status", "glm", "--json"))
        assert plan == {"options": {"region": "cn"}, "hasAPIKey": False, "hasCookie": False}

    print(f"Portable Terminal checks passed on {platform.system()} {architecture}.")


if __name__ == "__main__":
    run()
