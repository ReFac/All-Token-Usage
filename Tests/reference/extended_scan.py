"""Batch interface shared by the native client, portable CLI and SSH worker."""
import json
import os
from pathlib import Path
import plistlib
import shutil
import sys
import subprocess
from xml.parsers.expat import ExpatError

import extended_hooks
import extended_logs
import extended_sqlite
import token_usage_agent as agent

TOOLS = extended_logs.TOOLS | set(extended_sqlite.IDS)

# Standalone commands with distinctive names. Generic commands such as q,
# code, coder, dsh, and goose have unrelated implementations on PATH.
COMMANDS = {
    **extended_logs.EXES,
    "every-code": (), "kiro": ("kiro-cli",), "dsh": ("deepseek-harness",),
    "opensquilla": ("opensquilla",), "hermes": ("hermes-agent",), "copilot": ("copilot",),
    "kilo-cli": ("kilo", "kilo-cli"), "mimo": ("mimo-code", "mimocode"),
    "qoder": ("qodercli",), "qoder-cn": ("qodercn", "qodercn-cli"),
    "unsloth": ("unsloth-studio",), "devin": ("devin",),
    "claude-science": ("claude-science",),
}
DESKTOP_NAMES = {
    "kiro": ("Kiro", "Kiro CLI"), "opensquilla": ("OpenSquilla",),
    "openclaw": ("OpenClaw",), "codebuddy": ("CodeBuddy", "CodeBuddy IDE"),
    "workbuddy": ("WorkBuddy",), "workbuddy-ai": ("WorkBuddy AI",),
    "craft": ("Craft Agents", "Craft Agent"), "zed": ("Zed",),
    "goose": ("Goose",), "qoder": ("Qoder",), "qoder-cn": ("Qoder CN", "QoderCN"),
    "lmstudio": ("LM Studio",), "unsloth": ("Unsloth Studio",),
    "anythingllm": ("AnythingLLM", "AnythingLLM Desktop"), "trae": ("TRAE",),
    "trae-cn": ("TRAE CN", "TRAE Work CN"),
}
EXTENSIONS = {
    "copilot-chat": "github.copilot-chat", "kilocode": "kilocode.kilo-code",
    "roocode": "rooveterinaryinc.roo-cline",
}
CONFIGURATION_MARKERS = {
    "openclaw": "openclaw.json", "gemini": "settings.json", "kiro": "settings", "craft": "config.json",
    "acode": "config.toml", "codebuddy": "settings.json", "workbuddy": "settings.json", "workbuddy-ai": "settings.json",
    "every-code": "config.toml",
}


def _path(home, value):
    if value.startswith(("~/", "~\\")):
        return home / value[2:]
    path = Path(value)
    return path if path.is_absolute() else home / path


def _source_environment(name, home, environment):
    home = Path(home)
    updates = {}
    if name == "codebuddy":
        root = environment.get("CODEBUDDY_CONFIG_DIR") or environment.get("CODEBUDDY_HOME")
        if root:
            updates = {"CODEBUDDY_CONFIG_DIR": root, "CODEBUDDY_HOME": root}
    elif name == "gemini" and environment.get("GEMINI_CLI_HOME") and not environment.get("GEMINI_HOME"):
        updates["GEMINI_HOME"] = str(_path(home, environment["GEMINI_CLI_HOME"]) / ".gemini")
    elif name == "omp" and not environment.get("TOKENTRACKER_OMP_AGENT_DIR"):
        root = environment.get("OMP_CODING_AGENT_DIR")
        if not root and not (home / ".pi").is_dir():
            root = environment.get("PI_CODING_AGENT_DIR")
        if not root:
            base = environment.get("OMP_HOME") or environment.get("PI_CONFIG_DIR")
            if base:
                root = str(_path(home, base) / "agent")
        if root:
            updates["TOKENTRACKER_OMP_AGENT_DIR"] = root
    if updates:
        return {**environment, **updates}
    return environment


def _has_configuration(name, home, environment, override):
    marker = CONFIGURATION_MARKERS.get(name)
    return marker is not None and (extended_logs.source_root(name, home, environment, override) / marker).exists()


