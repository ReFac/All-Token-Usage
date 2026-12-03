"""Exercise the installed Terminal launcher with local, synthetic data only."""

from contextlib import closing
import base64
import datetime as dt
from decimal import Decimal
from hashlib import sha256
import json
import os
from pathlib import Path
import platform
import shutil
import zipfile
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
    rollout = root / "codex-prefix.jsonl"
    prefix = b'{"timestamp":"2026-11-29T00:00:00Z","ordinal":1,'
    rollout.write_bytes(prefix + b'"type":"response_item","payload":"' + b"x" * 400000 + b'"}\n' +
                        b'{ "payload": {"id": "session"}, "type": "session_meta"}\n' +
                        prefix + b'"type":"token_usage_record","payload":{"response_id":"r","usage":{"input_tokens":4,"output_tokens":1}}}')
    decode = json.loads
    with mock.patch.object(agent, "rust_executable", return_value=None), \
         mock.patch.object(agent.json, "loads", wraps=decode) as decoded:
        (row,) = agent.codex_file(rollout, {})
        assert row["tokens"]["input"] == 4 and row["eventID"] == "response:r"
        assert decoded.call_count == 2

    path = root / "open-code-lineage.db"
    with closing(sqlite3.connect(path)) as db, db:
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
    with closing(sqlite3.connect(antigravity / "conversation_summaries.db")) as db, db:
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


def check_native_source_paths(agent, root):
    home = root / "provider-path-fixture"
    custom = home / "combined-kimi"
    current = custom / ".kimi-code" / "sessions" / "workspace" / "modern" / "agents" / "main" / "wire.jsonl"
    legacy = custom / ".kimi" / "sessions" / "workspace" / "legacy" / "wire.jsonl"
    for path in (current, legacy):
        path.parent.mkdir(parents=True)
    current.write_text('{"type":"usage.record","usage":{"inputOther":5,"output":2}}\n', encoding="utf-8")
    legacy.write_text('{"message":{"type":"StatusUpdate","payload":{"token_usage":{"input_other":6,"output":3}}}}\n', encoding="utf-8")
    environment = {"HOME": str(home), "USERPROFILE": str(home)}
    with mock.patch.dict(os.environ, {"TOKEN_USAGE_SKIP_MANAGED": "1"}):
        status = {}
        rows = agent.scan("kimi", status=status, environment=environment, override=str(custom))
        assert status["kimi"]["files"] == 2 and status["kimi"]["failures"] == 0
        assert {row["conversationID"]: row["tokens"]["total"] for row in rows} == {"modern": 7, "legacy": 9}
        one = agent.scan("kimi", environment=environment, override=str(current))
        assert one == [row for row in rows if row["conversationID"] == "modern"]

        locations = [home / ".gemini" / "antigravity-insiders",
                     home / ".t3" / "userdata" / "providers" / "antigravity" / "profile" / "antigravity-acp"]
        for loc, conversation in zip(locations, ("insiders", "t3")):
            logs = loc / "brain" / conversation / ".system_generated" / "logs"
            logs.mkdir(parents=True)
            (logs / "transcript.jsonl").write_text('{"type":"PLANNER_RESPONSE","step_index":2,"input_tokens":4,"output_tokens":1}\n', encoding="utf-8")
        rows = agent.scan("antigravity", status=status, environment=environment)
        assert status["antigravity"]["files"] == 2 and status["antigravity"]["failures"] == 0
        assert {row["conversationID"]: row["tokens"]["total"] for row in rows} == {"insiders": 5, "t3": 5}


