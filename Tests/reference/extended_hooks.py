"""Opt-in vendor lifecycle hooks that signal passive collection."""

import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import stat
import subprocess
import sys
import tempfile

try:
    import tomllib
except ImportError:
    tomllib = None


PROVIDERS = frozenset({
    "claude", "codex", "acode", "gemini", "opencode", "openclaw",
    "every-code", "codebuddy", "workbuddy", "workbuddy-ai", "grok", "omp",
})
JSON_SETTINGS = {
    "claude": (".claude", "CLAUDE_CONFIG_DIR"),
    "gemini": (".gemini", "GEMINI_HOME"),
    "codebuddy": (".codebuddy", "CODEBUDDY_HOME"),
    "workbuddy": (".workbuddy", "WORKBUDDY_HOME"),
    "workbuddy-ai": (".workbuddy-ai", "WORKBUDDY_AI_HOME"),
}
TOML_SETTINGS = {
    "codex": (".codex", "CODEX_HOME"),
    "acode": (".acode", "TOKENTRACKER_ACODE_HOME"),
    "every-code": (".code", "CODE_HOME"),
}
PLUGIN_ID = "clis-token-usage"
MARKER = f"Managed by {PLUGIN_ID}"


class HookConflict(Exception):
    """A setting cannot be safely modified."""


def _path(home, value):
    value = os.fspath(value)
    if value == "~":
        return home
    if value.startswith(("~/", "~\\")):
        return home / value[2:]
    path = Path(value)
    return path if path.is_absolute() else home / path


def notification_directory(home, env):
    home = Path(home)
    if env.get("TOKEN_USAGE_DATA_DIR"):
        return _path(home, env["TOKEN_USAGE_DATA_DIR"]) / "HookNotifications"
    if sys.platform == "darwin":
        return home / "Library" / "Application Support" / "CLI Token Usage" / "HookNotifications"
    if os.name == "nt":
        return _path(home, env.get("LOCALAPPDATA") or home) / "CLI Token Usage" / "HookNotifications"
    return _path(home, env.get("XDG_DATA_HOME") or home / ".local" / "share") / "cli-token-usage" / "HookNotifications"


def _native_hook(name, action, home, env, launcher=None, override=None):
    # Script-only SSH deployments can still be paired to older collectors.
    from token_usage_agent import rust_executable
    executable = rust_executable()
    if not executable:
        return None
    with executable.open("rb") as binary:
        if binary.read(2) == b"#!":
            return None
    fields = {"CLAUDE_CONFIG_DIR", "GEMINI_CLI_HOME", "GEMINI_HOME", "CODEBUDDY_CONFIG_DIR",
              "CODEBUDDY_HOME", "WORKBUDDY_HOME", "WORKBUDDY_AI_HOME", "CODEX_HOME", "TOKENTRACKER_ACODE_HOME",
              "CODE_HOME", "GROK_HOME", "OPENCODE_CONFIG_DIR", "XDG_CONFIG_HOME", "OMP_HOME", "PI_CONFIG_DIR",
              "PI_CODING_AGENT_DIR", "TOKENTRACKER_OMP_AGENT_DIR", "OMP_CODING_AGENT_DIR",
              "OPENCLAW_STATE_DIR", "OPENCLAW_CONFIG_PATH", "TOKEN_USAGE_DATA_DIR", "LOCALAPPDATA", "XDG_DATA_HOME"}
    request = {"id": name, "hook": action, "home": str(home),
               "environment": {k: str(v) for k, v in env.items() if k in fields and v}}
    if action == "enable" and launcher is not None:
        request["launcher"] = _argv(launcher)
    if override:
        request["path"] = str(override)
    result = subprocess.run([executable, "__source-hook"], input=json.dumps(request), capture_output=True, text=True)
    if result.returncode:
        raise ValueError(result.stderr.strip() or "The notification helper failed.")
    return json.loads(result.stdout)