def _which_path(home, environment):
    # Ignore relative PATH entries, including an empty entry for the current
    # work directory. The collector may run in an unrelated checkout.
    roots = [Path(part) for part in environment.get("PATH", "").split(os.pathsep)
             if part and Path(part).is_absolute()]
    roots.extend(home / base for base in (".local/bin", ".bun/bin", ".npm-global/bin", "bin"))
    if sys.platform == "darwin":
        roots.extend(Path(base) for base in ("/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"))
    if os.name == "nt":
        roaming = _path(home, environment.get("APPDATA", "AppData/Roaming"))
        roots.append(roaming / "npm")
    return os.pathsep.join(dict.fromkeys(map(str, roots)))


def _command_on_path(command, path):
    found = shutil.which(command, path=path)
    return Path(found) if found and Path(found).is_absolute() else None


def _package_manifest(path):
    try:
        with path.open("rb") as stream:
            package = json.loads(stream.read(128 * 1024))
        if isinstance(package, dict):
            return package
    except (OSError, ValueError):
        pass
    return {}


def _every_code(path):
    manifests = set()
    for command in ("code", "coder"):
        executable = _command_on_path(command, path)
        if executable:
            manifests.add(executable.parent / "node_modules/@just-every/code/package.json")
            try:
                resolved = executable.resolve()
            except (OSError, RuntimeError):
                continue
            for parent in tuple(resolved.parents)[:4]:
                if parent.name.casefold() == "code" and parent.parent.name.casefold() == "@just-every":
                    manifests.add(parent / "package.json")
    return any(_package_manifest(manifest).get("name") == "@just-every/code" for manifest in manifests)


def _mach_bundle(path):
    try:
        with (path / "Contents/Info.plist").open("rb") as handle:
            metadata = plistlib.loads(handle.read(128 * 1024))
        name = metadata.get("CFBundleExecutable") if isinstance(metadata, dict) else None
        if not isinstance(name, str) or not name or name in (".", "..") or any(c in name for c in "/\\"):
            return False
        executable = path / "Contents/MacOS" / name
        return executable.is_file() and os.access(executable, os.X_OK)
    except (OSError, ValueError, OverflowError, plistlib.InvalidFileException, ExpatError):
        return False


def _entries(folder):
    try:
        yield from folder.iterdir()
    except OSError:
        return


class InstallationDiscovery:
    def __init__(self, home, environment):
        self.home = home
        self.environment = environment
        self.path = _which_path(home, environment)
        self.apps = None
        self.extensions = None

    def _applications(self):
        if self.apps is None:
            self.apps = {}
            if sys.platform == "darwin":
                folders = (self.home / "Applications", Path("/Applications"))
            elif os.name == "nt":
                folders = [_path(self.home, self.environment.get("LOCALAPPDATA", "AppData/Local")) / "Programs"]
                for name in ("ProgramFiles", "ProgramFiles(x86)"):
                    root = self.environment.get(name)
                    if root and Path(root).is_absolute():
                        folders.append(Path(root))
            else:
                folders = ()
            for folder in folders:
                for child in _entries(folder):
                    self.apps.setdefault(child.name.casefold(), []).append(child)
        return self.apps

    def _extension_packages(self):
        if self.extensions is None:
            self.extensions = set()
            for folder in (".vscode", ".vscode-insiders", ".vscode-server", ".cursor", ".windsurf", ".vscode-oss"):
                for package in _entries(self.home / folder / "extensions"):
                    label = package.name.casefold()
                    if any(label == identity or label.startswith(identity + "-") for identity in EXTENSIONS.values()):
                        metadata = _package_manifest(package / "package.json")
                        identity = f"{metadata.get('publisher')}.{metadata.get('name')}".casefold()
                        if label == identity or label.startswith(identity + "-"):
                            self.extensions.add(identity)
        return self.extensions

    def has(self, name):
        if name == "every-code":
            return _every_code(self.path)
        if any(_command_on_path(command, self.path) for command in COMMANDS.get(name, ())):
            return True
        extension = EXTENSIONS.get(name)
        if extension and extension in self._extension_packages():
            return True
        names = DESKTOP_NAMES.get(name)
        if not names:
            return False
        applications = self._applications()
        if sys.platform == "darwin":
            return any(_mach_bundle(app) for label in names for app in applications.get(label.casefold() + ".app", ()))
        if os.name == "nt":
            return any(any(file.name.casefold() == label.casefold() + ".exe" and file.is_file() for file in _entries(app))
                       for label in names for app in applications.get(label.casefold(), ()))
        return False


