"""Isolated lifecycle-hook configuration and execution fixtures."""

import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import tomllib

PLUGIN_ID = "clis-token-usage"
JSON_SETTINGS = {"claude": ".claude", "gemini": ".gemini", "codebuddy": ".codebuddy",
                 "workbuddy": ".workbuddy", "workbuddy-ai": ".workbuddy-ai"}
TOML_SETTINGS = {"codex": ".codex", "acode": ".acode", "every-code": ".code"}
PROVIDERS = [*JSON_SETTINGS, *TOML_SETTINGS, "grok", "omp", "opencode", "openclaw"]


def run(binary):
    with tempfile.TemporaryDirectory(prefix="usage-source-hooks-") as directory:
        home = Path(directory)
        state = home / "usage store"
        env = {"TOKEN_USAGE_DATA_DIR": str(state)}
        fixture_env = {**os.environ, **env, "HOME": str(home), "USERPROFILE": str(home),
                       "CFFIXED_USER_HOME": str(home)}
        launcher_file = home / f"hook launcher{Path(binary).suffix}"
        shutil.copy2(binary, launcher_file)

        def launcher(source):
            return [str(launcher_file), "sources", "notify", source]

        def configure(source, action, override=None, changes=None):
            request = {"home": str(home), "environment": env | (changes or {}), "id": source,
                       "hook": action, "launcher": launcher(source), "path": str(override) if override else None}
            return json.loads(subprocess.check_output([binary, "__source-hook"], env=fixture_env,
                                                       input=json.dumps(request), text=True, timeout=15))

        def set_json(path, value):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(json.dumps(value), encoding="utf-8")

        def json_at(path):
            return json.loads(path.read_bytes())

        def stamp(source):
            return state / "HookNotifications" / f"{source}.stamp"

        for source in PROVIDERS:
            assert configure(source, "status")["status"] == "disabled", source
        assert set(home.iterdir()) == {launcher_file}
        assert configure("pi", "enable")["status"] == "unsupported"

        foreign = {"hooks": [{"type": "command", "command": "external-example", "timeout": 25}],
                   "matcher": "logout"}
        initial = {"existingSetting": {"key": "value"}, "hooks": {"SessionEnd": [foreign],
                                                                   "Notification": [foreign]}}
        for source, subdir in JSON_SETTINGS.items():
            path = home / subdir / "settings.json"
            set_json(path, initial)
            assert configure(source, "enable")["enabled"], source
            assert configure(source, "enable")["enabled"], source
            assert configure(source, "status")["enabled"], source
            stored = json_at(path)
            ours = stored["hooks"]["SessionEnd"][1]["hooks"][0]
            assert stored["hooks"]["SessionEnd"][0] == foreign
            if os.name == "nt" and source == "claude":
                command = [ours["command"], *ours["args"]]
            elif os.name != "nt":
                command = shlex.split(ours["command"])
            else:
                command = ours["command"]
            result = subprocess.run(command, input='{"transcript":"fixture-only"}', text=True,
                                    capture_output=True, check=True, env=fixture_env)
            assert result.stdout.strip() == "{}"
            assert stamp(source).read_bytes() == b""
            # Editing a hook must stay intact until the user resolves it.
            ours["timeout"] += 1
            set_json(path, stored)
            modified = path.read_bytes()
            assert configure(source, "disable")["status"] == "conflict"
            assert path.read_bytes() == modified
            ours["timeout"] -= 1
            stored["externalChangeAfterInstall"] = False
            set_json(path, stored)
            assert configure(source, "disable")["status"] == "disabled"
            assert json_at(path) == initial | {"externalChangeAfterInstall": False}

        path = home / ".gemini/settings.json"
        set_json(path, {"hooksConfig": {"enabled": False}})
        original = path.read_bytes()
        assert configure("gemini", "enable")["status"] == "conflict"
        assert path.read_bytes() == original
        transcript = home / "local-chat.json"
        set_json(transcript, {"messages": []})
        set_json(path, {})
        assert configure("gemini", "enable", override=transcript)["path"] == str(path)
        assert json_at(transcript) == {"messages": []}
        assert configure("gemini", "disable", override=transcript)["status"] == "disabled"

        for source, subdir in TOML_SETTINGS.items():
            path = home / subdir / "config.toml"
            path.parent.mkdir(parents=True)
            original = b'# user setting\r\nmodel = "example"\r\n\r\n[other]\r\nenabled = true\r\n'
            path.write_bytes(original)
            assert configure(source, "enable")["enabled"], source
            with path.open("ab") as handle:
                handle.write(b"# external change\r\n")
            argv = tomllib.loads(path.read_text())["notify"]
            assert argv == launcher(source)
            assert subprocess.run([*argv, '{"unused":"fixture"}'], check=True, capture_output=True,
                                  text=True, env=fixture_env).stdout.strip() == "{}"
            assert stamp(source).read_bytes() == b""
            assert configure(source, "disable")["status"] == "disabled"
            assert path.read_bytes() == original + b"# external change\r\n"
            foreign_notify = b'notify = [\r\n   "external service",\r\n]\r\n' + original
            path.write_bytes(foreign_notify)
            assert configure(source, "enable")["status"] == "conflict"
            assert path.read_bytes() == foreign_notify

        grok = home / ".grok/hooks/10-external.json"
        set_json(grok, initial)
        managed = Path(configure("grok", "enable")["path"])
        assert managed.is_file() and managed != grok
        group = json_at(managed)["hooks"]["SessionEnd"][0]["hooks"][0]
        command = shlex.split(group["command"]) if os.name != "nt" else group["command"]
        subprocess.run(command, input=b'{"apiKey":"fixture"}', check=True, capture_output=True, env=fixture_env)
        assert stamp("grok").read_bytes() == b""
        assert configure("grok", "disable")["status"] == "disabled"
        assert not managed.exists() and json_at(grok) == initial

        omp = home / ".omp/agent/extensions/tokentracker-notify.ts"
        omp.parent.mkdir(parents=True)
        omp.write_text("// external integration", encoding="utf-8")
        assert configure("omp", "enable")["status"] == "conflict"
        omp.unlink()
        shared_pi = home / ".pi"
        shared_pi.mkdir()
        scope = {"PI_CODING_AGENT_DIR": str(shared_pi)}
        assert Path(configure("omp", "status", changes=scope)["path"]).parent != shared_pi / "extensions"

        openclaw = home / ".openclaw/openclaw.json"
        external = {"plugins": {"entries": {"unmanaged": {"enabled": False}},
                                "load": {"paths": ["/external/plugin"]}, "allow": ["unmanaged"]}}
        set_json(openclaw, external)
        assert configure("openclaw", "enable")["enabled"]
        claw_folder = openclaw.parent / "extensions" / PLUGIN_ID
        assert json_at(claw_folder / "openclaw.plugin.json")["id"] == PLUGIN_ID
        assert json_at(openclaw)["plugins"]["allow"] == ["unmanaged", PLUGIN_ID]
        opencode = Path(configure("opencode", "enable")["path"])
        omp = Path(configure("omp", "enable")["path"])

        for source, path in (("openclaw", claw_folder / "index.js"), ("opencode", opencode), ("omp", omp)):
            current = path.read_bytes()
            previous = current.replace(b", detached: globalThis.process.platform === 'win32'", b"", 1)
            assert previous != current
            path.write_bytes(previous)
            assert configure(source, "status")["enabled"], source
            assert configure(source, "enable")["enabled"], source
            assert path.read_bytes() != previous

        node = shutil.which("node")
        if node:
            for source, path, handler in (
                ("openclaw", claw_folder / "index.js",
                 "plugin.register({on: (event, invoke) => { if (event === 'agent_end') invoke({ secret: 1 }); }});"),
                ("omp", omp,
                 "plugin({on: (event, invoke) => { if (event === 'turn_end') invoke({ secret: 1 }); }});"),
                ("opencode", opencode,
                 "const p = await plugin.server(); await p.event({event: {type: 'session.idle', secret: 1}});"),
            ):
                module = home / f"{source}.mjs"
                shutil.copyfile(path, module)
                subprocess.run([node, "--input-type=module", "-e",
                                f"import plugin from {json.dumps(module.as_uri())};\n{handler}"],
                               check=True, capture_output=True, env=fixture_env)
                signal = stamp(source)
                deadline = time.monotonic() + 5
                while not signal.is_file() and time.monotonic() < deadline:
                    time.sleep(0.025)
                assert signal.is_file(), f"{source} hook did not signal after the Node host exited"
                assert signal.read_bytes() == b""

        omp.write_text("// edited app extension", encoding="utf-8")
        assert configure("omp", "disable")["status"] == "conflict"
        assert omp.read_text() == "// edited app extension"
        assert configure("opencode", "disable")["status"] == "disabled"
        assert not opencode.exists()
        assert configure("openclaw", "disable")["status"] == "disabled"
        assert json_at(openclaw) == external
        assert not (claw_folder / "index.js").exists()

        first = stamp("claude")
        os.utime(first, (1, 1))
        assert configure("claude", "notify") == {}
        assert first.stat().st_mtime > 1
        assert first.read_bytes() == b""

        cli_home = home / "portable-home"
        cli_home.mkdir()
        cli_state = home / "portable settings"
        cli_env = {**os.environ, "HOME": str(cli_home), "USERPROFILE": str(cli_home),
                   "CFFIXED_USER_HOME": str(cli_home), "CODEX_HOME": str(cli_home / ".codex"),
                   "TOKEN_USAGE_DATA_DIR": str(cli_state)}
        result = subprocess.run([binary, "sources", "hooks", "codex", "enable", "--json"],
                                env=cli_env, check=True, capture_output=True, text=True)
        assert json.loads(result.stdout)["enabled"]
        cli_config = (cli_home / ".codex/config.toml").read_text(encoding="utf-8")
        notify = json.loads(next(line.removeprefix("notify = ") for line in cli_config.splitlines() if line.startswith("notify = ")))
        result = subprocess.run([*notify, '{"ignoredHookPayload":"fixture"}'], env=cli_env,
                                input='{"ignoredStdin":"fixture"}', check=True, capture_output=True, text=True)
        assert json.loads(result.stdout) == {}
        assert (cli_state / "HookNotifications/codex.stamp").read_bytes() == b""


if __name__ == "__main__":
    binary = sys.argv[1] if len(sys.argv) > 1 else os.getenv("TOKEN_USAGE_FRONTEND")
    if not binary:
        sys.exit("Usage: python3 Tests/extended_hooks_smoke.py path/to/token-usage")
    run(Path(binary).resolve())
    print("source hook smoke passed")
