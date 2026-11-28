"""Exercise the installed Terminal launcher with local, synthetic data only."""

import datetime as dt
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


def check_session_lineage(agent, root):
    path = root / "open-code-lineage.db"
    with sqlite3.connect(path) as db:
        db.executescript("""
            CREATE TABLE session (id TEXT, title TEXT, directory TEXT, parent_id TEXT);
            CREATE TABLE message (session_id TEXT, id TEXT, time_created INTEGER, data TEXT);
            CREATE TABLE session_v2 (id TEXT, title TEXT, directory TEXT, parent_id TEXT, fork_session_id TEXT, time_created INTEGER);
            CREATE TABLE session_message (session_id TEXT, id TEXT, time_created INTEGER, type TEXT, data TEXT);
            INSERT INTO session VALUES ('old-root','Old root','/the-project',NULL), ('old-child','Old child','/the-project','old-root');
            INSERT INTO message VALUES ('old-child','old-event',1800000010000,'{"role":"assistant","tokens":{"input":8,"output":4}}');
            INSERT INTO session_v2 VALUES ('new-root','New root','/the-project',NULL,NULL,1800000000000),
                ('new-child','New child','/the-project','new-root',NULL,1800000000000),
                ('fork','New fork','/the-project',NULL,'new-root',1800000005000);
            INSERT INTO session_message VALUES
                ('new-child','new-event',1800000010000,'assistant','{"tokens":{"input":8,"output":4}}'),
                ('fork','copy',1800000001000,'assistant','{"tokens":{"input":8,"output":4}}'),
                ('fork','fork-event',1800000010000,'assistant','{"tokens":{"input":8,"output":4}}');
        """)
    rows = {row["eventID"]: row for row in agent.opencode_db(path)}
    assert set(rows) == {"old-event", "new-event", "fork-event"}
    assert (rows["old-event"]["parentConversationID"], rows["old-event"]["parentTitle"]) == ("old-root", "Old root")
    assert (rows["new-event"]["parentConversationID"], rows["new-event"]["parentTitle"]) == ("new-root", "New root")
    assert "parentConversationID" not in rows["fork-event"]

    session = root / "kimi-lineage" / "kimi-owner"
    session.mkdir(parents=True)
    (session / "state.json").write_text('{"title":"Kimi conversation"}', encoding="utf-8")
    for stream in ("main", "root", "agent-0"):
        path = session / "agents" / stream / "wire.jsonl"
        path.parent.mkdir(parents=True)
        path.write_text('{"type":"usage.record","usage":{"inputOther":8,"output":4}}\n', encoding="utf-8")
        row, = agent.kimi_current(path)
        assert row["conversationID"] == "kimi-owner"
        assert row.get("agentID") == (stream if stream == "agent-0" else None)
        assert row.get("parentTitle") == ("Kimi conversation" if stream == "agent-0" else None)
    path = session / "subagents" / "legacy-child" / "wire.jsonl"
    path.parent.mkdir(parents=True)
    path.write_text('{"message":{"type":"StatusUpdate","payload":{"token_usage":{"input_other":8,"output":4}}}}\n',
                    encoding="utf-8")
    row, = agent.kimi_legacy(path)
    assert row["agentID"] == "legacy-child"
    assert row["conversationID"] == "kimi-owner"