def scan(name, home, environment, override=None):
    module = extended_sqlite if name in extended_sqlite.IDS else extended_logs
    return module.scan(name, home, _source_environment(name, home, environment), override)


def detect(name, home, environment, override=None):
    module = extended_sqlite if name in extended_sqlite.IDS else extended_logs
    home = Path(home)
    env = _source_environment(name, home, environment)
    return InstallationDiscovery(home, env).has(name) or module.detect(name, home, env, override)


def _native_readings(home, env, sources):
    """Let an installed Rust collector discover, read and deduplicate the requested sources together."""
    executable = agent.rust_executable()
    specs = [spec for spec in sources if spec["id"] in TOOLS]
    if not executable or not specs:
        return {}
    private = extended_sqlite.TRAE_PROCESS_ENVIRONMENT
    request = {"home": str(home), "environment": {k: v for k, v in env.items() if k not in private},
               "platform": sys.platform, "sources": specs}
    child_env = {k: v for k, v in os.environ.items() if k not in private}
    reading = {spec["id"] for spec in specs if spec.get("read", True)}
    allowed = set()
    if "trae" in reading:
        allowed.add(extended_sqlite.TRAE_KEY)
    if "trae-cn" in reading:
        allowed.update((extended_sqlite.TRAE_CN_TOKEN, extended_sqlite.TRAE_CN_MEMBER))
    child_env.update({k: env[k] for k in allowed if k in env})
    try:
        reply = subprocess.run([executable, "__scan-extended"], input=json.dumps(request).encode(),
                               capture_output=True, timeout=100, check=True, env=child_env)
        data = json.loads(reply.stdout)
        if isinstance(data, dict):
            return {key: row for key, row in data.items() if isinstance(row, dict)
                    and row.get("provider") == key and isinstance(row.get("records"), list)}
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    # Older releases and script-only SSH deployments can service the same protocol.
    return {}


def batch(data):
    home = Path(data["home"])
    env = data.get("environment") or {}
    if "hook" in data:
        name = data["id"]
        return extended_hooks.configure(name, data["hook"], home, _source_environment(name, home, env),
                                        data["launcher"], data.get("path"))
    result = _native_readings(home, env, data["sources"])
    discovery = InstallationDiscovery(home, env)
    for spec in data["sources"]:
        name, path = spec["id"], spec.get("path")
        if name not in TOOLS or name in result:
            continue
        try:
            module = extended_sqlite if name in extended_sqlite.IDS else extended_logs
            source_env = _source_environment(name, home, env)
            reading = spec.get("read", True)
            entries, files, failures, note = module.scan(name, home, source_env, path) if reading else ([], 0, 0, None)
            if name == "dots" and reading:
                # pi and Dots share the same files. Plain pi traffic is not
                # evidence of a Dots installation or source.
                detected = bool(entries)
                if not detected:
                    files, failures = 0, 0
            else:
                detected = bool(files) or discovery.has(name) or _has_configuration(name, home, source_env, path)
                if not detected and not spec.get("installedOnly") and (not reading or name in extended_sqlite.EXPORT_ONLY):
                    detected = module.detect(name, home, source_env, path)
            row = {"provider": name, "detected": detected, "files": files, "failures": failures,
                   "records": entries, "note": note}
            if name in ("qoder", "qoder-cn") and spec.get("quota"):
                row["quota"] = extended_sqlite.qoder_quota(name, home, source_env, path)
            result[name] = row
        except (OSError, ValueError, TypeError, KeyError):
            result[name] = {"provider": name, "detected": False, "files": 0, "failures": 1, "records": [],
                            "note": "Could not read the configured usage source."}
    return result


if __name__ == "__main__":
    payload = json.load(sys.stdin)
    private = extended_sqlite.TRAE_PROCESS_ENVIRONMENT
    environment = {key: value for key, value in (payload.get("environment") or {}).items() if key not in private}
    environment.update({key: os.environ[key] for key in private if key in os.environ})
    payload["environment"] = environment
    json.dump(batch(payload), sys.stdout, ensure_ascii=True, separators=(",", ":"))
