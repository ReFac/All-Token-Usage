"""Read-only fixture coverage for the extended SQLite and export adapters."""

from contextlib import closing
import datetime as dt
import io
import json
import os
from pathlib import Path, PureWindowsPath
import sqlite3
import subprocess
import sys
import tempfile
from unittest.mock import patch
from urllib.parse import unquote


sys.path.insert(0, str(Path(__file__).resolve().parent / "reference"))
import extended_sqlite as usage


def run(binary=None):
    def native(name, home, path=None, env=None, private=None, **options):
        request = {"home": str(home), "platform": usage.sys.platform, "environment": env or {},
                   "sources": [{"id": name, "path": str(path) if path else None, **options}]}
        run = subprocess.run([binary, "__scan-sqlite"], input=json.dumps(request), text=True,
                             stdout=subprocess.PIPE, check=True, timeout=30, env={
                                 **{k: v for k, v in os.environ.items() if k not in usage.TRAE_PROCESS_ENVIRONMENT},
                                 **(private or {}),
                             })
        return json.loads(run.stdout)[name]

    stamp = 1_795_867_000_000
    with tempfile.TemporaryDirectory(prefix="usage-adapters-") as folder:
        home = Path(folder)

        def database(label, ddl):
            path = home / label
            path.parent.mkdir(parents=True, exist_ok=True)
            with closing(sqlite3.connect(path)) as db:
                db.executescript(ddl)
            return path

        def canonical(provider, path):
            assert usage.detect(provider, home, {}, override=path)
            rows, files, failures, _ = usage.scan(provider, home, {}, override=path)
            assert files and not failures, (provider, files, failures)
            assert all(row["provider"] == provider for row in rows)
            assert all("timestamp" in row for row in rows), provider
            if binary:
                actual = native(provider, home, path)
                assert actual["detected"] and actual["files"] == files and actual["failures"] == 0, (provider, actual)
                assert actual["records"] == rows, (provider, actual["records"], rows)
            return rows

        uri = usage._sqlite_uri(PureWindowsPath("//wsl$/Ubuntu/home/test/My Data.db"))
        assert "%20" in uri and unquote(uri) == "file:////wsl$/Ubuntu/home/test/My Data.db?mode=ro"
        assert usage._wsl_home({"TOKEN_USAGE_WSL_DISTRO": "../fixture", "TOKEN_USAGE_WSL_USER": "demo"}) is None
        wsl = home / "wsl-fixture"
        database("wsl-fixture/.hermes/state.db", f"""
            CREATE TABLE sessions(id, model, started_at, input_tokens, output_tokens);
            INSERT INTO sessions VALUES ('wsl-session', 'demo', {stamp}, 11, 3);
        """)
        with patch.object(usage.sys, "platform", "win32"):
            assert not usage.detect("hermes", home, {})
            wsl_env = {"TOKEN_USAGE_WSL_HOME": str(wsl)}
            assert usage.detect("hermes", home, wsl_env)
            rows, files, failures, _ = usage.scan("hermes", home, wsl_env)
            assert len(rows) == files == 1 and not failures and rows[0]["conversationID"] == "wsl-session"

            if binary:
                reading = native("hermes", home, env=wsl_env)
                assert reading["files"] == 1 and reading["records"] == rows

        hermes = database("hermes.db", f"""
            CREATE TABLE sessions(id, model, started_at, input_tokens, output_tokens, cache_read_tokens, reasoning_tokens);
            INSERT INTO sessions VALUES ('session', 'demo', {stamp}, 40, 20, 20, 5);
        """)
        row, = canonical("hermes", hermes)
        assert row["tokens"] == {"input": 60, "output": 20, "cachedInput": 20, "reasoning": 5}

        squilla = database("squilla.db", f"""
            CREATE TABLE usage_events(event_id, session_id, completed_at_ms, status, model);
            CREATE TABLE usage_event_items(event_id, ordinal, model, input_tokens, output_tokens,
                                           cache_read_tokens, cache_write_tokens, reasoning_tokens, total_tokens);
            INSERT INTO usage_events VALUES ('request', 'session', {stamp}, 'finalized', 'parent'),
                                             ('in-flight', 'session', {stamp}, 'pending', 'parent');
            INSERT INTO usage_event_items VALUES ('request', 0, 'router', 100, 20, 30, 10, 4, 120),
                                                  ('request', 1, NULL, 10, 5, 0, 0, 0, 15),
                                                  ('in-flight', 0, NULL, 1000, 0, 0, 0, 0, 1000);
        """)
        rows = canonical("opensquilla", squilla)
        assert {(row["eventID"], row["model"], row["tokens"]["total"]) for row in rows} == {
            ("request:0", "router", 120), ("request:1", "parent", 15),
        }

        app = database("copilot-fixture/session-store.db", f"""
            CREATE TABLE assistant_usage_events(id, session_id, model, input_tokens, output_tokens,
                                                cache_read_tokens, created_at);
            INSERT INTO assistant_usage_events VALUES (1, 'session', 'gpt-demo', 100, 20, 75, {stamp});
            CREATE TABLE sessions(id, session_type, model, total_input_tokens, total_output_tokens, total_cached_tokens, created_at);
            INSERT INTO sessions VALUES ('session', 'app', 'aggregate', 100, 20, 75, {stamp}),
                                        ('old', 'app', 'last-model', 30, 15, 5, {stamp}),
                                        ('otel-only', 'cli', 'old', 40, 60, 0, {stamp});
        """)
        rows = canonical("copilot", app)
        assert {(row["conversationID"], row["tokens"]["input"]) for row in rows} == {("session", 100), ("old", 30)}
        assert next(row for row in rows if row["conversationID"] == "old").get("model") is None

        otel = home / "chat.jsonl"
        otel.write_text(json.dumps({
            "type": "span", "spanId": "req-id", "endTime": [stamp // 1000, 42_000],
            "attributes": {"gen_ai.operation.name": "chat", "gen_ai.conversation.id": "agent-session",
                "gen_ai.response.model": "gpt-demo", "gen_ai.usage.input_tokens": 50,
                "gen_ai.usage.output_tokens": 15, "gen_ai.usage.cache_read.input_tokens": 20,
                "gen_ai.usage.cache_write.input_tokens": 5, "gen_ai.usage.reasoning.output_tokens": 3},
        }) + "\n", encoding="utf-8")
        row, = canonical("copilot-chat", otel)
        assert row["conversationID"] == "agent-session" and row["tokens"] == {
            "input": 50, "output": 15, "cachedInput": 20, "cacheWrite": 5, "reasoning": 3,
        }

        forks = database("forks.db", f"""
            CREATE TABLE session(id, title, directory);
            CREATE TABLE message(id, session_id, time_created, data);
            INSERT INTO session VALUES ('session','Task','/project');
            INSERT INTO message VALUES ('native', 'session', {stamp},
              '{{"role":"assistant","modelID":"mimo-model","providerID":"xiaomi","tokens":{{"input":4,"output":6,"cache":{{"read":5}}}}}}'),
              ('mirrored', 'session', {stamp},
              '{{"role":"assistant","modelID":"claude-sonnet","providerID":"anthropic","tokens":{{"input":40,"output":60}}}}');
        """)
        for fork in ("kilo-cli", "dumate", "mimo"):
            rows = canonical(fork, forks)
            assert len(rows) == (1 if fork == "mimo" else 2)
            assert next(row for row in rows if row["eventID"] == "native")["tokens"]["input"] == 9

        qoder = database("qoder.db", f"""
            CREATE TABLE chat_message(id, session_id, role, token_info, model_info, gmt_create);
            INSERT INTO chat_message VALUES ('a', 'session', 'assistant',
              '{{"prompt_tokens":90,"cached_tokens":80,"completion_tokens":15}}', '{{"model_key":"moderate"}}', {stamp});
        """)
        for provider in ("qoder", "qoder-cn"):
            row, = canonical(provider, qoder)
            assert row["tokens"] == {"input": 90, "output": 15, "cachedInput": 80}

        log = home / "qoder-quota.log"
        now = dt.datetime.now(dt.timezone.utc) - dt.timedelta(seconds=30)
        payload = {"qoderUsage": {"userType": "Pro", "expiresAt": "9999-12-31T00:00:00Z",
                   "userQuota": {"used": 22, "total": 50, "remaining": 28, "unit": "credits"},
                   "addOnQuota": {"used": 1, "total": 20, "remaining": 19}}, "sessionToken": "suppressed-fixture"}
        log.write_text(f"[{now.isoformat()}] usage {json.dumps(payload)}\n", encoding="utf-8")
        quota = usage.qoder_quota("qoder", home, {}, override=log)
        assert quota == {"provider": "qoder", "planName": "Pro", "checkedAt": (now - usage.QODER_CLOCK).total_seconds(),
                         "windows": [
                             {"name": "Plan credits", "usedPercent": 44, "limitAmount": 50, "remainingAmount": 28, "unit": "credits"},
                             {"name": "Add-on credits", "usedPercent": 5, "limitAmount": 20, "remainingAmount": 19, "unit": "credits"},
                         ]}
        if binary:
            assert native("qoder", home, log, read=False, quota=True)["quota"] == quota
        before = now - dt.timedelta(days=14)
        log.write_text(f"[{before.isoformat()}] usage {json.dumps(payload)}\n", encoding="utf-8")
        assert usage.qoder_quota("qoder-cn", home, {}, override=log) is None

        goose = database("goose.db", f"""
            CREATE TABLE sessions(id, model_config_json, created_at, input_tokens, output_tokens,
                                  accumulated_input_tokens, accumulated_output_tokens);
            INSERT INTO sessions VALUES ('session', '{{"model_name":"demo"}}', {stamp}, 20, 4, 120, 36);
        """)
        row, = canonical("goose", goose)
        assert row["tokens"] == {"input": 120, "output": 36}

        zed = database("zed.db", f"""
            CREATE TABLE threads(id, data, data_type, created_at);
            INSERT INTO threads VALUES ('thread','{{"model":{{"model":"gpt-demo","provider":"openai"}},
                "request_token_usage":{{"req":{{"input_tokens":20,"output_tokens":7,"cache_read_input_tokens":8}}}},
                "cumulative_token_usage":{{"input_tokens":900,"output_tokens":1}}}}','json',{stamp});
        """)
        row, = canonical("zed", zed)
        assert row["eventID"] == "request:req" and row["tokens"]["input"] == 28

        unsloth = database("unsloth.db", f"""
            CREATE TABLE chat_messages(id,thread_id,role,metadata_json,created_at);
            INSERT INTO chat_messages VALUES ('event','thread','assistant',
              '{{"contextUsage":{{"promptTokens":18,"completionTokens":21,"cachedTokens":7,"totalTokens":39}},
                 "responseDetails":{{"responseModelId":"routed","providerType":"local"}}}}', {stamp});
            CREATE TABLE api_usage_events(id,model,prompt_tokens,completion_tokens,total_tokens,created_at);
            INSERT INTO api_usage_events VALUES ('no-conversation','unattributed',10,20,30,{stamp});
        """)
        row, = canonical("unsloth", unsloth)
        assert row["model"] == "routed" and row["tokens"]["cachedInput"] == 7

        anything = database("anything.db", f"""
            CREATE TABLE workspace_chats(id, workspaceId, thread_id, createdAt, response);
            INSERT INTO workspace_chats VALUES (1, 2, 'conversation', {stamp},
              '{{"metrics":{{"prompt_tokens":60,"completion_tokens":10,"total_tokens":70,"model":"demo"}},"text":"ignore"}}');
        """)
        row, = canonical("anythingllm", anything)
        assert row["conversationID"] == "thread:conversation" and row["tokens"]["total"] == 70

        devin = database("devin.db", f"""
            CREATE TABLE sessions(id,created_at,working_directory);
            INSERT INTO sessions VALUES ('original', {stamp-9999}, '/work'), ('copied', {stamp}, '/fork');
            CREATE TABLE message_nodes(session_id,chat_message);
            INSERT INTO message_nodes VALUES ('copied','{{"role":"assistant","metadata":{{"request_id":"request",
               "generation_model":"swe-2","started_generation_at":"2026-11-06T12:10:12Z",
               "metrics":{{"input_tokens":5,"output_tokens":2,"cache_read_tokens":20}}}}}}'),
              ('original','{{"role":"assistant","metadata":{{"request_id":"request","generation_model":"swe-2",
               "started_generation_at":"2026-11-06T12:10:12Z",
               "metrics":{{"input_tokens":5,"output_tokens":2,"cache_read_tokens":20}}}}}}');
        """)
        row, = canonical("devin", devin)
        assert row["conversationID"] == "original" and row["tokens"]["input"] == 25

        science = database("science.db", f"""
            CREATE TABLE frames(id,model,created_at,parent_frame_id,input_tokens,output_tokens,cache_read_tokens,
                                aux_input_tokens,aux_output_tokens,aux_cache_read_tokens);
            INSERT INTO frames VALUES ('frame','reported',{stamp}, 'parent',15,5,8,35,3,10);
            INSERT INTO frames VALUES ('demo','reported',{stamp},NULL,NULL,NULL,NULL,NULL,NULL,NULL);
        """)
        rows = canonical("claude-science", science)
        assert [(row["eventID"], row.get("model"), row["tokens"]["input"]) for row in rows] == [
            ("frame", "reported", 15), ("auxiliary", None, 35),
        ]
        assert all(row["parentConversationID"] == "parent" for row in rows)

        code = home / "some-task" / "ui_messages.json"
        code.parent.mkdir()
        code.write_text(json.dumps([{"say": "api_req_started", "ts": stamp,
            "text": json.dumps({"model": "some-model", "tokensIn": 12, "tokensOut": 20, "cacheReads": 35})}]),
            encoding="utf-8")
        for provider in ("kilocode", "roocode"):
            row, = canonical(provider, code)
            assert row["conversationID"] == "some-task" and row["tokens"]["input"] == 47

        kiro = database("kiro.db", f"""
            CREATE TABLE tokens_generated(id, model, provider, tokens_prompt, tokens_generated, timestamp);
            INSERT INTO tokens_generated VALUES (1,'agent','kiro',15,0,{stamp});
        """)
        rows, files, failures, note = usage.scan("kiro", home, {}, override=kiro)
        assert not rows and files == 1 and failures == 0 and note
        cli_kiro = database("data.sqlite3", f"""
            CREATE TABLE conversations_v2 (conversation_id, value);
            INSERT INTO conversations_v2 VALUES ('actual', '{{"user_turn_metadata":{{"requests":[
                {{"request_id":"request","input_token_count":10,"output_token_count":6,"model_id":"served-model",
                 "request_start_timestamp_ms":{stamp}}},
                {{"request_id":"no-count","user_prompt_length":90000,"response_size":60000,"request_start_timestamp_ms":{stamp}}}
            ]}}}}');
        """)
        row, = canonical("kiro", cli_kiro)
        assert row["conversationID"] == "actual" and row["tokens"] == {"input": 10, "output": 6}
        legacy_kiro = home / "00000000-0000-0000-0000-000000000000.json"
        legacy_kiro.write_text(json.dumps({"session_id": "real-session", "session_state": {"conversation_metadata": {
            "user_turn_metadatas": [{"loop_id": {"rand": 0}, "input_token_count": 11, "output_token_count": 5,
                                     "model_id": "auto", "request_start_timestamp_ms": stamp}]}}}), encoding="utf-8")
        row, = canonical("kiro", legacy_kiro)
        assert row["eventID"] == "real-session:0" and row.get("model") is None

        trae = home / "usage.json"
        trae.write_text(json.dumps({"data": {"items": [{"session_id": "session", "model_name": "reported",
            "start_time": stamp // 1000, "usage": {"prompt_tokens": 200, "completion_tokens": 40,
                "cache_read_input_tokens": 80, "total_tokens": 240}, "email": "private-invalid@example.test"}]}}),
            encoding="utf-8")
        for name in ("trae", "trae-cn"):
            row, = canonical(name, trae)
            assert row["tokens"]["total"] == 240 and "private-invalid" not in json.dumps(row)
            assert not usage.scan(name, home, {})[0]
        check_trae_opt_in(home, database, trae, stamp, native if binary else None)
    print("Additional SQLite and authorized-export fixtures passed.")