def check_conversation_labels(agent, root):
    workspace = root / "Development Space"
    antigravity = root / "antigravity-workspace-fixture"
    transcript = antigravity / "brain" / "sample" / ".system_generated" / "logs" / "transcript.jsonl"
    transcript.parent.mkdir(parents=True)
    transcript.write_text(json.dumps({"type": "PLANNER_RESPONSE", "step_index": 3, "input_tokens": 5,
                                      "output_tokens": 7, "content": "Ignore generated text"}) + "\n", encoding="utf-8")
    with sqlite3.connect(antigravity / "conversation_summaries.db") as db:
        db.executescript("""
            CREATE TABLE conversation_summaries (conversation_id TEXT, title TEXT, workspace_uris TEXT, parent_conversation_id TEXT);
            INSERT INTO conversation_summaries VALUES ('parent','Parent title',NULL,NULL);
        """)
        db.execute("INSERT INTO conversation_summaries VALUES (?, ?, ?, ?)",
                   ("sample", "Stored Antigravity title", json.dumps([workspace.as_uri()]), "parent"))
    scan_env = {"HOME": str(root / "isolated"), "USERPROFILE": str(root / "isolated"),
                "ANTIGRAVITY_CLI_DIR": str(antigravity)}
    scope = agent.SCAN_ENVIRONMENT.set(scan_env)
    try:
        (path, parse), = agent.antigravity_sources()
        row, = parse(path)
    finally:
        agent.SCAN_ENVIRONMENT.reset(scope)
    assert (row["conversationID"], row["eventID"], row["tokens"]["total"]) == ("sample", "3", 12)
    assert (row["title"], row["project"]) == ("Stored Antigravity title", str(workspace))
    assert (row["parentConversationID"], row["parentTitle"]) == ("parent", "Parent title")

    claude = root / "claude-title-fixture.jsonl"
    entries = [
        {"type": "summary", "summary": "Stored old summary", "leafUuid": "leaf"},
        {"type": "custom-title", "customTitle": "Saved name", "sessionId": "custom"},
        {"type": "ai-title", "aiTitle": "Overridden name", "sessionId": "custom"},
        {"type": "ai-title", "aiTitle": "AI-generated name", "sessionId": "generated"},
        {"type": "user", "sessionId": "unknown", "message": {"content": "Ignore prompt text"}},
    ]
    for name in ("legacy", "custom", "generated", "unknown"):
        entries.append({"type": "assistant", "sessionId": name, "uuid": "leaf" if name == "legacy" else name,
                        "message": {"id": name + "-event", "model": "claude-test",
                                    "usage": {"input_tokens": 1, "output_tokens": 2}}})
    claude.write_text("".join(json.dumps(entry) + "\n" for entry in entries), encoding="utf-8")
    titles = {row["conversationID"]: row.get("title") for row in agent.claude_file(claude)}
    assert titles == {"legacy": "Stored old summary", "custom": "Saved name", "generated": "AI-generated name", "unknown": None}


