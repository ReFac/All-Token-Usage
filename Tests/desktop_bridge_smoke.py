"""Exercise the desktop adapter against an isolated portable store."""

import base64
from contextlib import closing
import datetime as dt
import io
from hashlib import sha256
from decimal import Decimal
import json
import os
from pathlib import Path
import subprocess
import sqlite3
import sys
import tempfile
from unittest import mock

PROJECT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(PROJECT / "Tests/reference"))

import desktop_bridge as desktop
import token_usage as usage


def check_price_index():
    rates = [{"model": "gpt-sample", "input": 2, "output": 6, "cacheRead": 1,
              "cacheWrite": 3, "longCacheWrite": 6},
             {"model": "gpt-sample", "input": 4, "output": 8, "cacheRead": 2,
              "cacheWrite": 6, "longCacheWrite": 12, "minimumInput": 10}]
    prices = desktop.portable_accounts.PriceIndex({"sources": [
        {"id": "openai", "rates": rates},
        {"id": "cursor", "rates": [{"model": "gpt-sample", "input": 1, "output": 1, "cacheRead": 1}]}]})
    row = {"model": "openai/gpt-sample-2026-01-01", "provider": "codex", "cacheWriteLong": 1,
           "tokens": {"input": 20, "output": 2, "cachedInput": 4, "cacheWrite": 3}}
    assert prices.price(row) == Decimal("0.000100")
    assert prices.price({**row, "provider": "cursor"}) == Decimal("0.000022")
    assert prices.price({**row, "reportedCostUSD": 0}) == 0
    assert prices.price({**row, "tokens": {"input": 10, "output": 1}}) is None
    assert prices.price({**row, "model": "unknown"}) is None


def check_antigravity_quota_merge():
    login = "I1202 server_oauth.go:221] applyAuthResult: email=Sample@Example.test, authMethod=consumer, quotaProject="
    identity = desktop.portable_accounts.antigravity_identity(login)
    assert identity == sha256(b"login:sample@example.test").hexdigest()
    assert desktop.portable_accounts.antigravity_identity(login + "\n" + login.replace("consumer", "cloud")) is None
    config = {"hostCLISwitches": {"local/antigravity": {"quotaVisible": False}}}
    assert usage.host_cli_switch(config, "antigravity", None, "usageEnabled")


