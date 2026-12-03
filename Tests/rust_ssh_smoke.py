"""Exercise the dashboard and CLI SSH transport through an isolated, local OpenSSH stand-in."""
import json
import datetime as dt
import os
import shutil
from pathlib import Path
import platform
import subprocess
import sys
import time
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
BINARY = Path(sys.argv[1]).resolve()


def check(root):
    source = root / "home"
    config = source / ".ssh/config with spaces"
    config.parent.mkdir(parents=True)
    config.write_text('Host b build-a !hidden *.example *\nInclude "extra config"\nHost b # duplicate\n')
    (config.parent / "extra config").write_text('Host=Lab\nInclude "config with spaces"\nHost invalid@name\n')
    environment = dict(os.environ, HOME=str(source), USERPROFILE=str(source), CODEX_HOME=str(source / ".codex"),
                       TOKEN_USAGE_DATA_DIR=str(root / "state"), TOKEN_USAGE_FRONTEND=str(BINARY),
                       TOKEN_USAGE_CLI_BACKEND=str(ROOT / "remote/token_usage.py"),
                       TOKEN_USAGE_SSH_CONFIG=str(config))
    def cli(*args):
        return subprocess.check_output([BINARY, *args], env=environment, text=True).strip()

    def ssh(request):
        return json.loads(subprocess.check_output([BINARY, "__ssh"], env=environment, text=True,
                                                   input=json.dumps(request)))

    def desktop(method, **params):
        request = {"id": 1, "method": method, "params": params}
        response = json.loads(subprocess.check_output([BINARY, "__desktop-rpc"], env=environment, text=True,
                                                     input=json.dumps(request) + "\n"))
        assert "result" in response, response
        return response["result"]

    assert json.loads(cli("remote", "discover", "--json")) == ["b", "build-a", "Lab"]
    assert "error" in ssh({"op": "discover", "config": "relative.conf"})
    if os.name == "nt":
        return  # PATH lookup on Windows requires a native ssh.exe test double.
    fake = root / "test bin"
    fake.mkdir()
    executable = fake / "ssh"
    fixture_home = root / "remote"
    fixture_home.mkdir()
    fake_ssh = r"""
import json, os, pathlib, shlex, subprocess, sys
args = sys.argv[1:]
assert args[:2] == ["-F", os.environ["TOKEN_USAGE_SSH_CONFIG"]]
assert args[2:9] == ["-o","BatchMode=yes","-o","ConnectTimeout=8","-o","StrictHostKeyChecking=yes","--"]
assert args[9] == "build-a"
assert "TOKENTRACKER_TRAE_SQLCIPHER_KEY" not in os.environ
command = shlex.split(" ".join(args[10:]))
remote_home = pathlib.Path(os.environ["TEST_REMOTE_HOME"])
env = {key:value for key,value in os.environ.items() if not key.startswith(("CODEX_", "CLAUDE_", "XDG_", "TOKEN_USAGE_", "CURSOR_"))}
env.update(HOME=str(remote_home), CFFIXED_USER_HOME=str(remote_home), PATH=str(remote_home / "bin") + ":/usr/bin:/bin",
           TOKEN_USAGE_DATA_DIR=str(remote_home / "state"), CURSOR_USER_DATA_DIR=str(remote_home / "cursor"))
with open(os.environ["TEST_CALLS"], "a") as f:
    print(command[0], len(command), file=f)
if env.get("TEST_LEGACY"):
    if command == ["token-usage-agent","--help"]: sys.exit(0)
    if command[:2] == ["token-usage-agent","scan"]: print("[]"); sys.exit(0)
    sys.exit(127)
if command[0] == "sh":
    sys.exit(subprocess.run(command, env=env).returncode)
if command[0].startswith("~/"):
    command[0] = str(pathlib.Path(env["HOME"]) / command[0][2:])
    sys.exit(subprocess.run(command, env=env).returncode)
raise AssertionError("Unexpected remote launcher: " + command[0])
"""
    executable.write_text(f"#!{sys.executable}\n" + fake_ssh)
    executable.chmod(0o700)
    environment.update(PATH=str(fake) + os.pathsep + os.environ["PATH"],
                       TEST_REMOTE_HOME=str(fixture_home), TEST_CALLS=str(root / "calls"),
                       TOKENTRACKER_TRAE_SQLCIPHER_KEY="fixture-should-stay-local")
    variant = {"Darwin": "macos", "Linux": "linux"}[platform.system()]
    arch = "arm64" if platform.machine().lower() in ("arm64", "aarch64") else "x64"
    bin_dir = root / "assets" / f"{variant}-{arch}"
    bin_dir.mkdir(parents=True)
    shutil.copyfile(BINARY, bin_dir / "token-usage")
    environment.update(TOKEN_USAGE_REMOTE_BIN_DIR=str(root / "assets"), CFFIXED_USER_HOME=str(source))
    timestamp = dt.datetime.now(dt.timezone.utc)
    rollout = fixture_home / ".codex/sessions" / timestamp.strftime("%Y/%m/%d") / "rollout-fixture.jsonl"
    rollout.parent.mkdir(parents=True)
    now = timestamp.isoformat()
    events = [
        {"type":"session_meta","payload":{"id":"ssh-fixture"}},
        {"type":"event_msg","timestamp":now,"payload":{"type":"task_started","turn_id":"t"}},
        {"type":"token_usage_record","timestamp":now,"payload":{"response_id":"r","usage":{"input_tokens":11,"output_tokens":2}}},
    ]
    rollout.write_text("".join(json.dumps(row) + "\n" for row in events), encoding="utf-8")
    shutil.copyfile(rollout, rollout.with_name("rollout-mirror.jsonl"))
    settled = time.time() - 10
    for path in rollout.parent.glob("*.jsonl"):
        os.utime(path, (settled, settled))
    craft = fixture_home / ".craft-agent/workspaces/a/sessions/b/session.jsonl"
    craft.parent.mkdir(parents=True)
    craft.write_text(json.dumps({"id": "craft-session", "model": "craft-model",
                                 "lastMessageAt": now, "tokenUsage": {"inputTokens": 10, "outputTokens": 2}}) + "\n")
    broken_database = fixture_home / ".hermes/state.db"
    broken_database.parent.mkdir()
    broken_database.write_text("not a SQLite database")
    assert "error" in ssh({"op": "prepare", "host": "build-a;unexpected"})
    req = {"op": "prepare", "host": "build-a"}
    runner = ssh(req)["result"]
    assert runner[:2] == ["@atu-native-v1", f"{variant}-{arch}"] and len(runner[2]) == 64
    calls = root / "calls"
    assert len(calls.read_text().splitlines()) == 2  # platform probe and first installation
    assert ssh(req)["result"] == runner and len(calls.read_text().splitlines()) == 3
    req = {"op":"execute", "host":"build-a", "runner":runner, "args":["scan","--provider","codex"]}
    result = ssh(req)["result"]
    assert result["status"] == 0 and [r["conversationID"] for r in result["output"]] == ["ssh-fixture"], result
    assert result["output"][0]["tokens"]["output"] == 2
    batch = ssh(dict(req, args=["batch","craft","codex","hermes","kimi"]))["result"]["output"]
    assert batch["codex"]["records"] == result["output"] and batch["kimi"]["records"] == []
    assert [row["conversationID"] for row in batch["craft"]["records"]] == ["craft-session"]
    assert batch["hermes"]["records"] == [] and batch["hermes"]["failures"] == 1
    failed_scan = ssh(dict(req, args=["scan","--provider","hermes"]))["result"]
    assert failed_scan["status"] != 0 and failed_scan["output"] is None
    assert ssh(dict(req, args=["inventory","--provider","cursor"]))["result"]["output"] == []
    assert ssh(dict(req, args=["live"]))["result"]["output"][0]["conversationID"] == "ssh-fixture"
    metadata = ssh(dict(req, args=["metadata","--polling-provider","codex","--usage-seconds","330",
                                   "--quota-seconds","off"]))["result"]["output"]
    assert metadata["polling"]["codex"]["usageSeconds"] == 330
    fetched = ssh({"op":"fetch","host":"build-a","runner":runner,"providers":["codex"]})["result"]
    assert fetched[0]["records"][0]["origin"] == "build-a"
    count = len(calls.read_text().splitlines())
    assert "error" in ssh(dict(req, args=["metadata","--usage-seconds","15;extra"]))
    assert "error" in ssh(dict(req, runner=["sh", "-c", "exit 0"]))
    assert len(calls.read_text().splitlines()) == count
    cli("remote","add","build-a")
    assert json.loads(cli("remote","list","--json")) == ["build-a"]
    count = len(calls.read_text().splitlines())
    desktop("refresh", origin="remote:build-a", provider="codex", force=False)
    assert len(calls.read_text().splitlines()) - count == 3  # shared probe, batch, metadata
    state = Path(environment["TOKEN_USAGE_DATA_DIR"])
    assert json.loads((state / "observations.json").read_text())["hostSettings"]["build-a"]["polling"]["codex"]["usageSeconds"] == 330
    assert any(row["origin"] == "build-a" for row in json.loads((state / "usage.json").read_text()).values())
    checkpoint_path = state / "codex-remote-checkpoints.json"
    checkpoint = json.loads(checkpoint_path.read_text())["build-a"]
    assert checkpoint and str(fixture_home) not in json.dumps(checkpoint)
    remote_environment = {**environment, "HOME": str(fixture_home), "CFFIXED_USER_HOME": str(fixture_home),
                          "CODEX_HOME": str(fixture_home / ".codex"),
                          "TOKEN_USAGE_DATA_DIR": str(fixture_home / "state")}
    unchanged = json.loads(subprocess.check_output([BINARY, "agent", "batch-delta", "codex"],
                           env=remote_environment, input=json.dumps({"checkpoint": checkpoint}), text=True))
    assert unchanged["codex"]["files"] == 0 and not unchanged["codex"]["records"]
    assert not (fixture_home / "state/codex-scan-v1.json").exists()
    def remote_polling(**patch):
        return desktop("remotePolling", origin="remote:build-a", **patch)

    edited = remote_polling(liveMinutes="0.75")
    assert edited["liveSpeedSeconds"] == 45, edited
    assert edited["defaultLiveSpeedSeconds"] in {15, 30, 60}
    assert json.loads((state / "observations.json").read_text())["hostSettings"]["build-a"]["liveSpeedSeconds"] == 45
    live = ssh(dict(req, args=["live", "--sampling"]))["result"]["output"]
    assert live["intervalSeconds"] == 45 and live["records"][0]["conversationID"] == "ssh-fixture"
    cli("settings", "live-speed", "0.25")
    local_rollout = source / rollout.relative_to(fixture_home)
    local_rollout.parent.mkdir(parents=True)
    local_rollout.write_text(rollout.read_text().replace('"output_tokens": 2', '"output_tokens": 30'))
    combined = desktop("liveSpeed", origin="all", provider="codex")
    assert combined["windowsByHost"] == {"local": 30, "remote:build-a": 60}, combined
    assert combined["intervalSeconds"] == 15
    assert sorted(row["output"] for row in combined["sessions"]) == [2, 30], combined
    assert abs(combined["tokensPerSecond"] - (30 / 30 + 2 / 60)) < 1e-9, combined
    selected = desktop("liveSpeed", origin="remote:build-a", provider="codex")
    assert selected["intervalSeconds"] == 45 and len(selected["sessions"]) == 1, selected

    reset = remote_polling(provider="codex", usageMinutes="default", liveMinutes=None)
    assert reset["liveSpeedSeconds"] is None
    assert reset["polling"]["codex"]["usageSeconds"] == reset["defaultPollingSeconds"]
    # Skills operations must be scoped to the remote home and carry choices only via stdin.
    skill_dir = fixture_home / ".claude/skills/sample"
    skill_dir.mkdir(parents=True)
    (skill_dir / "SKILL.md").write_text("---\nname: Sample\n---\n")
    def skill(action, **args):
        return json.loads(subprocess.check_output([BINARY, "__skills"], input=json.dumps({
            "host": "build-a", "action": action, **args}), text=True, env=environment))
    assert "error" in skill("list", host="unconfigured")
    # A same-version pre-Skills native CLI on PATH still speaks the scan protocol.
    # Force a cold transfer and verify that existing tool state and old workers survive.
    old_bin = fixture_home / "bin/token-usage"
    old_bin.parent.mkdir()
    version = cli("--version")
    old_bin.write_text(f"#!/bin/sh\ncase \"$*\" in 'agent protocol') echo ATU-WORKER-1 ;; "
                       f"'agent protocol skills') echo ATU-SKILLS-1 ;; '--version') echo '{version}' ;; *) exit 2 ;; esac\n")
    old_bin.chmod(0o700)
    worker_dir = fixture_home / ".cli-token-usage/ssh" / ("native-" + runner[2])
    previous = worker_dir.with_name("native-" + "0" * 64)
    worker_dir.rename(previous)
    assert ssh({"op": "prepare", "host": "build-a"})["result"][1:] == ["installed", "current"]
    assert not worker_dir.exists()
    assert skill("list")["result"]["installed"][0]["external"] == ["claude"]
    assert (worker_dir / "token-usage").is_file() and previous.exists() and old_bin.is_file()
    assert (skill_dir / "SKILL.md").is_file()
    synced = skill("bulkInstall", slugs=["sample"], targets=["codex","hermes"])["result"]
    assert synced["syncReport"]["installations"] == 2 and synced["retentionHours"] == 24
    assert not (source / ".agents/skills/sample").exists()
    assert (fixture_home / ".agents/skills/sample/SKILL.md").is_file()
    configured = skill("configure", retentionHours=720, targets=["gemini"])["result"]
    assert configured["retentionHours"] == 720 and configured["hiddenTargets"] == ["gemini"]
    assert skill("configure", retentionHours=168)["result"]["hiddenTargets"] == ["gemini"]
    removed = skill("bulkUninstall", slugs=["sample"], targets=["codex"])["result"]
    assert (fixture_home / ".hermes/skills/sample/SKILL.md").is_file()
    assert not (fixture_home / ".agents/skills/sample").exists()
    skill("undo", operationID=removed["history"][0]["id"])
    assert (fixture_home / ".agents/skills/sample/SKILL.md").is_file()
    original = skill("bulkUninstall", slugs=["sample"], targets=["claude"])["result"]
    assert original["syncReport"]["installations"] == 1 and not skill_dir.exists()
    restored = skill("undo", operationID=original["history"][0]["id"])["result"]
    assert "claude" in restored["installed"][0]["external"] and (skill_dir / "SKILL.md").is_file()
    assert not (skill_dir / ".all-token-usage-managed-skill").exists()
    cli("remote","remove","build-a")
    assert json.loads(cli("remote","list","--json")) == []
    environment["TEST_LEGACY"]="1"
    old=ssh({"op":"prepare","host":"build-a"})["result"]
    assert old == ["token-usage-agent"] and ssh(dict(req,runner=old))["result"]["output"] == []


if __name__ == "__main__":
    with TemporaryDirectory(prefix="atu-ssh-") as work:
        check(Path(work))
    print("Rust SSH fixture checks passed")
