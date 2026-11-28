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

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "remote"))
import extended_hooks as hooks


def run():
    with tempfile.TemporaryDirectory(prefix="usage-source-hooks-") as directory:
        home = Path(directory)
        env = {"TOKEN_USAGE_DATA_DIR": str(home / "usage store")}
        launcher_file = home / "launcher's script.py"
        launcher_file.write_text(
            "from pathlib import Path\nimport sys\nimport time\n"
            f"sys.path.insert(0, {str(Path(hooks.__file__).parent)!r})\n"
            "from extended_hooks import record_hook\n"
            "if sys.argv[3] in ('openclaw', 'opencode', 'omp'):\n"
            "    time.sleep(0.2)\n"
            f"record_hook(sys.argv[3], Path({str(home)!r}), {env!r})\n"
            "print('{}')\n", encoding="utf-8",
        )

        def launcher(source):
            return [sys.executable, str(launcher_file), "sources", "notify", source]

        def configure(source, action, override=None, changes=None):
            return hooks.configure(source, action, home, env | (changes or {}), launcher(source), override)

        def set_json(path, value):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(json.dumps(value), encoding="utf-8")

        def json_at(path):
            return json.loads(path.read_bytes())

        def stamp(source):
            return hooks.notification_directory(home, env) / f"{source}.stamp"

        for source in hooks.PROVIDERS:
            assert configure(source, "status")["status"] == "disabled", source
        assert set(home.iterdir()) == {launcher_file}
        assert configure("pi", "enable")["status"] == "unsupported"

        foreign = {"hooks": [{"type": "command", "command": "external-example", "timeout": 25}],
                   "matcher": "logout"}
        initial = {"existingSetting": {"key": "value"}, "hooks": {"SessionEnd": [foreign],
                                                                   "Notification": [foreign]}}
        for source, (subdir, _) in hooks.JSON_SETTINGS.items():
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
                                    capture_output=True, check=True)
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

        for source, (subdir, _) in hooks.TOML_SETTINGS.items():
            path = home / subdir / "config.toml"
            path.parent.mkdir(parents=True)
            original = b'# user setting\r\nmodel = "example"\r\n\r\n[other]\r\nenabled = true\r\n'
            path.write_bytes(original)
            assert configure(source, "enable")["enabled"], source
            with path.open("ab") as handle:
                handle.write(b"# external change\r\n")
            if hooks.tomllib:
                argv = hooks.tomllib.loads(path.read_text())["notify"]
                assert argv == launcher(source)
            else:
                argv = launcher(source)
            assert subprocess.run([*argv, '{"unused":"fixture"}'], check=True, capture_output=True,
                                  text=True).stdout.strip() == "{}"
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
        subprocess.run(command, input=b'{"apiKey":"fixture"}', check=True, capture_output=True)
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
        claw_folder = openclaw.parent / "extensions" / hooks.PLUGIN_ID
        assert json_at(claw_folder / "openclaw.plugin.json")["id"] == hooks.PLUGIN_ID
        assert json_at(openclaw)["plugins"]["allow"] == ["unmanaged", hooks.PLUGIN_ID]
        opencode = Path(configure("opencode", "enable")["path"])
        omp = Path(configure("omp", "enable")["path"])

        for source, path in (("openclaw", claw_folder / "index.js"), ("opencode", opencode), ("omp", omp)):
            previous = hooks._plugin(source, launcher(source), legacy=True)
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
                               check=True, capture_output=True)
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
        assert hooks.record_hook("claude", home, env).stat().st_mtime > 1
        assert first.read_bytes() == b""

        terminal = Path(hooks.__file__).with_name("token_usage.py")
        cli_home = home / "portable-home"
        cli_home.mkdir()
        cli_state = home / "portable settings"
        cli_env = {**os.environ, "HOME": str(cli_home), "USERPROFILE": str(cli_home),
                   "CFFIXED_USER_HOME": str(cli_home), "CODEX_HOME": str(cli_home / ".codex"),
                   "TOKEN_USAGE_DATA_DIR": str(cli_state)}
        result = subprocess.run([sys.executable, str(terminal), "sources", "hooks", "codex", "enable", "--json"],
                                env=cli_env, check=True, capture_output=True, text=True)
        assert json.loads(result.stdout)["enabled"]
        cli_config = (cli_home / ".codex/config.toml").read_text(encoding="utf-8")
        notify = json.loads(next(line.removeprefix("notify = ") for line in cli_config.splitlines() if line.startswith("notify = ")))
        result = subprocess.run([*notify, '{"ignoredHookPayload":"fixture"}'], env=cli_env,
                                input='{"ignoredStdin":"fixture"}', check=True, capture_output=True, text=True)
        assert json.loads(result.stdout) == {}
        assert (cli_state / "HookNotifications/codex.stamp").read_bytes() == b""


if __name__ == "__main__":
    run()
    print("source hook smoke passed")