def record_hook(name, home, env):
    """Touch the provider's private, empty stamp without consuming callback inputs."""
    if _native_hook(name, "notify", home, env) is not None:
        return notification_directory(home, env) / (name + ".stamp")
    if name not in PROVIDERS:
        raise ValueError("Unsupported source hook.")
    folder = notification_directory(home, env)
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    path = folder / (name + ".stamp")
    existing = path.lstat() if path.exists() or path.is_symlink() else None
    if existing and (not stat.S_ISREG(existing.st_mode) or existing.st_size):
        raise HookConflict("The hook notification is occupied by an unmanaged file.")
    fd = os.open(path, os.O_CREAT | os.O_WRONLY | getattr(os, "O_NOFOLLOW", 0), 0o600)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode) or os.fstat(fd).st_size:
            raise HookConflict("The hook notification is occupied by an unmanaged file.")
        if os.utime in os.supports_fd:
            os.utime(fd, None)
        else:
            os.utime(path, None)
    finally:
        os.close(fd)
    return path


def _settings_path(name, home, env, override):
    def folder(root, source=None):
        if not override:
            return _path(home, root)
        path = _path(home, override)
        if not path.is_dir() and (path.exists() or path.suffix in {".json", ".jsonl", ".toml", ".log", ".db", ".sqlite", ".js", ".ts"}):
            return _path(home, root)
        return path.parent if path.name == source else path

    def setting(root, filename, source=None):
        if override:
            path = _path(home, override)
            if path.name == filename and not path.is_dir():
                return path
        return folder(root, source) / filename

    if name in JSON_SETTINGS:
        default, variable = JSON_SETTINGS[name]
        root = env.get(variable) or default
        if name == "gemini" and env.get("GEMINI_CLI_HOME") and not env.get(variable):
            root = _path(home, env["GEMINI_CLI_HOME"]) / ".gemini"
        return setting(root, "settings.json", "tmp" if name == "gemini" else "projects")
    if name in TOML_SETTINGS:
        default, variable = TOML_SETTINGS[name]
        return setting(env.get(variable) or default, "config.toml", "sessions")
    if name == "grok":
        filename = f"99-{PLUGIN_ID}.json"
        if override:
            path = _path(home, override)
            if path.name == filename and not path.is_dir():
                return path
        root = folder(env.get("GROK_HOME") or ".grok", "sessions")
        return (root if root.name == "hooks" else root / "hooks") / filename
    if name == "opencode":
        root = folder(env.get("OPENCODE_CONFIG_DIR")
                      or _path(home, env.get("XDG_CONFIG_HOME") or ".config") / "opencode")
        if override and _path(home, override).name == f"{PLUGIN_ID}.js":
            return _path(home, override)
        directory = root if root.name in ("plugin", "plugins") else root / "plugins"
        alternate = root / "plugin"
        filename = f"{PLUGIN_ID}.js"
        if directory != root and ((alternate / filename).exists()
                                  or (alternate.is_dir() and not directory.exists())):
            directory = alternate
        return directory / filename
    if name == "omp":
        root = env.get("TOKENTRACKER_OMP_AGENT_DIR") or env.get("OMP_CODING_AGENT_DIR")
        if not root and not (home / ".pi").is_dir():
            root = env.get("PI_CODING_AGENT_DIR")
        root = folder(root or _path(home, env.get("OMP_HOME") or env.get("PI_CONFIG_DIR") or ".omp") / "agent", "sessions")
        if override and _path(home, override).name == f"{PLUGIN_ID}-notify.ts":
            return _path(home, override)
        directory = root if root.name == "extensions" else root / "extensions"
        return directory / f"{PLUGIN_ID}-notify.ts"
    root = _path(home, env.get("OPENCLAW_STATE_DIR") or ".openclaw")
    config = env.get("OPENCLAW_CONFIG_PATH")
    if override:
        return setting(root, "openclaw.json")
    return _path(home, config) if config else root / "openclaw.json"


def _read(path):
    try:
        metadata = path.lstat()
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(metadata.st_mode):
        raise HookConflict("The hook configuration path is not a regular file.")
    return path.read_bytes()


