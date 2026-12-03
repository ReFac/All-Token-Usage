"""Check that device-filtered desktop reports work without a provider adapter."""

import datetime as dt
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def verify(binary, root):
    env = {**os.environ, "TOKEN_USAGE_DATA_DIR": str(root),
           "TOKEN_USAGE_DESKTOP_ADAPTER": str(root / "absent.py"), "TOKEN_USAGE_PYTHON": sys.executable,
           "HOME": str(root), "USERPROFILE": str(root), "CFFIXED_USER_HOME": str(root),
           "CODEX_HOME": str(root / "codex"), "TOKEN_USAGE_CLI_BACKEND": str(root / "absent.py")}
    recent = dt.datetime.now(dt.timezone.utc) - dt.timedelta(minutes=2)
    day = recent - dt.timedelta(days=4)
    template = {"provider": "codex", "project": "A", "model": "model", "conversationID": "root",
                "timestamp": recent.isoformat(), "tokens": {"input": 20, "cachedInput": 10, "output": 4}}
    rows = [
        {**template, "eventID": "root", "title": "Example", "timestamp": day.isoformat(), "reportedCostUSD": 1.23811},
        {**template, "eventID": "child", "conversationID": "agent", "parentConversationID": "root"},
        {**template, "eventID": "unmeasured", "conversationID": "empty", "parentConversationID": "root", "tokens": {"total": 0}},
        {**template, "eventID": "remote", "origin": "runner"},
    ]
    data_path = root / "usage.json"
    data_path.write_text(json.dumps({row["eventID"]: row for row in rows}), encoding="utf-8")
    (root / "settings.json").write_text(json.dumps({"menuBarOptions": {"label": "tokensToday", "tokenTrend": "total"}}), encoding="utf-8")
    index = 0
    with subprocess.Popen([binary, "__desktop-rpc"], env=env, text=True, encoding="utf-8",
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
        def rpc(method, **params):
            nonlocal index
            index += 1
            child.stdin.write(json.dumps({"id": index, "method": method, "params": params}) + "\n")
            child.stdin.flush()
            reply = json.loads(child.stdout.readline())
            assert reply.get("id") == index and "error" not in reply, reply
            return reply["result"]

        sessions = rpc("conversations", origin="local", search="agent", project="A")
        assert sessions["total"] == 1
        assert sessions["rows"][0]["members"] == ["root", "agent"] and sessions["rows"][0]["modelNames"] == ["model"]
        detail = rpc("conversations", origin="local", session="root")["rows"][0]
        assert detail["name"] == "Example" and len(detail["models"]) == 1
        assert [(item["id"], item["usage"]["total"]["sum"]) for item in detail["memberDetails"]] == [
            ("root", 24), ("agent", 24)]
        assert rpc("conversations", origin="local", project="A", offset=1)["rows"] == []
        for host, tokens in [("local", 48), ("remote:runner", 24), ("all", 72)]:
            result = rpc("tray", origin=host)
            assert result["cards"]["week"]["total"]["sum"] == tokens
            assert len(result["trend"]) == 30 and sum(point["total"] or 0 for point in result["trend"]) == tokens
            assert result["models"] == [{"name": "model", "tokens": tokens, "share": 1}]
            assert 145 <= len(result["activity"]) <= 155
        assert len(rpc("tray", trend="total")["trend"]) == 30
        assert len(rpc("tray", trend="week")["trend"]) == 7
        assert rpc("settings")["menuBarOptions"]["tokenTrend"] == "month"
        rpc("settings", patch={"menuBarOptions": {"tokenTrend": "day"}})
        assert rpc("settings")["menuBarOptions"]["tokenTrend"] == "last24h"
        # The previous calendar day can contribute to a rolling period. The old four-day record cannot.
        for host in ["local", "remote:runner"]:
            rolling = rpc("tray", origin=host, trend="last24h")
            assert rolling["cards"]["last24h"]["total"]["sum"] == 24 and len(rolling["trend"]) == 24
            assert sum(row["total"] or 0 for row in rolling["trend"]) == 24
            stamps = [dt.datetime.fromisoformat(row["date"]) for row in rolling["trend"]]
            assert all(b - a == dt.timedelta(hours=1) for a, b in zip(stamps, stamps[1:]))
            snapshot = rpc("snapshot", origin=host, period="last24h")
            assert snapshot["summary"]["total"]["sum"] == 24 and len(snapshot["hourly"]) == 24
        rpc("settings", patch={"hostCLISwitches": {"remote:runner/codex": {"usageEnabled": False}},
                               "menuCalendarMonths": 3})
        assert rpc("conversations", origin="remote:runner")["total"] == 0
        assert 89 <= len(rpc("tray")["activity"]) <= 93
        assert rpc("trayStatus")["settings"]["menuBarOptions"]["label"] == "quota"
        rpc("settings", patch={"menuBarOptions": {"label": "spendTotal"}})
        assert rpc("trayStatus")["trayLabel"] == "$1.24"
        destination = root / "subset.json"
        assert rpc("transfer", action="export", origin="local", path=str(destination)) == {"count": 3}
        assert len(json.loads(destination.read_text())) == 3
        rpc("sources", action="remove", provider="codex")
        assert not rpc("tray")["models"]
        rpc("sources", action="restore", provider="codex")
        codex = next(item for item in rpc("sources") if item["provider"] == "codex")
        assert codex["detected"] and codex["preference"]["mode"] == "automatic"
        # The worker must notice a replacement made by the Terminal while the UI is open.
        updated = root / "incoming"
        updated.write_text("{}", encoding="utf-8")
        os.replace(updated, data_path)
        assert rpc("conversations") == {"total": 0, "rows": []}
        # Automatic polling, a manual refresh and the hook wake-up share one native scheduler.
        rpc("settings", patch={"polling": {"codex": {"usageSeconds": None, "quotaSeconds": None}}})
        log = root / "codex" / "sessions" / "2026" / "01" / "rollout-fixture.jsonl"
        log.parent.mkdir(parents=True)
        def write_usage(value):
            content = [{"type": "session_meta", "payload": {"id": "fixture-session"}},
                       {"type": "token_usage_record", "timestamp": recent.isoformat(),
                        "payload": {"response_id": "fixture-response", "usage": {"input_tokens": value, "output_tokens": 2}}}]
            log.write_text("".join(json.dumps(v) + "\n" for v in content), encoding="utf-8")
        write_usage(10)
        initial_write = log.stat()
        refresh = {"kind": "usage", "provider": "codex", "origin": "local"}
        assert rpc("refresh", **refresh, force=False)["scannedAt"] is None
        rpc("refresh", **refresh, force=True)
        assert next(iter(json.loads(data_path.read_text()).values()))["tokens"]["input"] == 10
        write_usage(12)
        # Two same-length writes can share a filesystem timestamp on Windows.
        os.utime(log, ns=(initial_write.st_atime_ns, initial_write.st_mtime_ns))
        assert rpc("refresh", **refresh, force=False)["revision"] == rpc("refresh", **refresh, force=False)["revision"]
        assert next(iter(json.loads(data_path.read_text()).values()))["tokens"]["input"] == 10
        rpc("settings", patch={"polling": {"codex": {"usageSeconds": 900}}})
        stamp = root / "HookNotifications" / "codex.stamp"
        stamp.parent.mkdir(exist_ok=True)
        stamp.touch()
        rpc("refresh", **refresh, force=False)
        assert next(iter(json.loads(data_path.read_text()).values()))["tokens"]["input"] == 12
        cached = subprocess.check_output([binary, "overview", "--cached", "--json"], env=env)
        assert json.loads(cached)["summary"]["total"]["sum"] == 14
        child.stdin.close()
        assert child.wait(timeout=10) == 0

    # The native UI projects account identities and executable paths with the same profile registry.
    named = "dcb32a9e-e17c-488e-a47c-16d12528c63e"
    unsigned = "4fba8600-8785-4bba-8406-b0e341070d57"
    (root / "accounts.json").write_text(json.dumps({
        "profiles": [{"provider": "cursor", "id": key, "name": name, "loginMethod": "apiKey"}
                     for key, name in [(named, "Engineering"), (unsigned, "Other")]],
        "active": {"cursor": named},
    }), encoding="utf-8")
    secrets = root / "Credentials"
    secrets.mkdir(exist_ok=True)
    (secrets / "profile-api-keys.json").write_text(json.dumps({named: "fixture-private-value"}), encoding="utf-8")
    binary_dir = root / "bin"
    binary_dir.mkdir(exist_ok=True)
    tool = binary_dir / ("kimi-code.cmd" if os.name == "nt" else "kimi-code")
    tool.write_text("", encoding="utf-8")
    tool.chmod(0o755)
    native = subprocess.check_output([binary, "__native-accounts"], env={**env, "PATH": str(binary_dir)})
    assert b"fixture-private-value" not in native
    accounts = json.loads(native)
    keys = [v["profileID"] for v in accounts["identities"] if v["provider"] == "cursor"]
    assert keys == [named], keys
    kimi = next(r for r in accounts["accounts"] if r["provider"] == "kimi")
    assert Path(kimi["executablePath"]).samefile(tool)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="rust-desktop-reads-") as temp:
        verify(Path(sys.argv[1]).resolve(), Path(temp))
    print("Rust-only desktop history, tray and shared store checks passed.")