def check_live_polling(root, target):
    runtime = target if os.name == "nt" else target / ".token-usage-runtime"
    sys.path.insert(0, str(runtime))
    try:
        import token_usage as cli
    finally:
        sys.path.pop(0)

    check_session_lineage(cli.agent, root)
    check_conversation_labels(cli.agent, root)

    plan = cli.accounts.parse_kimi({"usages": {"limit_5h": {"used_ratio": 0.12},
                                             "limit_month_total": {"used_ratio": 0.5},
                                             "limit_month_code": {"used_ratio": 0.2}}})
    assert [row["name"] for row in plan[0]] == ["Five-hour limit", "Monthly membership credits"]
    assert [row["usedPercent"] for row in plan[0]] == [12, 50]
    assert plan[1:] == ("Kimi Membership", None)
    kimi_home = root / "kimi-auth-fixture"
    credentials = kimi_home / "credentials"
    credentials.mkdir(parents=True)
    expiry = dt.datetime.now(dt.timezone.utc) + dt.timedelta(minutes=2)
    (credentials / "kimi-code.json").write_text(json.dumps({"access_token": "fixture-account-token",
                                                          "expires_at": expiry.isoformat()}), encoding="utf-8")
    with mock.patch.object(cli.accounts, "get_json", return_value={"usages": {"limit_5h": {"used_ratio": 0}}}) as request:
        base = {"KIMI_CODE_HOME": str(kimi_home), "KIMI_CODE_API_KEY": "sk-kimi-fixture"}
        assert cli.accounts.kimi({**base, "TOKEN_USAGE_PLAN_AUTHENTICATION": "account"})[0]
        assert request.call_args.args[1]["Authorization"] == "Bearer fixture-account-token"
        assert cli.accounts.kimi(base)[0]
        assert request.call_args.args[1]["Authorization"] == "Bearer fixture-account-token"
        assert cli.accounts.kimi({**base, "TOKEN_USAGE_PLAN_AUTHENTICATION": "apiKey"})[0]
        assert request.call_args.args[1]["Authorization"] == "Bearer sk-kimi-fixture"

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

    store = cli.Store(root / "remote-inventory-state")
    store.mutate("settings.json", {}, lambda settings: settings.update(remoteHosts=[
        {"destination": "alpha"}, {"destination": "beta"},
    ]))
    collector = cli.Collector(store)
    primary = {"provider": "cursor", "source": "ide", "conversationID": "same-root"}
    child = {"provider": "cursor", "source": "ide", "conversationID": "child", "parentConversationID": "same-root",
             "origin": "untrusted", "timestamp": "2026-11-28T17:30:10.123Z"}
    answers = {"alpha": [primary, child], "beta": [primary]}

    def fake_ssh(host, command):
        if "inventory" not in command:
            return subprocess.CompletedProcess(command, 0, stdout=b"[]")
        answer = answers[host]
        return subprocess.CompletedProcess(command, 2 if answer is None else 0,
                                           stdout=json.dumps(answer).encode())

    with mock.patch.object(cli, "ssh_runner", return_value=["fixture-agent"]), \
            mock.patch.object(cli, "ssh", side_effect=fake_ssh), \
            mock.patch.object(cli.agent, "scan", side_effect=scan), \
            mock.patch.object(cli.agent, "scan_cursor_ide", return_value=([primary], {"files": 0, "failures": 0})):
        first = collector.tick("cursor", force=True)["inventory"]
        assert {(row.get("origin"), row["conversationID"]) for row in first} == {
            (None, "same-root"), ("alpha", "same-root"), ("alpha", "child"), ("beta", "same-root"),
        }
        assert next(row for row in first if row["conversationID"] == "child")["parentConversationID"] == "same-root"
        answers.update(alpha=None, beta=[])
        second = collector.tick("cursor", force=True)["inventory"]
        assert {(row.get("origin"), row["conversationID"]) for row in second} == {
            (None, "same-root"), ("alpha", "same-root"), ("alpha", "child"),
        }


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
        family = [dict(exported[0], title="Main session"),
                  dict(exported[0], conversationID="child", parentConversationID="conversation", eventID="child-turn"),
                  dict(exported[0], conversationID="child", parentConversationID="conversation", agentID="worker", eventID="nested-turn")]
        fixture.write_text(json.dumps(family), encoding="utf-8")
        terminal("import", str(fixture))
        result = json.loads(terminal("sessions", "--cached", "--json"))["rows"]
        assert len(result) == 1 and result[0]["members"] == ["conversation", "child", "worker"]
        assert result[0]["usage"]["total"]["sum"] == 315 and result[0]["name"] == "Main session"
        result = json.loads(terminal("sessions", "--cached", "--session", "worker", "--json"))["summary"]
        assert result["total"]["sum"] == 105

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
            database.execute("INSERT INTO cursorDiskKV VALUES (?, ?)", (
                "composerData:metadata-child", json.dumps({"name": "Worker", "createdAt": 1_795_860_000_000,
                    "lastUpdatedAt": 1_795_868_000_000, "subagentInfo": {"parentComposerId": "metadata-only",
                    "rootParentConversationId": "metadata-only"}}),
            ))
        database.close()
        agent_launcher = target / ("token-usage-agent.cmd" if os.name == "nt" else "token-usage-agent")
        children = json.loads(invoke([str(agent_launcher), "inventory", "--provider", "cursor"], env))
        indexed = {row["conversationID"]: row for row in children}
        assert indexed["metadata-child"]["parentConversationID"] == "metadata-only"
        assert indexed["metadata-child"]["timestamp"] > indexed["metadata-only"]["timestamp"]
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

        dashboard_csv = root / "cursor-usage.csv"
        dashboard_csv.write_text("Date,User,Model,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output Tokens,Total Tokens\n"
                                 '2026-11-28T00:15:00Z,"Example, Person",composer-2.5,2,3,7,5,17\n', encoding="utf-8-sig")
        assert terminal("import", str(dashboard_csv), "--provider", "cursor").startswith("1 Cursor account")
        imported = json.loads(terminal("cursor-usage", "--imported", "--json"))["report"]
        assert imported["importedFromCSV"] is True and imported["buckets"][0]["tokens"]["total"] == 17
        assert json.loads(terminal("cursor-usage", "--cached", "--json"))["report"] == dashboard
        assert json.loads(terminal("sessions", "--provider", "cursor", "--cached", "--json")) == conversations

        hooks = root / ".cursor" / "hooks.json"
        hooks.parent.mkdir(exist_ok=True)
        unrelated = {"version": 1, "hooks": {"stop": [{"command": "existing"}], "afterFileEdit": [{"command": "format"}]}}
        hooks.write_text(json.dumps(unrelated), encoding="utf-8")
        assert "enabled" in terminal("cursor-hooks", "enable")
        terminal("cursor-hooks", "enable")
        assert len(json.loads(hooks.read_bytes())["hooks"]["stop"]) == 2
        assert "disabled" in terminal("cursor-hooks", "disable")
        assert json.loads(hooks.read_bytes()) == unrelated

        payload = {"hook_event_name": "stop", "conversation_id": "measured-ide", "generation_id": "desktop-turn",
                   "model_id": "grok-4.7", "input_tokens": 100, "output_tokens": 4, "cache_read_tokens": 85,
                   "cache_write_tokens": 2, "text": "Discard this field"}
        log = desktop / "logs" / "one" / "cursor.hooks.workspaceId-fixture.log"
        log.parent.mkdir(parents=True)
        log.write_text("[2026-11-28T00:01:02.000Z] Hook\nstop\n\nINPUT:\n" + json.dumps(payload, indent=2)
                       + "\nOUTPUT:\n{}\n", encoding="utf-8")
        result = subprocess.run(launcher + ["cursor-hooks", "record"], input=json.dumps(payload), text=True,
                                encoding="utf-8", capture_output=True, check=True, env=env)
        assert result.stdout.strip() == "{}"
        discarded = next((root / "state" / "CursorHooks").glob("*.json"))
        assert "text" not in json.loads(discarded.read_bytes())
        refreshed = json.loads(terminal("refresh", "--provider", "cursor", "--json"))
        assert refreshed["summary"]["total"]["sum"] == 123
        usage = json.loads(terminal("export", "-", "--provider", "cursor", "--cached"))
        hook_events = [row for row in usage if row["eventID"] == "cursor-hook:desktop-turn"]
        assert len(hook_events) == 1 and hook_events[0]["timestamp"].startswith("2026-11-28T00:01:02")

        identity = terminal("account", "add", "codex", "Fixture").strip()
        terminal("account", "use", "codex", identity)
        profile = json.loads(terminal("account", "list", "codex", "--json"))
        assert profile["active"] == identity
        assert profile["profiles"][0]["name"] == "Fixture"
        terminal("account", "use", "codex", "default")
        terminal("plan", "configure", "glm", "--region", "cn", "--auth", "api-key")
        plan = json.loads(terminal("plan", "status", "glm", "--json"))
        assert plan == {"options": {"region": "cn", "authentication": "apiKey"}, "hasAPIKey": False, "hasCookie": False}

    print(f"Portable Terminal checks passed on {platform.system()} {architecture}.")


if __name__ == "__main__":
    run()