def _write(path, old, new):
    if old == new:
        return
    if _read(path) != old:
        raise HookConflict("The hook configuration changed during this operation. Retry after saving the other changes.")
    if new is None:
        path.unlink()
        return
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    mode = stat.S_IMODE(path.stat().st_mode) if old is not None else 0o600
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as handle:
            temporary = Path(handle.name)
            handle.write(new)
        temporary.chmod(mode)
        if _read(path) != old:
            raise HookConflict("The hook configuration changed during this operation. Retry after saving the other changes.")
        os.replace(temporary, path)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def _dump(value):
    return (json.dumps(value, indent=2, ensure_ascii=True, allow_nan=False) + "\n").encode("utf-8")


def _json(data):
    if data is None:
        return {}

    def unique(pairs):
        result = {}
        for name, value in pairs:
            if name in result:
                raise ValueError("duplicate property")
            result[name] = value
        return result

    def invalid_constant(_):
        raise ValueError("invalid JSON constant")

    try:
        result = json.loads(data, object_pairs_hook=unique, parse_constant=invalid_constant)
    except (UnicodeError, ValueError) as error:
        raise HookConflict("The hook configuration is not unambiguous JSON. It was left unchanged.") from error
    if not isinstance(result, dict):
        raise HookConflict("The hook configuration must be a JSON object.")
    return result


def _child(parent, key, kind):
    value = parent.get(key, kind())
    if not isinstance(value, kind):
        raise HookConflict("The existing hook settings have an incompatible structure.")
    return value


def _argv(launcher):
    if isinstance(launcher, str):
        if os.name == "nt":
            raise HookConflict("A Windows hook requires an executable and a separate argument list.")
        try:
            launcher = shlex.split(launcher)
        except ValueError as error:
            raise HookConflict("The hook launcher has invalid quoting.") from error
    if (not isinstance(launcher, (list, tuple)) or not launcher
            or any(not isinstance(item, str) or not item or any(c in item for c in "\x00\r\n")
                   for item in launcher)):
        raise HookConflict("The hook launcher must be a nonempty command and argument list.")
    if os.name == "nt" and Path(launcher[0]).suffix.lower() in (".bat", ".cmd"):
        raise HookConflict("A Windows hook requires an executable launcher.")
    return list(launcher)


def _command(argv):
    if os.name != "nt":
        return shlex.join(argv)
    if any(any(c in word for c in '%!"') for word in argv):
        raise HookConflict("The Windows launcher path contains unsupported shell characters.")
    # Node's Windows command hooks use cmd.exe. Put every argument inside quotes,
    # including executable paths and shell characters in otherwise unquoted words.
    return " ".join(subprocess.list2cmdline([word]) if re.search(r"\s", word) else f'"{word}"' for word in argv)


def _group(name, launcher):
    if name == "claude" and os.name == "nt":
        hook = {"type": "command", "command": launcher[0], "args": launcher[1:], "timeout": 10}
    else:
        hook = {"type": "command", "command": _command(launcher),
                "timeout": 10000 if name == "gemini" else 10}
    if name == "gemini":
        hook["name"] = PLUGIN_ID
    return {"hooks": [hook]}


def _json_hook(name, path, action, old_argv, argv, receipt):
    original = _read(path)
    config = _json(original)
    hooks = _child(config, "hooks", dict)
    entries = _child(hooks, "SessionEnd", list)
    expected = _group(name, old_argv) if old_argv else None
    own = expected is not None and expected in entries
    if expected is not None and entries.count(expected) > 1:
        raise HookConflict("Multiple identical hook entries exist. Resolve the duplicates before changing the hook.")
    if old_argv and not own and entries:
        for group in entries:
            for entry in group.get("hooks", []) if isinstance(group, dict) and isinstance(group.get("hooks"), list) else ():
                if isinstance(entry, dict) and (entry.get("name") == PLUGIN_ID
                                               or entry.get("command") == expected["hooks"][0]["command"]):
                    raise HookConflict("The installed hook was modified. The hook was left unchanged.")
    warning = None
    if config.get("disableAllHooks") is True or (
        name == "gemini" and isinstance(config.get("hooksConfig"), dict)
        and config["hooksConfig"].get("enabled") is False
    ):
        warning = "The provider's settings disable hooks. Passive collection remains available."
    if action == "status":
        return own, warning, []
    if action == "enable":
        if warning:
            raise HookConflict(warning)
        target = _group(name, argv)
        if not own and target in entries:
            raise HookConflict("An identical unmanaged hook already exists.")
        if own:
            entries[entries.index(expected)] = target
        else:
            entries.append(target)
        config["hooks"] = hooks
        hooks["SessionEnd"] = entries
    elif own:
        entries.remove(expected)
        if not entries and not receipt.get("hadEvent"):
            hooks.pop("SessionEnd")
        if not hooks and not receipt.get("hadHooks"):
            config.pop("hooks")
    else:
        return False, warning, []
    if action == "enable" and not old_argv:
        before = _json(original)
        receipt.update(hadConfig=original is not None, hadHooks="hooks" in before,
                       hadEvent="SessionEnd" in before.get("hooks", {}))
    updated = _dump(config) if config or receipt.get("hadConfig") else None
    return action == "enable", warning, [(path, original, updated)]