def check_trae_opt_in(home, database, export, stamp, native=None):
    encrypted = database("Trae/ModularData/ai-agent/database.db", """
        CREATE TABLE chat_turn(id, session_id, turn_id, created_at, updated_at, context);
    """)
    with closing(sqlite3.connect(encrypted)) as db, db:
        for turn, revision, inp, out, extra in (
            ("duplicate", 1, 20, 5, {"cache_read_input_tokens": 4}),
            ("duplicate", 2, 30, 7, {"cache_read_input_tokens": 4}),
            ("whole-turn", 3, 20, 5, {"prompt_tokens_total": 55, "completion_tokens_total": 12,
                                     "cache_read_input_tokens": 4, "reasoning_tokens": 3}),
            ("invalid", 4, 20, 5, {"cache_read_input_tokens": False}),
        ):
            context = {"model_name": "fixture-model", "prompt": "private-fixture-prompt",
                       "token_usage": {"prompt_tokens": inp, "completion_tokens": out, "total_tokens": inp + out, **extra}}
            db.execute("INSERT INTO chat_turn VALUES (?, 'session', ?, ?, ?, ?)",
                       (revision, turn, stamp, stamp + revision, json.dumps(context)))

    raw_key = "0" * 64  # Synthetic SQLCipher testing input.
    cipher = {usage.TRAE_KEY: raw_key, "TOKENTRACKER_TRAE_DB": str(encrypted)}

    def sqlcipher(arguments, *, input, stdout, stderr, env, timeout, check):
        assert "-readonly" in arguments and raw_key not in " ".join(arguments)
        assert set(env).isdisjoint(usage.TRAE_PROCESS_ENVIRONMENT)
        assert raw_key.encode() in input
        with usage._database(encrypted) as connection:
            rows = [dict(row) for row in connection.execute(input.decode().splitlines()[-1])]
        result = json.dumps(rows).encode()
        assert b"private-fixture-prompt" not in result
        return subprocess.CompletedProcess(arguments, 0, stdout=result)

    assert usage.scan("trae", home, {}, override=encrypted)[0] == []
    with patch.object(usage, "_trae_cipher_runtime", return_value="sqlcipher-fixture"), \
            patch.object(usage.subprocess, "run", side_effect=sqlcipher) as launches:
        rows, files, failures, _ = usage.scan("trae", home, cipher)
        assert files == 1 and failures == 0 and launches.call_count == 2
        measured = {row["eventID"]: row["tokens"] for row in rows}
        assert measured == {"turn:duplicate": {"input": 30, "output": 7, "total": 37, "cachedInput": 4},
                            "turn:whole-turn": {"input": 55, "output": 12, "total": 67}}
        assert usage.scan("trae", home, {usage.TRAE_KEY: "invalid"}, override=encrypted)[2] == 1
        assert launches.call_count == 2

    if native:
        assert native("trae", home, encrypted, env=cipher)["files"] == 0
        assert native("trae", home, encrypted, private={usage.TRAE_KEY: "invalid"})["failures"] == 1
    if native and os.name == "posix":
        # Mirror the SQLCipher shell with SQLite over a synthetic database. Exercise the spawned
        # program, its projected rows, private stdin and redacted process environment end to end.
        runtime = home / "bin"
        runtime.mkdir()
        helper = runtime / "sqlcipher"
        helper.write_text(f"""#!{sys.executable}
import os, sqlite3, sys, json
from pathlib import Path
request = sys.stdin.read()
assert all(k not in os.environ for k in {sorted(usage.TRAE_PROCESS_ENVIRONMENT)!r})
assert {raw_key!r} in request and {raw_key!r} not in " ".join(sys.argv)
assert '-readonly' in sys.argv and '-init' in sys.argv
db = sqlite3.connect(Path(sys.argv[-1]).as_uri() + '?mode=ro', uri=True)
db.row_factory = sqlite3.Row
rows = [dict(r) for r in db.execute(request.splitlines()[-1])]
assert 'private-fixture-prompt' not in json.dumps(rows)
print(json.dumps(rows))
""", encoding="utf-8")
        helper.chmod(0o755)
        actual = native("trae", home, encrypted, env={"PATH": str(runtime)}, private={usage.TRAE_KEY: raw_key})
        assert actual["files"] == 1 and actual["failures"] == 0 and actual["detected"], actual
        assert {r["eventID"]: r["tokens"] for r in actual["records"]} == measured

    item = json.loads(export.read_text(encoding="utf-8"))["data"]["items"][0]
    item.update(user_id="fixture-member", client="solo_desktop_work", departments=[{"department_id": "private-fixture-dept-1"}])
    additional = {**item, "departments": [{"department_id": "private-fixture-dept-2"}],
                  "usage": {"prompt_tokens": 8, "completion_tokens": 2, "total_tokens": 10}}
    pages = []

    class EnterpriseConnection:
        def open(self, request, *, timeout):
            assert request.full_url == usage.TRAE_CN_URL and request.get_method() == "POST"
            assert request.headers["Authorization"] == "Bearer scoped-fixture"
            body = json.loads(request.data)
            assert body["user_ids"] == ["fixture-member"] and body["end_time"] - body["start_time"] == 30 * 86400
            pages.append(body["page"])
            items = [item, {**item, "user_id": "other-member"}, {**item, "client": "ide"}]
            if body["page"] == 2:
                items.append(additional)
            return io.BytesIO(json.dumps({"code": 0, "data": {"items": items, "pagination": {"total_pages": 2}}}).encode())

    enterprise = {usage.TRAE_CN_TOKEN: "scoped-fixture", usage.TRAE_CN_MEMBER: "fixture-member"}
    with patch.object(usage.request, "build_opener", return_value=EnterpriseConnection()):
        rows, files, failures, _ = usage.scan("trae-cn", home, enterprise)
        assert pages == [1, 2] and files == failures == 0
        member, = rows
        assert member["source"] == "trae-enterprise-api" and "private-invalid" not in json.dumps(member)
        assert "private-fixture-dept" not in json.dumps(member) and member["tokens"]["total"] == 250
        assert "cachedInput" not in member["tokens"]
        usage.scan("trae-cn", home, enterprise, override=export)
        usage.scan("trae-cn", home, {usage.TRAE_CN_TOKEN: "scoped-fixture"})
        assert pages == [1, 2]


if __name__ == "__main__":
    run(sys.argv[1] if len(sys.argv) > 1 else None)