def check_host_scopes(root):
    store = usage.Store(root / "host-settings")
    settings = {"remoteHosts": [{"destination": "build-a"}, {"destination": "build-b"}],
                "polling": {"codex": {"usageSeconds": 900, "quotaSeconds": 900}}}
    store.mutate("settings.json", {}, lambda state: state.update(settings))
    identity = sha256(b"host-settings:fixture-account").hexdigest()
    quota = {"provider": "codex", "checkedAt": 300, "windows": [{"name": "Weekly limit", "usedPercent": 13}]}
    store.mutate("observations.json", {}, lambda state: state.update(accounts={"codex": quota},
        codexAccounts=[{"hostIdentityKey": identity, "status": quota}]))
    remote_fixtures = {
        "build-a": {"checkedAt": 200, "sources": {"codex": {"detected": True, "events": 4},
                                                "grok": {"detected": True, "files": 1}},
                    "polling": {"codex": {"usageSeconds": 270, "quotaSeconds": 480}},
                    "accounts": [{"provider": "codex", "identityKey": identity, "isSelected": True,
                                  "status": {**quota, "windows": [{"name": "Weekly limit", "usedPercent": 84}]},
                                  "accessToken": "must-not-cross-host"}]},
        "build-b": {"checkedAt": 210, "sources": {"codex": {"detected": True, "events": 8}},
                    "polling": {"codex": {"usageSeconds": None, "quotaSeconds": 1200}},
                    "accounts": [{"provider": "codex", "status": {**quota,
                                  "windows": [{"name": "Weekly limit", "usedPercent": 7}]}}]},
    }
    bridge = desktop.DesktopBridge(store)
    assert next(row for row in bridge.dispatch("snapshot", {"hostViews": True})["hostedAccounts"]
                if row["provider"] == "codex")["origin"] == "local"

    transport = root / "fixture transport"
    transport.mkdir()
    replies = transport / "replies.json"
    replies.write_text(json.dumps(remote_fixtures), encoding="utf-8")
    if os.name != "nt":
        fake = transport / "ssh"
        fake.write_text(f"#!{sys.executable}\n" + """
import json, pathlib, sys
args = sys.argv[1:]
i = args.index("--")
host, command = args[i + 1], args[i + 2:]
if command == ["token-usage-agent", "--help"]:
    sys.exit(0)
if command == ["token-usage-agent", "metadata", "--refresh"]:
    reply = json.loads(pathlib.Path(__file__).with_name("replies.json").read_text()).get(host)
    if reply:
        print(json.dumps(reply))
        sys.exit(0)
sys.exit(1)
""")
        fake.chmod(0o700)

    with mock.patch.dict(os.environ, PATH=str(transport) + os.pathsep + os.environ["PATH"]):
        if os.name != "nt":
            assert bridge.dispatch("hostSettings", {"origin": "all", "refresh": True}) == {
                "build-a": "Connected", "build-b": "Connected"}
        else:
            usage.save_remote_readings(store, {key: (usage.clean_host_settings(value), "Connected")
                                               for key, value in remote_fixtures.items()})
        try:
            bridge.dispatch("hostSettings", {"origin": "remote:missing"})
        except ValueError:
            pass
        else:
            raise AssertionError("Host metadata accepted an unconfigured SSH destination")
        host_preferences = {"settings": "all", "menuPlans": "all"}
        bridge.dispatch("settings", {"patch": {"hostViewOrigins": host_preferences}})
        data = bridge.dispatch("snapshot", {"hostViews": True})
        assert "must-not-cross-host" not in json.dumps(data)
        assert data["hostViews"][1]["reading"]["polling"]["codex"]["usageSeconds"] == 270
        assert data["hostViews"][1]["sources"]["grok"]["detected"]
        codex = [row for row in data["hostedAccounts"] if row["provider"] == "codex"]
        assert [(row["origin"], row["status"]["windows"][0]["usedPercent"]) for row in codex] == [
            ("local", 13), ("remote:build-b", 7)]
        assert codex[0]["availableHosts"] == ["local", "remote:build-a"]
        bridge.dispatch("settings", {"patch": {"quotaAccountHostPreferences": {
            "codex:" + identity: "remote:build-a"}}})
        remote_fixtures.pop("build-a")
        replies.write_text(json.dumps(remote_fixtures), encoding="utf-8")
        if os.name != "nt":
            bridge.dispatch("hostSettings", {"origin": "remote:build-a", "refresh": True})
        else:
            usage.save_remote_readings(store, {"build-a": (None, "Disconnected")})
        bridge = desktop.DesktopBridge(store)
        data = bridge.dispatch("snapshot", {"hostViews": True})
        assert data["settings"]["hostViewOrigins"] == host_preferences
        assert data["menuAccounts"][0]["origin"] == "remote:build-a"
        assert data["menuAccounts"][0]["status"]["windows"][0]["usedPercent"] == 84
        assert data["hostViews"][1]["error"] and data["hostViews"][1]["reading"]
        bridge.dispatch("settings", {"patch": {"hostViewOrigins": {"settings": "remote:build-b"}}})
        assert [row["origin"] for row in bridge.dispatch("snapshot", {"hostViews": True})["hostedAccounts"]] == ["remote:build-b"]
    environment = {**os.environ, "TOKEN_USAGE_DATA_DIR": str(store.root)}
    command = [sys.executable, str(PROJECT / "remote" / "token_usage_agent.py"), "metadata"]
    metadata = json.loads(subprocess.check_output(command, env=environment))
    assert type(metadata["checkedAt"]) is float
    assert metadata["polling"]["codex"]["usageSeconds"] == 900
    assert next(row for row in metadata["accounts"] if row["provider"] == "codex")["identityKey"] == identity