def _toml_block(name, argv, line_ending):
    # TOML basic strings support JSON's quotation and escape syntax, except
    # UTF-16 surrogate pairs. Emit normal Unicode characters instead.
    values = json.dumps(argv, ensure_ascii=False)
    return (f"# {MARKER} ({name}){line_ending}notify = {values}{line_ending}").encode("utf-8")


def _has_toml_notify(body):
    decoded = body.decode("utf-8-sig")
    if tomllib is not None:
        try:
            return "notify" in tomllib.loads(decoded)
        except ValueError as error:
            raise HookConflict("The existing TOML configuration is invalid. It was left unchanged.") from error
    # On Python 3.9/3.10 conservatively recognize the key on any line,
    # including quoted/escaped forms and dotted/table definitions.
    if re.search(r"""(?m)^\s*(?:\[\[?\s*)?(?:["']?notify["']?|"(?:[^"\\]|\\.)*\\[uU][^"]*")\s*(?:[.\]=])""", decoded):
        return True
    return False


def _toml_hook(name, path, action, old_argv, argv, receipt):
    original = _read(path)
    data = original or b""
    bom = b"\xef\xbb\xbf" if data.startswith(b"\xef\xbb\xbf") else b""
    body = data[len(bom):]
    line_ending = "\r\n" if b"\r\n" in body else "\n"
    blocks = [_toml_block(name, old_argv, ending) for ending in ("\n", "\r\n")] if old_argv else []
    matches = [block for block in blocks if body.count(block) == 1 and (body.startswith(block) or b"\n" + block in body)]
    existing = matches[0] if len(matches) == 1 else None
    if existing is None and (_has_toml_notify(body) or f"# {MARKER} ({name})".encode() in body):
        raise HookConflict("The TOML notify setting is already in use or has been modified.")
    if action == "status":
        return existing is not None, None, []
    if action == "enable":
        replacement = _toml_block(name, argv, line_ending)
        if not old_argv:
            receipt["hadConfig"] = original is not None
        updated = body.replace(existing, replacement, 1) if existing is not None else replacement + body
    elif existing is not None:
        updated = body.replace(existing, b"", 1)
    else:
        return False, None, []
    result = bom + updated
    return action == "enable", None, [(path, original, result if result or receipt.get("hadConfig") else None)]


def _js_runner(argv, *, legacy=False):
    command = json.dumps(argv, ensure_ascii=True)
    # On Windows libuv's non-detached job exits with the Node host, even when the child is unreferenced.
    detach = "" if legacy else ", detached: globalThis.process.platform === 'win32'"
    return f"""import {{ spawn }} from 'node:child_process';
const [executable, ...args] = {command};
let lastSignal = 0;
function signal() {{
  const now = Date.now();
  if (now - lastSignal < 2500) return;
  lastSignal = now;
  try {{
    const process = spawn(executable, args, {{ stdio: 'ignore', windowsHide: true{detach} }});
    process.on('error', () => {{}});
    process.unref();
  }} catch {{}}
}}
"""


def _plugin(name, launcher, *, legacy=False):
    js = f"// {MARKER}\n" + _js_runner(launcher, legacy=legacy)
    if name == "omp":
        js += """export default function usage(pi) {
  pi.on('turn_end', signal);
  pi.on('session_shutdown', signal);
}
"""
    elif name == "opencode":
        js += """async function server() {
  return { event: async ({ event }) => {
    if (event?.type === 'session.idle' || event?.type === 'session.updated') signal();
  } };
}
export const CliTokenUsage = server;
export default { id: 'clis-token-usage', server, setup: async () => {} };
"""
    else:
        js += """export default {
  id: 'clis-token-usage',
  register(api) {
    api.on('agent_end', signal);
  },
};
"""
    return js.encode("utf-8")