def check_update_manifest(cli):
    signature = bytes(range(64))
    encoded = base64.b64encode(signature).decode()
    def resolve(name, manifest=None, *, sidecar=False, wrong_digest=False):
        payloads = {name: b"fixture archive"}
        if manifest is not None:
            payloads["update.json"] = json.dumps(manifest).encode()
        if sidecar:
            payloads[name + ".sig"] = (encoded + "\n").encode()
        assets = [{"name": key, "state": "uploaded", "size": len(value),
                   "digest": "sha256:" + ("0" * 64 if key == "update.json" and wrong_digest
                                           else sha256(value).hexdigest())} for key, value in payloads.items()]
        def fetch(url, maximum, strict):
            assert url.startswith(cli.GITHUB + "/releases/download/v2.0.0/") and strict
            data = payloads[url.rsplit("/", 1)[1]]
            assert len(data) <= maximum
            return data
        with mock.patch.object(cli, "download", side_effect=fetch):
            return cli.portable_release_package({"version": "2.0.0", "assets": assets})

    name = cli.SERVER_ASSET
    manifest = {"version": "2.0.0", "signatures": {name: encoded}}
    assert resolve(name, manifest) == (name, signature)
    assert resolve(cli.LEGACY_SERVER_ASSET, {"version": "2.0.0"}, sidecar=True) == (cli.LEGACY_SERVER_ASSET, signature)
    assert resolve(name, sidecar=True) == (name, signature)
    for invalid, wrong_digest in ((manifest, True), ({**manifest, "version": "1.0.0"}, False),
                                  ({**manifest, "signatures": {name: "invalid"}}, False)):
        try:
            resolve(name, invalid, sidecar=True, wrong_digest=wrong_digest)
        except ValueError:
            pass
        else:
            raise AssertionError("Accepted an invalid release manifest")


def check_openai_context_prices(prices, store):
    page = """### Standard pricing data

| Model | Short context input | Short context output | Short context cached input | Short context 30m write | Short context 12h write | Long context input | Long context output | Long context cached input | Long context 30m write | Long context 12h write |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| gpt-6.2-sol | $2 | $10 | $0.10 | $2.50 | $5 | $4 | $15 | $0.20 | $5 | $10 |
| gpt-5.4 (<272K context length) | $2.50 | $15 | $0.25 | - | - | $5 | $22.50 | $0.50 | - | - |

| Model | Input | Output | Cached input |
| --- | --- | --- | --- |
| gpt-5.4-mini | $0.75 | $4.50 | $0.075 |

### Batch pricing data

| Model | Input | Output | Cached input |
| --- | --- | --- | --- |
| gpt-6.2-sol | $1 | $5 | $0.05 |

Short context: ≤272K input tokens. Long context: >272K input tokens.

Specialized models

### Grouped Pricing Table data

| Category | Model | Input | Output | Cached input | 30m write | 12h write |
| --- | --- | --- | --- | --- | --- | --- |
| Healthcare | gpt-6.2-astra-healthcare (short context) | $8 | $40 | $0.40 | $10 | $20 |
| Healthcare | gpt-6.2-astra-healthcare (long context) | $16 | $60 | $0.80 | $20 | $40 |
"""
    amounts = prices.parse_price_tables(page, "openai")
    assert {(r["model"], r["minimumInput"], r["input"]) for r in amounts} == {
        ("gpt-6.2-sol", 0, 2), ("gpt-6.2-sol", 272001, 4),
        ("gpt-5.4", 0, 2.5), ("gpt-5.4", 272001, 5),
        ("gpt-5.4-mini", 0, 0.75),
        ("gpt-6.2-astra-healthcare", 0, 8), ("gpt-6.2-astra-healthcare", 272001, 16),
    }
    index = prices.PriceIndex({"sources": [{"id": "openai", "rates": amounts}]})
    tokens = {"input": 272000, "output": 300, "cachedInput": 100000, "cacheWrite": 5000}
    row = {"provider": "codex", "model": "gpt-6.2-sol", "cacheWriteLong": 1000, "tokens": tokens}
    assert index.price(row) == Decimal("0.362")
    assert index.price({**row, "tokens": {**tokens, "input": 272001}}) == Decimal("0.722504")

    source = next(source for source in prices.PRICE_SOURCES if source["id"] == "openai")
    fallback = """<table><tr><th>Model</th><th>Input</th><th>Output</th><th>Cached input</th></tr>
<tr><td>gpt-6.2-sol</td><td>$2</td><td>$10</td><td>$0.10</td></tr></table>"""

    def response(body):
        reply = mock.MagicMock()
        reply.__enter__.return_value = reply
        reply.url = source["url"]
        reply.read.return_value = body.encode()
        return reply

    with mock.patch.object(prices, "rust_executable", return_value=None), mock.patch.object(prices, "PRICE_SOURCES", [source]), mock.patch.object(
            prices.request, "urlopen", side_effect=[response(page), OSError(), response(fallback)]) as fetch:
        full, = prices.refresh_prices(store, prices.REFERENCE)["sources"]
        cached, = prices.refresh_prices(store, prices.REFERENCE)["sources"]
    assert [call.args[0].full_url for call in fetch.call_args_list] == [
        source["url"] + ".md", source["url"] + ".md", source["url"]]
    assert full["rates"] == amounts
    assert cached["rates"] == amounts and cached["fetchedAt"] == full["fetchedAt"]