def check_quota_priority(root):
    store = usage.Store(root / "quota-priority")
    bridge = desktop.DesktopBridge(store)
    week = {"name": "Weekly limit", "durationMinutes": 10080, "usedPercent": 91}
    short = {"name": "Team · Five-hour limit", "usedPercent": 4}
    short2 = {"name": "Model pool", "durationMinutes": 300, "usedPercent": 26}
    expired = {"name": "5 小时上限", "usedPercent": 99, "resetsAt": 100}
    limits = {"provider": "codex", "windows": [week, short, expired, short2]}
    store.mutate("observations.json", {}, lambda state: state.update(accounts={"codex": limits}))
    for preference, expected in [("fiveHour", [26, 4, 91, 99]), ("other", [91, 4, 26, 99])]:
        if preference == "other":
            bridge.dispatch("settings", {"patch": {"menuBarOptions": {"quotaWindowPreference": preference}}})
            bridge = desktop.DesktopBridge(store)
        result = bridge.dispatch("snapshot", {"content": "management", "hostViews": True})
        readings = [next(row for row in result["quotas"] if row["provider"] == "codex"),
                    next(row for row in result["hostedAccounts"] if row["provider"] == "codex")["status"]]
        for status in readings:
            assert [window["usedPercent"] for window in status["windows"]] == expected
            assert status["primaryWindow"]["usedPercent"] == expected[0]
        assert result["trayLabel"] == bridge.dispatch("trayStatus", {})["trayLabel"] == f"Codex {expected[0]}%"
        select = desktop.portable_accounts.quota_window_selection
        config = store.settings()
        assert select([short], config).primary == short
        assert select([week], config).primary == week
        assert select([expired, week], config).primary == week
        assert select([expired], config).primary == expired
    assert not desktop.portable_accounts.is_five_hour_window({**short, "durationMinutes": 10080})
    assert not desktop.portable_accounts.is_five_hour_window({"name": "15h"})
    assert desktop.portable_accounts.is_five_hour_window({"name": "Model · 300-minute limit"})
    agy = {"provider": "antigravity", "windows": [{**short, "usedPercent": 18.3}]}
    store.mutate("observations.json", {}, lambda state: state["accounts"].update(antigravity=agy))
    bridge.dispatch("settings", {"patch": {"menuBarOptions": {
        "visibleProviders": ["codex"], "statusQuotaProviders": ["codex", "antigravity"]}}})
    assert desktop.DesktopBridge(store).dispatch("trayStatus", {})["trayLabel"] == "Codex 91% · agy 18.3%"
    bridge.dispatch("settings", {"patch": {"menuBarOptions": {"statusQuotaProviders": ["antigravity"]}}})
    assert bridge.dispatch("trayStatus", {})["trayLabel"] == "agy 18.3%"
    bridge.dispatch("settings", {"patch": {"menuBarOptions": {"statusQuotaProviders": []}}})
    assert desktop.DesktopBridge(store).dispatch("trayStatus", {})["trayLabel"] is None
    assert store.settings()["menuBarOptions"]["visibleProviders"] == ["codex"]