def _standalone(name, path, action, old_argv, argv, receipt):
    def content(command, *, legacy=False):
        if name == "grok":
            return _dump({"hooks": {"SessionEnd": [_group(name, command)]}})
        return _plugin(name, command, legacy=legacy)

    original = _read(path)
    if original is not None and (old_argv is None or original not in (content(old_argv), content(old_argv, legacy=True))):
        raise HookConflict("A file already occupies this hook path or the installed hook was modified.")
    if name == "omp" and action != "disable" and original is None:
        candidates = ("tokentracker-notify.ts", "tokentracker-notify.js", f"{PLUGIN_ID}-notify.js")
        if any((path.parent / candidate).exists() or (path.parent / candidate).is_symlink() for candidate in candidates):
            raise HookConflict("An existing pi/oh-my-pi usage extension was left unchanged.")
    if action == "status":
        warning = "Live notifications require a version of OpenCode with the v1 event API." if name == "opencode" else None
        return original is not None, warning, []
    updated = content(argv) if action == "enable" else None
    warning = "Live notifications require a version of OpenCode with the v1 event API." if name == "opencode" else None
    return action == "enable", warning, [(path, original, updated)]


def _openclaw(path, action, old_argv, argv, receipt):
    # Explicit load paths keep the locally generated plugin independent of
    # OpenClaw's package registry and work regardless of discovery settings.
    folder = path.parent / "extensions" / PLUGIN_ID
    manifest = _dump({"id": PLUGIN_ID, "name": "CLI Token Usage", "configSchema": {
        "type": "object", "properties": {}, "additionalProperties": False,
    }})
    package = _dump({"name": PLUGIN_ID, "version": "1.0.0", "type": "module",
                     "openclaw": {"extensions": ["./index.js"]}})
    original = _read(path)
    config = _json(original)
    plugins = _child(config, "plugins", dict)
    entries = _child(plugins, "entries", dict)
    loading = _child(plugins, "load", dict)
    paths = _child(loading, "paths", list)
    allow = _child(plugins, "allow", list)
    deny = _child(plugins, "deny", list)
    location = str(folder)
    installed = old_argv is not None
    expected_entry = {"enabled": True}
    if PLUGIN_ID in entries and (not installed or entries[PLUGIN_ID] != expected_entry):
        raise HookConflict("The OpenClaw plugin entry is unmanaged or was modified.")
    if location in paths and (not installed or paths.count(location) > 1):
        raise HookConflict("The OpenClaw plugin path is already registered by another entry.")
    if PLUGIN_ID in allow and (not installed or allow.count(PLUGIN_ID) > 1):
        raise HookConflict("The OpenClaw plugin ID is already allowlisted by another entry.")
    warning = None
    if plugins.get("enabled") is False or PLUGIN_ID in deny:
        warning = "OpenClaw's plugin policy disables this hook. Passive collection remains available."
    elif "allow" in plugins and installed and PLUGIN_ID not in allow:
        warning = "OpenClaw's allowlist omits this hook. Passive collection remains available."
    plans = []
    for filename, before, after in (
        ("openclaw.plugin.json", (manifest,), manifest),
        ("package.json", (package,), package),
        ("index.js", (_plugin("openclaw", old_argv), _plugin("openclaw", old_argv, legacy=True)) if installed else (),
         _plugin("openclaw", argv) if argv else None),
    ):
        file = folder / filename
        old = _read(file)
        if old is not None and (not installed or old not in before):
            raise HookConflict("An OpenClaw plugin file is unmanaged or was modified.")
        plans.append((file, old, after if action == "enable" else None))
    complete = installed and all(old is not None for _, old, _ in plans) and PLUGIN_ID in entries and location in paths
    if action == "status":
        return complete, warning, []
    if action == "enable":
        if warning and (plugins.get("enabled") is False or PLUGIN_ID in deny):
            raise HookConflict(warning)
        if not installed:
            receipt.update(hadConfig=original is not None, hadPlugins="plugins" in config,
                           hadEntries="entries" in plugins, hadLoad="load" in plugins, hadPaths="paths" in loading)
        if location not in paths:
            paths.append(location)
        if "allow" in plugins and PLUGIN_ID not in allow:
            allow.append(PLUGIN_ID)
        entries[PLUGIN_ID] = expected_entry
        loading["paths"] = paths
        plugins.update(entries=entries, load=loading)
        config["plugins"] = plugins
        warning = None
    elif installed:
        entries.pop(PLUGIN_ID, None)
        if location in paths:
            paths.remove(location)
        if PLUGIN_ID in allow:
            allow.remove(PLUGIN_ID)
        if not entries and not receipt.get("hadEntries"):
            plugins.pop("entries", None)
        if not paths and not receipt.get("hadPaths"):
            loading.pop("paths", None)
        if not loading and not receipt.get("hadLoad"):
            plugins.pop("load", None)
        if not plugins and not receipt.get("hadPlugins"):
            config.pop("plugins", None)
    else:
        return False, None, []
    updated = _dump(config) if config or receipt.get("hadConfig") else None
    config_change = (path, original, updated)
    return action == "enable", warning, plans + [config_change] if action == "enable" else [config_change] + plans