def check_live_polling(root, target):
    # Legacy wire-format fixtures live in the checkout. The installed app is Rust only.
    sys.path.insert(0, str(ROOT / "Tests/reference"))
    try:
        import token_usage as cli
    finally:
        sys.path.pop(0)
    check_update_manifest(cli)

    # Compare standard tier and discounted prices from two formats that also list alternate rates.
    prices = cli.accounts
    check_openai_context_prices(prices, cli.Store(root / "pricing-context"))
    page = """## LLM
| **MiniMax-Example** | $3 | $8 | $1 |
> [tab] Standard
> | **MiniMax-Example** > 512k input tokens | ~~$6~~ $5 | ~~$14~~ $10 | $2 |
> [tab] Priority
> | **MiniMax-Example** | $100 | $200 | $50 |
## Image
| **MiniMax-Image** | $3 | $4 | $5 |
"""
    amounts = prices.parse_price_tables(page, "minimax")
    assert [(r["model"], r["minimumInput"], r["input"]) for r in amounts] == [
        ("minimax-example", 0, 3), ("minimax-example", 512001, 5)]
    html = "<table><tr><th>Name</th><th>Input</th><th>Cache Read</th><th>Output</th></tr>" \
           "<tr><td>Composer 9</td><td>$ 2</td><td>$ 1</td><td>$ 3</td></tr></table>"
    assert prices.parse_price_tables(html, "cursor")[0]["cacheRead"] == 1
    check_session_lineage(cli.agent, root)
    check_conversation_labels(cli.agent, root)
    check_native_source_paths(cli.agent, root)

    plan = cli.accounts.parse_kimi({"usages": {"limit_5h": {"used_ratio": 0.12},
                                             "limit_month_total": {"used_ratio": 0.5},
                                             "limit_month_code": {"used_ratio": 0.2}}})
    assert [row["name"] for row in plan[0]] == ["Five-hour limit", "Monthly membership credits"]
    assert [row["usedPercent"] for row in plan[0]] == [12, 50]
    assert plan[1:] == ("Kimi Membership", None)
    units, _, _ = cli.accounts.parse_kimi({"limits": [{"window": {"duration": 5, "timeUnit": "HOUR"},
        "detail": {"limit": 400, "remaining": 250, "unit": "requests"}}]})
    assert units[0]["remainingAmount"] == 250 and units[0]["limitAmount"] == 400 and units[0]["unit"] == "requests"
    ratio_only, _, _ = cli.accounts.parse_kimi({"limits": [{"window": {"duration": 5, "timeUnit": "HOUR"},
        "detail": {"limit": 100, "remaining": 80}}]})
    assert ratio_only[0]["usedPercent"] == 20 and "remainingAmount" not in ratio_only[0]
    with mock.patch.object(cli.accounts, "get_json", return_value={"data": {"limits": [{
        "type": "TOKENS_LIMIT", "unit": 3, "number": 5, "usage": 1000, "remaining": 750, "usageUnit": "credits"}]}}):
        usage, _ = cli.accounts.zcode({"ZAI_CODING_PLAN_API_KEY": "fixture"})
        assert usage[0]["usedPercent"] == 25 and usage[0]["remainingAmount"] == 750 and usage[0]["unit"] == "credits"
    with mock.patch.object(cli.accounts, "get_json", return_value={"model_remains": [{"model_name": "general",
        "current_interval_usage_count": 200, "current_interval_total_count": 400,
        "current_weekly_remaining_percent": 42, "current_weekly_usage_count": 0, "current_weekly_total_count": 0}]}):
        usage, _ = cli.accounts.minimax({"MINIMAX_API_KEY": "fixture"})
        assert usage[0]["remainingAmount"] == 200 and usage[0]["limitAmount"] == 400 and usage[0]["unit"] == "requests"
        assert usage[1]["usedPercent"] == 58 and "remainingAmount" not in usage[1]
    with mock.patch.object(cli.accounts, "get_json", return_value={"individualUsage": {
        "plan": {"used": 10, "limit": 100, "totalPercentUsed": 50, "unit": "credits"},
        "onDemand": {"enabled": True, "used": 20, "limit": 100, "unit": "USD"}}}):
        usage, _ = cli.accounts.cursor({"CURSOR_USAGE_COOKIE": "WorkosCursorSessionToken=fixture"})
        assert usage[0]["usedPercent"] == 50 and "remainingAmount" not in usage[0]
        assert usage[1]["remainingAmount"] == 80 and usage[1]["unit"] == "USD"
    with mock.patch.object(cli.accounts, "get_json", return_value={"five_hour": {"utilization": 18}}) as request:
        user_home = "USERPROFILE" if os.name == "nt" else "HOME"
        gateway = {user_home: str(root), "ANTHROPIC_BASE_URL": "https://gateway.invalid", "ANTHROPIC_AUTH_TOKEN": "fixture"}
        assert cli.accounts.claude(gateway, root)[2] == cli.accounts.CLAUDE_GATEWAY_MESSAGE
        request.assert_not_called()
        first_party = cli.accounts.claude({**gateway, "CLAUDE_CODE_OAUTH_TOKEN": "sk-ant-oat-fixture"}, root)
        assert first_party[0][0]["usedPercent"] == 18
        assert request.call_args.args[0] == "https://api.anthropic.com/api/oauth/usage"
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

    def quota(store, secrets, refresh=False):
        assert refresh
        observed.append("quota")
        return [{"id": "default", "isSelected": True, "status": {"provider": "codex", "windows": []}}]

    def intervals(usage, quota):
        store.mutate("settings.json", {}, lambda config: config.update(polling={
            "codex": {"usageSeconds": usage, "quotaSeconds": quota},
        }))

    with mock.patch.object(cli.agent, "scan", side_effect=scan), \
            mock.patch.object(cli.portable_profiles, "codex_quota_rows", side_effect=quota), \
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

    quota_store = cli.Store(root / "scoped-quota-state")
    quota_collector = cli.Collector(quota_store)
    profile = {"id": "profile-1", "provider": "codex", "name": "Separate account", "loginMethod": "native"}
    quota_store.mutate("accounts.json", {}, lambda state: state.update(profiles=[profile], active={}))
    polled = []
    fail_named = False

    def isolated_quota(store, secrets, profile, base, executable):
        identity = profile["id"] if profile else None
        polled.append(identity)
        status = {"provider": "codex", "windows": [{"name": "Weekly limit", "usedPercent": 20 if identity else 80}]}
        if fail_named and identity:
            status.update(windows=[], message="The selected account configuration is unavailable.")
        return {"profileID": identity, "status": status}, None

    with mock.patch.object(cli.portable_profiles, "_codex_read", side_effect=isolated_quota), \
            mock.patch.object(cli.time, "monotonic", return_value=1_000) as clock:
        default = quota_collector.tick("codex", mode="quota")
        assert cli.account_rows(default, "codex", quota_store)[0]["windows"][0]["usedPercent"] == 80
        cli.portable_profiles.select(quota_store, "codex", profile["id"])
        assert cli.account_rows(default, "codex", quota_store)[0]["windows"] == []
        clock.return_value += 1
        named = quota_collector.tick("codex", mode="quota")
        assert cli.account_rows(named, "codex", quota_store)[0]["windows"][0]["usedPercent"] == 20
        assert named["accountSelection"] == {"codex": profile["id"]}
        assert polled.count(None) == 2 and polled.count(profile["id"]) == 2
        fail_named = True
        failed = quota_collector.tick("codex", mode="quota", force=True)
        assert cli.account_rows(failed, "codex", quota_store)[0]["message"] == "The selected account configuration is unavailable."
        assert polled.count(None) == 3 and polled.count(profile["id"]) == 3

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
        env["CURSOR_USER_DATA_DIR"] = str(root / "isolated-cursor")
        env.pop("CURSOR_USAGE_COOKIE", None)
        cargo_name = "cargo.exe" if os.name == "nt" else "cargo"
        cargo = os.environ.get("CARGO") or shutil.which(cargo_name) or str(Path.home() / ".cargo/bin" / cargo_name)
        manifest = str(ROOT / "terminal/Cargo.toml")
        rust_binary = os.environ.get("TOKEN_USAGE_RUST_BINARY")
        if not rust_binary:
            messages = invoke([cargo, "build", "--locked", "--manifest-path", manifest, "--bin", "token-usage",
                               "--message-format=json"])
            rust_binary = next(row["executable"] for row in map(json.loads, messages.splitlines())
                               if row.get("executable") and row["target"]["name"] == "token-usage")
        platform_id = {"Darwin": "macos", "Linux": "linux", "Windows": "windows"}[platform.system()]
        arch = "x64" if architecture in ("amd64", "x86_64") else "arm64"
        archive = root / "Terminal.zip"
        profile = ["--release"] if Path(rust_binary).parent.name == "release" else []
        invoke([cargo, "run", "--quiet", "--locked", *profile, "--manifest-path", manifest,
                "--example", "package-terminal", "--", "--output", str(archive),
                "--binary", f"{platform_id}-{arch}={Path(rust_binary).resolve()}"])
        with zipfile.ZipFile(archive) as bundle:
            assert not any(name.endswith((".py", ".pyc")) for name in bundle.namelist())
            bundle.extractall(root / "package")
        installer = root / "package/All-Token-Usage-server"
        if os.name == "nt":
            invoke(["pwsh", "-NoProfile", "-File", str(installer / "install.ps1"), str(target)], env)
            launcher = [str(target / "token-usage.exe")]
        else:
            invoke(["sh", str(installer / "install.sh"), str(target)], env)
            launcher = [str(target / "token-usage")]
        env["TOKEN_USAGE_FRONTEND"] = launcher[0]
        env["CFFIXED_USER_HOME"] = str(root)
        installed_agent = target / ("token-usage-agent.cmd" if os.name == "nt" else "token-usage-agent")
        assert invoke([str(installed_agent), "protocol"], env).strip() == "ATU-WORKER-1"
        assert "inventory" in invoke([str(installed_agent), "--help"], env)
        with mock.patch.dict(os.environ, env, clear=True):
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
        defaults = json.loads(terminal("settings", "--json"))
        interval = defaults["defaultPollingSeconds"]
        assert interval in {900, 1800, 2700}
        assert defaults["defaultLiveSpeedSeconds"] == {900: 15, 1800: 30, 2700: 60}[interval]
        minutes = interval // 60
        assert f"Codex · Usage {minutes} min · Quota {minutes} min" in terminal("settings")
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
        assert settings["polling"]["devin"]["usageSeconds"] == 195
        terminal("settings", "polling", "ALL", "BOTH", "DEFAULT")
        settings = json.loads(terminal("settings", "--json"))
        assert settings["polling"]["codex"] == {"usageSeconds": interval, "quotaSeconds": interval}
        assert settings["polling"]["devin"] == {"usageSeconds": interval, "quotaSeconds": interval}
        saved = json.loads(settings_file.read_bytes())
        assert "defaultPollingSeconds" not in saved and "defaultLiveSpeedSeconds" not in saved
        terminal("settings", "polling", "codex", "quota", "4.5")
        terminal("settings", "provider-order", "cursor,codex")
        terminal("settings", "menu-providers", "codex,cursor")
        terminal("settings", "menu-quota", "off")
        assert json.loads(terminal("settings", "--json"))["menuBarOptions"]["showPlanQuota"] is False
        terminal("settings", "menu-quota", "on")
        settings = json.loads(terminal("settings", "--json"))
        assert settings["polling"]["codex"]["quotaSeconds"] == 270
        assert settings["providerOrder"] == ["cursor", "codex"]
        assert settings["menuBarOptions"]["visibleProviders"] == ["codex", "cursor"]
        assert settings["menuBarOptions"]["quotaWindowPreference"] == "fiveHour"
        terminal("settings", "quota-window", "other")
        assert json.loads(terminal("settings", "--json"))["menuBarOptions"]["quotaWindowPreference"] == "other"
        assert "fiveHour" in terminal("help", "settings", "quota-window")
        terminal("settings", "quota-window", "fiveHour")
        terminal("settings", "menu-token-host", "remote:local")
        assert json.loads(terminal("settings", "--json"))["menuBarOptions"]["tokenHost"] == "remote:local"
        terminal("settings", "menu-token-host", "local")
        assert json.loads(terminal("settings", "--json"))["menuBarOptions"]["tokenHost"] == "local"
        terminal("settings", "menu-token-host", "all")
        assert "tokenHost" not in json.loads(terminal("settings", "--json"))["menuBarOptions"]
        terminal("settings", "theme", "glass")
        terminal("settings", "surface", "widgets", "standard")
        settings = json.loads(terminal("settings", "--json"))
        assert settings["theme"] == "glass" and settings["surfaceAppearance"] == {"widgets": "standard"}
        terminal("settings", "surface", "widgets", "theme")
        assert not json.loads(terminal("settings", "--json")).get("surfaceAppearance")
        terminal("settings", "surface-theme", "menu", "light")
        terminal("settings", "surface-theme", "widgets", "dark")
        terminal("settings", "theme", "system")
        terminal("settings", "surface", "menu", "standard")
        terminal("settings", "activity-calendar", "8")
        settings = json.loads(terminal("settings", "--json"))
        assert [settings[key] for key in ("theme", "menuTheme", "widgetTheme")] == ["system", "light", "dark"]
        assert settings["surfaceAppearance"] == {
            "app": "glass", "menu": "standard", "sidebar": "glass", "widgets": "glass",
        }
        terminal("settings", "surface", "sidebar", "clearGlass")
        assert json.loads(terminal("settings", "--json"))["surfaceAppearance"]["sidebar"] == "clearGlass"
        assert settings["calendarMonths"] == 8
        assert settings["menuCalendarMonths"] == 5
        terminal("settings", "menu-activity-calendar", "3")
        terminal("settings", "menu-status-providers", "codex,antigravity")
        settings = json.loads(terminal("settings", "--json"))
        assert settings["calendarMonths"] == 8 and settings["menuCalendarMonths"] == 3
        assert settings["menuBarOptions"]["statusQuotaProviders"] == ["codex", "antigravity"]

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
        extra = [dict(exported[0], conversationID="empty", eventID="zero", tokens={"input": 0}),
                 dict(exported[0], conversationID="empty-worker", parentConversationID="active-root",
                      eventID="zero-child", tokens={"output": 0}),
                 dict(exported[0], conversationID="measured-worker", parentConversationID="active-root",
                      model="z-measured", eventID="positive", tokens={"output": 3})]
        fixture.write_text(json.dumps(extra), encoding="utf-8")
        terminal("import", str(fixture))
        families = json.loads(terminal("sessions", "--cached", "--json"))["rows"]
        assert {row["conversationID"] for row in families} == {"conversation", "active-root"}
        assert next(row for row in families if row["conversationID"] == "active-root")["members"] == ["measured-worker"]
        for direction in ["--ascending", "--descending"]:
            ranked = json.loads(terminal("models", "--cached", "--json", "--sort", "cacheHitRate", direction))["rows"]
            assert [row["name"] for row in ranked] == ["gpt-6.2-sol", "z-measured"]

        model_text = terminal("models", "--cached")
        model_json = json.loads(terminal("models", "--cached", "--json"))
        terminal("settings", "model-columns", "output,events,recent")
        customized = terminal("models", "--cached")
        assert all(field in customized for field in ("Output", "Requests", "Last used"))
        assert all(field not in customized for field in ("Input", "Cache hit", "gpt-6.2-sol", "z-measured"))
        assert json.loads(terminal("models", "--cached", "--json")) == model_json
        terminal("settings", "model-columns", "default")
        assert terminal("models", "--cached") == model_text

        overview = json.loads(terminal("overview", "--cached", "--json"))
        saved_export = json.loads(terminal("export", "-", "--cached"))
        observations = settings_file.with_name("observations.json")
        original_observations = observations.read_bytes() if observations.exists() else None
        reading = {"provider": "codex", "files": 1, "events": 1, "failures": 0}
        observations.write_text(json.dumps({"sources": {"codex": reading}, "accounts": {"codex": {
            "provider": "codex", "windows": [{"name": "Weekly limit", "usedPercent": 31}], "checkedAt": 100,
        }}}), encoding="utf-8")
        terminal("sources", "remove", "codex")
        hidden = json.loads(terminal("overview", "--cached", "--json"))
        assert hidden["rows"] == hidden["planQuota"] == [] and hidden["summary"]["total"]["sum"] == 0
        checked = json.loads(terminal("refresh", "--provider", "codex", "--json"))
        assert checked["sources"] == checked["accounts"] == checked["rows"] == []
        assert json.loads(terminal("export", "-", "--cached")) == saved_export
        assert json.loads(terminal("models", "--cached", "--json")) == model_json
        assert not json.loads(terminal("sources", "--cached", "--json"))["sources"]
        assert any(row["provider"] == "codex" for row in json.loads(terminal("sources", "--all", "--cached", "--json"))["sources"])
        terminal("sources", "restore", "codex")
        if original_observations is None:
            observations.unlink()
        else:
            observations.write_bytes(original_observations)
        assert json.loads(terminal("overview", "--cached", "--json")) == overview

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
        assert set(refreshed) == {"summary", "rows", "planQuota", "sources", "accounts", "remote"}
        assert refreshed["planQuota"] == []
        assert refreshed["summary"]["total"]["sum"] == 19
        assert len(refreshed["sources"]) == 1 and refreshed["sources"][0]["provider"] == "cursor"
        assert len(refreshed["accounts"]) == 1 and refreshed["accounts"][0]["provider"] == "cursor"
        assert refreshed["accounts"][0]["checkedAt"] is not None
        assert refreshed["remote"] == {} and not (root / "state" / "prices.json").exists()
        conversations = json.loads(terminal("sessions", "--provider", "cursor", "--json"))
        by_id = {row["conversationID"]: row for row in conversations["rows"]}
        assert set(by_id) == {"measured-ide"}
        assert by_id["measured-ide"]["source"] == "ide" and by_id["measured-ide"]["usage"]["total"]["sum"] == 19
        assert conversations["summary"]["total"]["sum"] == 19
        assert json.loads(terminal("sessions", "--provider", "cursor", "--cached", "--json")) == conversations

        observations = root / "state" / "observations.json"
        current = json.loads(observations.read_bytes())
        env["CURSOR_USAGE_COOKIE"] = "WorkosCursorSessionToken=isolated-fixture-session"
        current["cursorAccountCredential"] = sha256(b"cursor-account-usage\0" + env["CURSOR_USAGE_COOKIE"].encode()).hexdigest()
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
        assert terminal("import", str(dashboard_csv), "--provider", "Grok Build").startswith("1 Grok Build account")
        imported = json.loads(terminal("cursor-usage", "--imported", "--json"))["report"]
        assert imported["importedFromCSV"] is True and imported["buckets"][0]["tokens"]["total"] == 17
        assert json.loads(terminal("cursor-usage", "--cached", "--json"))["report"] == dashboard
        env.pop("CURSOR_USAGE_COOKIE")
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

        child = dict(exported[0], provider="cursor", conversationID="metadata-child", eventID="child-counters",
                     source="ide", model="child-model", tokens={"input": 2, "output": 1})
        fixture.write_text(json.dumps([child]), encoding="utf-8")
        terminal("import", str(fixture))
        scoped = json.loads(terminal("sessions", "--session", "metadata-only", "--model", "child-model", "--cached", "--json"))["rows"]
        assert [(row["name"], row["conversationID"], row["members"]) for row in scoped] == [
            (indexed["metadata-only"]["title"], "metadata-only", ["metadata-child"])]
        selected = json.loads(terminal("export", "-", "--session", "metadata-only", "--cached"))
        assert [row["conversationID"] for row in selected] == ["metadata-child"]

    print(f"Portable Terminal checks passed on {platform.system()} {architecture}.")


if __name__ == "__main__":
    run()