def run():
    check_price_index()
    check_antigravity_quota_merge()
    with tempfile.TemporaryDirectory(prefix="usage-desktop-") as folder:
        root = Path(folder)
        store = usage.Store(root / "shared")
        bridge = desktop.DesktopBridge(store)
        now = dt.datetime.now(dt.timezone.utc)
        first = {"provider": "codex", "eventID": "main", "conversationID": "parent", "project": "Project",
                 "model": "fixture", "timestamp": usage.wire_date(now), "title": "Main session",
                 "tokens": {"input": 100, "output": 20, "cachedInput": 20, "cacheWrite": 3, "reasoning": 4}}
        child = dict(first, eventID="child", conversationID="nested", parentConversationID="parent")
        empty = dict(child, eventID="empty", conversationID="empty", tokens={"total": 0})
        remote = dict(first, eventID="from-ssh", origin="local")
        old = dict(first, eventID="old", timestamp=usage.wire_date(now - dt.timedelta(days=60)))
        usage.merge(store, [first, child, empty, remote, old])

        result = bridge.dispatch("snapshot", {"origin": "local"})
        assert result["summary"]["total"]["sum"] == 360
        assert result["summary"]["cacheHitRate"] == 0.2
        assert sum(day["total"] or 0 for day in result["daily"]) == 240
        assert len(result["daily"]) == 30
        assert len(result["activity"]) >= 140
        assert result["projects"][0]["conversationCount"] == 1
        assert result["models"][0]["name"] == "fixture"
        assert result["activeDays"] == 2
        assert next(item for item in result["providers"] if item["id"] == "codex")["usage"]["total"]["sum"] == 360
        with mock.patch.object(usage, "build_report", side_effect=AssertionError("Unnecessary analytics pass")):
            repeated = bridge.dispatch("snapshot", {"origin": "local"})
            assert repeated["summary"] == result["summary"]
            slim = bridge.dispatch("snapshot", {"content": "management", "hostViews": True})
            assert slim["sources"] and slim["hosts"] == result["hosts"] and "summary" not in slim
        bridge.dispatch("settings", {"patch": {"calendarMonths": 10}})
        overview_days = len(bridge.dispatch("snapshot", {"period": "all"})["activity"])
        tray_days = len(bridge.dispatch("tray", {})["activity"])
        assert overview_days >= 300 and 140 <= tray_days <= 160
        bridge.dispatch("settings", {"patch": {"menuCalendarMonths": 3}})
        assert len(bridge.dispatch("snapshot", {"period": "all"})["activity"]) == overview_days
        assert 89 <= len(bridge.dispatch("tray", {})["activity"]) <= 93
        revision = bridge.revision("usage.json")
        assert usage.merge(store, [first]) == 0 and bridge.revision("usage.json") == revision
        assert bridge.dispatch("snapshot", {"origin": "remote:local"})["summary"]["total"]["sum"] == 120
        bridge.dispatch("settings", {"patch": {"hostCLISwitches": {"remote:local/codex": {"usageEnabled": False}}}})
        assert bridge.dispatch("snapshot", {"origin": "remote:local"})["summary"]["total"]["sum"] == 0
        assert bridge.dispatch("snapshot", {"origin": "local"})["summary"]["total"]["sum"] == 360
        bridge.dispatch("settings", {"patch": {"hostCLISwitches": {"remote:local/codex": {"usageEnabled": True}}}})
        assert bridge.dispatch("snapshot", {"origin": "remote:local"})["summary"]["total"]["sum"] == 120
        workspace = {"origin": "all", "project": "Project", "projectOrigin": "local", "provider": "codex",
                     "period": "today"}
        project_view = bridge.dispatch("snapshot", workspace)
        assert project_view["summary"]["total"]["sum"] == 240
        with mock.patch.object(usage, "build_report", side_effect=AssertionError("Speed should not build an overview")):
            speed_view = bridge.dispatch("snapshot", {**workspace, "content": "speed"})
            assert speed_view["outputSpeed"]["activeMinutes"] == 1
            assert speed_view["outputSpeed"]["peak"]["tokens"] == 40
            assert speed_view["outputSpeed"]["latestHour"][-1]["tokens"] == 40
            assert {"path": "Project", "origin": "local"} in speed_view["workspaceProjects"]
        assert bridge.dispatch("conversations", workspace)["total"] == 1
        assert bridge.dispatch("snapshot", {**workspace, "project": "Missing", "content": "speed"})["outputSpeed"]["peak"] is None
        tray = bridge.dispatch("tray", {"origin": "local", "trend": "total"})
        assert tray["cards"]["day"]["total"]["sum"] == 240
        assert tray["cards"]["month"]["total"]["sum"] == 240
        assert sum(point["total"] or 0 for point in tray["trend"]) == 360
        assert tray["models"] == [{"name": "fixture", "tokens": 360, "share": 1.0}]

        history = bridge.dispatch("conversations", {"origin": "local", "project": "Project", "limit": 1})
        assert history["total"] == 1 and len(history["rows"]) == 1
        assert history["rows"][0]["conversationID"] == "parent"
        assert history["rows"][0]["members"] == ["parent", "nested"]
        assert history["rows"][0]["modelNames"] == ["fixture"]
        with mock.patch.object(usage, "build_report", side_effect=AssertionError("Repeated conversation grouping")):
            found = bridge.dispatch("conversations", {"origin": "local", "search": "nested", "project": "Project"})
            assert found["total"] == 1
            assert bridge.dispatch("conversations", {"origin": "local", "search": "not-present"})["total"] == 0
        assert bridge.dispatch("conversations", {"project": ""})["total"] == 0
        detail = bridge.dispatch("conversations", {"origin": "local", "session": "parent", "period": "today"})
        assert len(detail["rows"][0]["models"]) == 1
        assert detail["rows"][0]["memberDetails"][1]["usage"]["total"]["sum"] == 120

        edit = bridge.dispatch("settings", {"patch": {
            "language": "simplifiedChinese", "appIcon": "dark",
            "menuBarOptions": {"label": "tokensToday", "showPlanQuota": False},
            "polling": {"codex": {"usageSeconds": '4"30', "quotaSeconds": None}},
            "dashboardFilters": {"window": "month", "origin": "remote:local"},
            "dashboardOptions": {"enabled": True, "overall": {"density": "compact",
                "sectionWidths": {"usageSummary": "half", "dailyActivity": "full"}}},
            "providerOrder": ["cursor", "codex"],
        }})
        assert result["settings"]["appIcon"] == "light"
        assert edit["appIcon"] == desktop.DesktopBridge(store).dispatch("settings", {})["appIcon"] == "dark"
        assert edit["polling"]["codex"] == {"usageSeconds": 270, "quotaSeconds": None}
        assert edit["menuBarOptions"]["density"] == "compact"
        widths = bridge.dispatch("settings", {"patch": {"dashboardOptions": {
            "overall": {"sectionWidths": {"dailyActivity": None}}, "provider": {"sectionWidths": {"usageSummary": "full"}}
        }}})["dashboardOptions"]
        assert widths["overall"]["sectionWidths"] == {"usageSummary": "half"}
        assert widths["provider"]["sectionWidths"] == {"usageSummary": "full"}
        assert widths["overall"]["density"] == "compact"
        assert store.settings()["dashboardFilters"]["origin"] == "remote:local"
        snapshot = bridge.dispatch("snapshot", {})
        assert snapshot["providers"][0]["id"] == "cursor"
        assert bridge.dispatch("trayStatus", {})["trayLabel"] == snapshot["trayLabel"]
        try:
            bridge.dispatch("settings", {"patch": {"remoteHosts": [{"destination": "unapproved"}]}})
        except ValueError:
            pass
        else:
            raise AssertionError("Unvalidated settings were accepted")

        bridge.dispatch("sources", {"action": "remove", "provider": "codex"})
        assert bridge.dispatch("snapshot", {})["summary"]["eventCount"] == 0
        bridge.dispatch("sources", {"action": "restore", "provider": "codex"})
        assert bridge.dispatch("snapshot", {})["summary"]["eventCount"] == 5

        account = bridge.dispatch("accounts", {"action": "add", "provider": "grok", "name": "Fixture account",
                                               "loginMethod": "apiKey"})["profile"]
        result = bridge.dispatch("accounts", {"action": "login", "provider": "grok",
                                              "profile": account["id"], "secret": "fixture-secret"})
        assert result["active"]["grok"] == account["id"]
        assert result["profiles"][0]["hasCredential"] and "fixture-secret" not in json.dumps(result)
        review = bridge.dispatch("accounts", {"action": "planConfigure", "kind": "kimi",
                                              "options": {"authentication": "apiKey", "apiKey": "sk-kimi-fixture"}})
        assert review["hasAPIKey"] and "sk-kimi-fixture" not in json.dumps(review)
        cursor_key = "WorkosCursorSessionToken=fixture-session"
        cursor_plan = bridge.dispatch("accounts", {"action": "planConfigure", "kind": "cursor",
                                                   "options": {"cookie": cursor_key}})
        assert cursor_plan["hasCookie"] and cursor_key not in json.dumps(cursor_plan)
        env = desktop.portable_profiles.environment(store, bridge.secrets, "cursor", {})
        assert env["CURSOR_USAGE_COOKIE"] == cursor_key
        report = {"startAt": 0, "fetchedAt": 100, "buckets": [
            {"day": 0, "events": 1, "model": "fixture-model", "tokens": {"total": 23}},
        ]}
        store.mutate("observations.json", {}, lambda state: state.update(
            cursorImportedUsage={**report, "importedFromCSV": True}))
        with mock.patch.object(desktop.portable_accounts, "cursor_dashboard", return_value=(report, None)) as fetch, \
                mock.patch.object(desktop.portable_accounts, "native_plan", return_value=(
                    [{"name": "Plan", "usedPercent": 23}], "Pro", None)), \
                mock.patch.object(desktop.portable_accounts, "cursor", return_value=(
                    [{"name": "Plan", "usedPercent": 23}], "Pro")):
            bridge.dispatch("refresh", {"provider": "cursor", "kind": "quota"})
            fetch.assert_called_once_with(cursor_key)
        snapshot = bridge.dispatch("snapshot", {"provider": "cursor"})
        assert snapshot["cursorUsage"]["buckets"][0]["tokens"]["total"] == 23
        assert any(row["provider"] == "cursor" for row in snapshot["planQuota"])
        cursor_api = bridge.dispatch("accounts", {"action": "add", "provider": "cursor",
                                                  "name": "Cursor API", "loginMethod": "apiKey"})["profile"]
        bridge.dispatch("accounts", {"action": "login", "provider": "cursor",
                                     "profile": cursor_api["id"], "secret": "fixture-api"})
        snapshot = desktop.DesktopBridge(store).dispatch("snapshot", {"provider": "cursor"})
        assert snapshot["cursorUsage"] is None and snapshot["cursorImportedUsage"]["importedFromCSV"]
        assert snapshot["cursorMessage"] == desktop.portable_accounts.CURSOR_API_KEY_MESSAGE
        bridge.dispatch("accounts", {"action": "use", "provider": "cursor", "profile": "default"})
        bridge.dispatch("accounts", {"action": "planConfigure", "kind": "cursor",
                                     "cookie": "WorkosCursorSessionToken=a-different-session"})
        snapshot = bridge.dispatch("snapshot", {"provider": "cursor"})
        assert snapshot["cursorUsage"] is None and snapshot["cursorImportedUsage"]["importedFromCSV"]
        assert not any(row["provider"] == "cursor" for row in snapshot["planQuota"])
        # A cached read never reuses the dashboard report from the previous session.
        cached = bridge.dispatch("cursor", {"action": "list"})
        assert cached["report"]["importedFromCSV"]
        # Use the API-key profile to exercise a fresh native failure without a vendor request.
        bridge.dispatch("accounts", {"action": "use", "provider": "cursor", "profile": cursor_api["id"]})
        refreshed = bridge.dispatch("cursor", {"action": "refresh"})
        assert refreshed["message"] == desktop.portable_accounts.CURSOR_API_KEY_MESSAGE
        assert refreshed["report"]["importedFromCSV"]
        assert "cursorAccountUsage" not in store.observations()
        bridge.dispatch("accounts", {"action": "use", "provider": "cursor", "profile": "default"})

        cursor_home = root / "cursor-os"
        ide = cursor_home / "User" / "globalStorage"
        ide.mkdir(parents=True)
        auth = ide / "state.vscdb"
        payload = base64.urlsafe_b64encode(json.dumps({"sub": "fixture-user", "exp": now.timestamp() + 600}).encode())
        fixture_token = "header." + payload.decode().rstrip("=") + ".signature"
        with closing(sqlite3.connect(auth)) as connection:
            connection.execute("CREATE TABLE ItemTable(key TEXT, value TEXT)")
            connection.execute("INSERT INTO ItemTable VALUES ('cursorAuth/accessToken', ?)", (fixture_token,))
            connection.commit()
        mock_host = {"CURSOR_USER_DATA_DIR": str(cursor_home), "HOME": folder, "USERPROFILE": folder}
        assert desktop.portable_accounts.cursor_cookie(mock_host) == (
            "WorkosCursorSessionToken=fixture-user%3A%3A" + fixture_token, None)
        with closing(sqlite3.connect(auth)) as connection:
            connection.execute("UPDATE ItemTable SET value = 'cursor-safe-storage:v1:encrypted-fixture'")
            connection.commit()
        cookie, reason = desktop.portable_accounts.cursor_cookie(mock_host)
        assert cookie is None and "protects" in reason

        with mock.patch.object(desktop.portable_accounts, "find_executable", return_value="codex-fixture"), \
                mock.patch.object(desktop.portable_profiles, "_codex_read",
                                  return_value=({"availableCredits": 1}, "fixture-fingerprint")), \
                mock.patch.object(desktop.portable_profiles, "_codex_rpc", return_value="reset") as redeem, \
                mock.patch.object(desktop.portable_profiles, "codex_quota_rows", return_value=[]):
            confirmation = bridge.dispatch("reset", {"action": "prepare"})
            review_id = confirmation["reviewID"]
            assert "fingerprint" not in confirmation
            try:
                bridge.dispatch("reset", {"action": "redeem", "reviewID": review_id})
            except ValueError:
                pass
            else:
                raise AssertionError("An unconfirmed credit redemption was accepted")
            redeem.assert_not_called()
            bridge.dispatch("reset", {"action": "confirm", "reviewID": review_id})
            assert bridge.dispatch("reset", {"action": "redeem", "reviewID": review_id})["outcome"] == "reset"
            redeem.assert_called_once()

        target = root / "export.json"
        assert bridge.dispatch("transfer", {"action": "export", "path": str(target), "origin": "remote:local"}) == {"count": 1}
        assert json.loads(target.read_text())[0]["origin"] == "local"
        assert bridge.dispatch("transfer", {"action": "import", "path": str(target)}) == {"count": 0}

        test_output = io.StringIO()
        wire = b'x' * (desktop.MAX_REQUEST + 10) + b'\n{"id":1,"method":"snapshot","params":{"origin":"local"}}\n'
        desktop.serve(io.BytesIO(wire), test_output, bridge)
        replies = [json.loads(line) for line in test_output.getvalue().splitlines()]
        assert replies[0]["id"] is None and "too large" in replies[0]["error"]
        assert replies[1]["result"]["summary"]["total"]["sum"] == 360

        env = {**os.environ, "TOKEN_USAGE_DATA_DIR": str(store.root)}
        output = subprocess.check_output([sys.executable, str(PROJECT / "remote" / "desktop_bridge.py"),
                                          "--cli", "overview", "--cached", "--json"], env=env)
        assert json.loads(output)["summary"]["total"]["sum"] == 480
        check_host_scopes(root)
        check_quota_priority(root)
    print("Desktop bridge and shared Terminal store checks passed.")


if __name__ == "__main__":
    run()