def _settings_change(name, path, action, old_argv, argv, receipt):
    if name in JSON_SETTINGS:
        return _json_hook(name, path, action, old_argv, argv, receipt)
    if name in TOML_SETTINGS:
        return _toml_hook(name, path, action, old_argv, argv, receipt)
    if name == "openclaw":
        return _openclaw(path, action, old_argv, argv, receipt)
    return _standalone(name, path, action, old_argv, argv, receipt)


def _configure(name, action, path, owner, launcher):
    original = _read(owner)
    receipt = _json(original)
    old_argv = _argv(receipt["launcher"]) if "launcher" in receipt else None
    argv = _argv(launcher) if action == "enable" else None
    enabled, warning, plans = _settings_change(name, path, action, old_argv, argv, receipt)
    if action != "status":
        if action == "enable":
            receipt["launcher"] = argv
        target = _dump(receipt) if action == "enable" else None
        changes = [(owner, original, target), *plans] if action == "enable" else [*plans, (owner, original, target)]
        completed = []
        try:
            for entry, before, after in changes:
                _write(entry, before, after)
                completed.append((entry, before, after))
        except (OSError, HookConflict):
            for entry, before, after in reversed(completed):
                try:
                    _write(entry, after, before)
                except (OSError, HookConflict):
                    # Preserve concurrent vendor changes and leave the next
                    # operation to re-read the configuration.
                    pass
            raise
    return enabled, warning


def configure(name, action, home, env, launcher=None, override=None):
    """Read, install, or remove an app-owned hook. The launcher is an argv or POSIX command."""
    if action not in {"status", "enable", "disable"}:
        raise ValueError("Unsupported source hook action.")
    try:
        native = _native_hook(name, action, home, env, launcher, override)
    except HookConflict as error:
        return {"provider": name, "enabled": False, "status": "conflict", "message": str(error)}
    if native is not None:
        return native
    if name not in PROVIDERS:
        return {"provider": name, "enabled": False, "status": "unsupported",
                "message": "This source uses passive collection."}
    home = Path(home)
    path = _settings_path(name, home, env, override)
    key = hashlib.sha256(os.fsencode(os.path.abspath(path))).hexdigest()[:24]
    owner = notification_directory(home, env).parent / "HookOwners" / f"{name}-{key}.json"
    result = {"provider": name, "path": str(path)}
    try:
        enabled, warning = _configure(name, action, path, owner, launcher)
        result.update(enabled=enabled, status="enabled" if enabled else "disabled")
        if warning:
            result["message"] = warning
    except HookConflict as error:
        result.update(enabled=False, status="conflict", message=str(error))
    except (OSError, UnicodeError, ValueError):
        result.update(enabled=False, status="conflict",
                      message="The hook settings could not be read or saved. Check the configuration path and its permissions.")
    return result
