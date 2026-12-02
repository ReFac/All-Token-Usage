"""Read explicit usage metadata from additional coding tools, with read-only SQLite.

Source formats were reviewed against TokenTracker c638d187a3774754bcac824fcaee28bd9de86cb1
(MIT, https://github.com/xiufengsun/TokenTracker). This module does not start the
upstream tracker, change tool configuration, or read service credentials.
"""

import contextlib
import datetime as dt
import hashlib
import json
import math
import os
from pathlib import Path, PureWindowsPath
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
from urllib import request


IDS = frozenset({
    "hermes", "opensquilla", "copilot", "copilot-chat", "kilo-cli", "mimo", "dumate",
    "qoder", "qoder-cn", "zed", "goose", "unsloth", "anythingllm", "devin",
    "claude-science", "kilocode", "roocode", "trae", "trae-cn", "kiro",
})
EXPORT_ONLY = frozenset({"trae", "trae-cn"})
TRAE_DB_SUFFIXES = frozenset({".db", ".sqlite", ".sqlite3"})
TRAE_EXPORT_SUFFIXES = frozenset({".json", ".jsonl", ".ndjson"})
TRAE_KEY = "TOKENTRACKER_TRAE_SQLCIPHER_KEY"
TRAE_CN_TOKEN = "TOKEN_USAGE_TRAE_CN_ACCESS_TOKEN"
TRAE_CN_MEMBER = "TOKEN_USAGE_TRAE_CN_MEMBER_ID"
TRAE_PROCESS_ENVIRONMENT = frozenset({TRAE_KEY, TRAE_CN_TOKEN, TRAE_CN_MEMBER})
TRAE_CN_URL = "https://console.enterprise.trae.cn/openapi/v1/statistics/user_usage_detail"
WSL_IDS = frozenset({"devin", "claude-science", "kiro", "hermes", "opensquilla", "copilot", "copilot-chat", "goose"})
EXPORT_NOTE = "Import an authorized usage export with explicit conversation, model, and token fields."
MISSING_SESSION_NOTE = "Rows without a vendor conversation ID are omitted from conversation usage."


def _at(home, raw):
    path = Path(raw)
    if raw.startswith(("~/", "~\\")):
        return home / raw[2:]
    return path if path.is_absolute() else home / path


def _path(environment, home, key, default):
    raw = environment.get(key)
    return _at(home, raw) if raw else default


def _first_path(environment, home, keys, default):
    return next((_at(home, environment[key]) for key in keys if environment.get(key)), default)


def _matches(root, pattern):
    yield from sorted(root.glob(pattern))


def _trae_db_targets(home, env, desktop, override):
    selected = env.get("TOKENTRACKER_TRAE_DB")
    direct = override or (_at(home, selected) if selected else None)
    if direct is not None and not direct.is_dir():
        if direct.suffix.lower() in TRAE_DB_SUFFIXES:
            yield direct
        return
    folders = [direct] if direct else [_at(home, env["TOKENTRACKER_TRAE_HOME"])] if env.get("TOKENTRACKER_TRAE_HOME") \
        else [desktop / "Trae", desktop / "TRAE SOLO"]
    for folder in folders:
        for module in ("ai-agent", "ai-chat"):
            candidate = folder / "ModularData" / module / "database.db"
            if candidate.is_file():
                yield candidate
                break


def _targets(name, home, env, override, platform=None):
    platform = sys.platform if platform is None else platform
    data = _path(env, home, "XDG_DATA_HOME", home / ".local/share")
    config = _path(env, home, "XDG_CONFIG_HOME", home / ".config")
    support = home / "Library/Application Support"
    roaming = _path(env, home, "APPDATA", home / "AppData/Roaming")
    local_app = _path(env, home, "LOCALAPPDATA", home / "AppData/Local")
    desktop = support if platform == "darwin" else roaming if platform == "win32" else config
    explicit = _at(home, str(override)) if override else None
    if name in EXPORT_ONLY:
        if explicit and explicit.is_file() and explicit.suffix.lower() in TRAE_EXPORT_SUFFIXES:
            yield explicit
        elif explicit and explicit.is_dir():
            for suffix in sorted(TRAE_EXPORT_SUFFIXES):
                yield from _matches(explicit, "*" + suffix)
        if name == "trae" and env.get(TRAE_KEY):
            yield from _trae_db_targets(home, env, desktop, explicit)
        return
    if explicit and explicit.is_file():
        yield explicit
        return
    if name in ("kilocode", "roocode"):
        if explicit:
            yield from _matches(explicit, "**/ui_messages.json")
            return
        extension = "kilocode.kilo-code" if name == "kilocode" else "rooveterinaryinc.roo-cline"
        if name == "kilocode" and env.get("TOKENTRACKER_KILOCODE_ROOTS"):
            apps = [_at(home, root) for root in env["TOKENTRACKER_KILOCODE_ROOTS"].split(os.pathsep) if root]
        else:
            apps = [desktop / app for app in ("Code", "Code - Insiders", "Cursor", "CodeBuddy", "Windsurf",
                                               "VSCodium", "Trae", "Trae CN")]
        for app in apps:
            yield from _matches(app / "User/globalStorage" / extension / "tasks", "*/ui_messages.json")
        return
    if name == "copilot-chat":
        if explicit:
            yield from _matches(explicit, "**/*.jsonl")
            return
        if env.get("COPILOT_OTEL_FILE_EXPORTER_PATH"):
            yield _at(home, env["COPILOT_OTEL_FILE_EXPORTER_PATH"])
        copilot = _path(env, home, "COPILOT_HOME", home / ".copilot")
        yield from _matches(copilot / "otel", "**/*.jsonl")
        yield from _matches(home / ".copilot-otel", "**/*.jsonl")
        return

    if explicit:
        yield from _matches(explicit, "*.db")
        yield from _matches(explicit, "*.sqlite")
        yield from _matches(explicit, "*.sqlite3")
        if name == "kiro":
            yield from _kiro_files(explicit)
        return
    if name == "hermes":
        yield _path(env, home, "HERMES_HOME", home / ".hermes") / "state.db"
    elif name == "opensquilla":
        if env.get("TOKENTRACKER_OPENSQUILLA_DB"):
            yield _at(home, env["TOKENTRACKER_OPENSQUILLA_DB"])
        elif env.get("OPENSQUILLA_GATEWAY_STATE_DIR"):
            yield _at(home, env["OPENSQUILLA_GATEWAY_STATE_DIR"]) / "sessions.db"
        elif env.get("OPENSQUILLA_STATE_DIR"):
            yield _at(home, env["OPENSQUILLA_STATE_DIR"]) / "state/sessions.db"
        else:
            profile = env.get("OPENSQUILLA_PROFILE")
            if env.get("OPENSQUILLA_HOME") or profile:
                profile = profile or "default"
                if re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}", profile):
                    root = _path(env, home, "OPENSQUILLA_HOME", home / ".opensquilla/profiles")
                    yield root / profile / "state/sessions.db"
            else:
                yield home / ".opensquilla/state/sessions.db"
                yield desktop / "@opensquilla/desktop-electron/opensquilla/state/sessions.db"
    elif name == "copilot":
        copilot = _path(env, home, "COPILOT_HOME", home / ".copilot")
        yield _path(env, home, "TOKENTRACKER_COPILOT_SESSION_STORE_DB", copilot / "session-store.db")
        yield _path(env, home, "TOKENTRACKER_COPILOT_APP_DB", copilot / "data.db")
    elif name in ("kilo-cli", "mimo", "dumate"):
        if name == "kilo-cli":
            base = roaming if platform == "win32" else data
            yield _path(env, home, "KILO_DB", base / "kilo/kilo.db")
        elif name == "mimo":
            yield _path(env, home, "TOKENTRACKER_MIMO_DB", data / "mimocode/mimocode.db")
        else:
            root = _path(env, home, "TOKENTRACKER_DUMATE_HOME", desktop / "qianfan-desktop-app/qianfan_desk_xdg")
            yield from _matches(root, "**/data/opencode/opencode.db")
    elif name in ("qoder", "qoder-cn"):
        prefix = "QODER_CN" if name == "qoder-cn" else "QODER"
        parent = _path(env, home, prefix + "_HOME", desktop / ("QoderCN" if name == "qoder-cn" else "Qoder"))
        yield _path(env, home, prefix + "_DB_PATH", parent / "SharedClientCache/cache/db/local.db")
    elif name == "zed":
        default = local_app / "Zed/threads/threads.db" if platform == "win32" else desktop / "Zed/threads/threads.db" \
            if platform == "darwin" else data / "zed/threads/threads.db"
        yield _path(env, home, "TOKENTRACKER_ZED_DB", default)
    elif name == "goose":
        root = _path(env, home, "GOOSE_PATH_ROOT", data)
        default = root / "data/sessions/sessions.db" if env.get("GOOSE_PATH_ROOT") else desktop / "goose/sessions/sessions.db"
        yield _path(env, home, "TOKENTRACKER_GOOSE_DB", default)
        if not env.get("TOKENTRACKER_GOOSE_DB") and not env.get("GOOSE_PATH_ROOT"):
            yield data / "goose/sessions/sessions.db"
            yield data / "Block/goose/sessions/sessions.db"
    elif name == "unsloth":
        studio = _path(env, home, "UNSLOTH_STUDIO_HOME", home / ".unsloth/studio")
        yield _path(env, home, "TOKENTRACKER_UNSLOTH_DB", studio / "studio.db")
    elif name == "anythingllm":
        yield _path(env, home, "TOKENTRACKER_ANYTHINGLLM_DB", desktop / "anythingllm-desktop/storage/anythingllm.db")
    elif name == "devin":
        yield _path(env, home, "TOKENTRACKER_DEVIN_DB", data / "devin/cli/sessions.db")
    elif name == "claude-science":
        if env.get("CLAUDE_SCIENCE_DB_PATH"):
            yield _at(home, env["CLAUDE_SCIENCE_DB_PATH"])
        else:
            root = _path(env, home, "CLAUDE_SCIENCE_HOME", home / ".claude-science")
            for filename in ("operon-cli.db", "operon.db"):
                yield root / filename
                yield from _matches(root / "orgs", "*/" + filename)
    elif name == "kiro":
        extension = desktop / "Kiro/User/globalStorage/kiro.kiroagent"
        yield _path(env, home, "KIRO_DB_PATH", extension / "dev_data/devdata.sqlite")
        cli_root = local_app if platform == "win32" else support if platform == "darwin" else data
        yield _path(env, home, "KIRO_CLI_DB_PATH", cli_root / "kiro-cli/data.sqlite3")
        kiro_home = _path(env, home, "KIRO_HOME", home / ".kiro")
        yield from _kiro_files(kiro_home / "sessions")


def _kiro_files(root):
    for path in _matches(root / "cli", "*.json"):
        if re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", path.stem, flags=re.I):
            yield path
    yield from _matches(root, "*/sess_*/messages.jsonl")


def _wsl_home(env):
    direct = env.get("TOKEN_USAGE_WSL_HOME")
    if direct:
        path = Path(direct)
        return path if path.is_absolute() else None
    distro = env.get("TOKEN_USAGE_WSL_DISTRO", "")
    user = env.get("TOKEN_USAGE_WSL_USER", "")
    if (not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_. -]{0,79}", distro)
            or not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}", user)):
        return None
    # This alias requires an already running distro. The explicit home
    # override also permits Windows 11's auto-starting wsl.localhost alias.
    root = PureWindowsPath("//wsl$/" + distro)
    return Path(str(root / ("root" if user == "root" else f"home/{user}")))


def _all_targets(name, home, environment, override):
    yield from _targets(name, home, environment, override)
    if not override and sys.platform == "win32" and name in WSL_IDS:
        wsl_home = _wsl_home(environment)
        if wsl_home is not None:
            # Linux config variables and paths are separate from the Windows
            # application's credentials and environment.
            try:
                yield from _targets(name, wsl_home, {}, None, platform="linux")
            except OSError:
                return


def _files(name, home, environment, override):
    seen = set()
    for path in _all_targets(name, home, environment, override):
        try:
            if not path.is_file():
                continue
            identity = os.path.normcase(str(path.resolve()))
        except OSError:
            continue
        if identity not in seen:
            seen.add(identity)
            yield path


def detect(name, home, environment, override=None):
    if name in EXPORT_ONLY and not override:
        home = Path(home)
        if name == "trae-cn" and environment.get(TRAE_CN_TOKEN) and environment.get(TRAE_CN_MEMBER):
            return True
        if name == "trae" and environment.get(TRAE_KEY) and next(_files(name, home, environment, override), None):
            return True
        if sys.platform == "darwin":
            desktop = home / "Library/Application Support"
        elif os.name == "nt":
            desktop = _path(environment, home, "APPDATA", home / "AppData/Roaming")
        else:
            desktop = _path(environment, home, "XDG_CONFIG_HOME", home / ".config")
        versions = ("TRAE", "Trae", "TRAE SOLO") if name == "trae" else ("TRAE CN", "Trae CN", "TRAE Work CN")
        return any((desktop / app).is_dir() for app in versions)
    return next(_files(name, Path(home), environment, override), None) is not None


def _agent():
    # Reuse the common token and timestamp validation without importing any vendor program.
    return sys.modules.get("__main__") if hasattr(sys.modules.get("__main__"), "opencode_db") else __import__("token_usage_agent")


def _count(value):
    return _agent().integer(value)


def _object(value):
    if isinstance(value, (str, bytes)):
        try:
            value = json.loads(value)
        except (ValueError, UnicodeError):
            value = None
    return value if isinstance(value, dict) else {}


def _value(row, *keys):
    for key in keys:
        if key in row and row[key] is not None and row[key] != "":
            return row[key]
    return None


def _id(value):
    if isinstance(value, str) and value.strip():
        return value.strip()
    if type(value) is int:
        return str(value)
    return None


def _when(value):
    if isinstance(value, str):
        value = value.strip()
        if re.fullmatch(r"[0-9]+(?:\.[0-9]+)?", value):
            value = float(value)
        else:
            try:
                parsed = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
                if parsed.tzinfo is None:
                    parsed = parsed.replace(tzinfo=dt.timezone.utc)
                return parsed.isoformat()
            except ValueError:
                return None
    return _agent().timestamp(value)


def _record(provider, conversation, event, inp=None, out=None, *, cached=None, write=None,
            reasoning=None, total=None, inclusive=True, model=None, when=None, project=None, vendor=None,
            parent=None, source=None):
    conversation, event = _id(conversation), _id(event)
    if conversation is None or event is None:
        return None
    inp, out, cached, write, reasoning, total = map(_count, (inp, out, cached, write, reasoning, total))
    if not inclusive and inp is not None:
        inp += (cached or 0) + (write or 0)
    if inp is not None:
        # A component that exceeds its vendor total cannot be billed independently.
        if (cached or 0) + (write or 0) > inp:
            cached = write = None
    if out is not None and reasoning is not None and reasoning > out:
        reasoning = None
    if total is not None and inp is not None and out is not None and total != inp + out:
        total = None
    result = _agent().record(provider, conversation, event, {
        "input": inp, "output": out, "cachedInput": cached, "cacheWrite": write, "reasoning": reasoning, "total": total,
    }, model=model, time=_when(when), project=project, vendor=vendor,
        parent_conversation=_id(parent) if _id(parent) != conversation else None)
    if result and source:
        result["source"] = source
    return result


@contextlib.contextmanager
def _database(path):
    with contextlib.closing(sqlite3.connect(_sqlite_uri(path.resolve()), uri=True, timeout=2.0)) as db:
        db.row_factory = sqlite3.Row
        db.execute("PRAGMA query_only=ON")
        yield db


def _sqlite_uri(path):
    uri = path.as_uri()
    if isinstance(path, PureWindowsPath) and path.drive.startswith("\\\\"):
        # SQLite rejects a nonlocal URI authority on standard builds. Keep the
        # UNC share in the pathname with an empty authority instead.
        uri = "file://" + uri.removeprefix("file:")
    return uri + "?mode=ro"


def _columns(db, table):
    return {row["name"] for row in db.execute(f"PRAGMA table_info({table})")}


def _optional(columns, name):
    return name if name in columns else "NULL AS " + name


def _select(db, table, required, optional=()):
    columns = _columns(db, table)
    if not set(required) <= columns:
        return
    query = ", ".join((*required, *(_optional(columns, field) for field in optional)))
    for row in db.execute(f"SELECT {query} FROM {table}"):
        yield dict(row)


def _hermes(db, name):
    for row in _select(db, "sessions", ("id",), ("model", "started_at", "ended_at", "input_tokens", "output_tokens",
                                                  "cache_read_tokens", "cache_write_tokens", "reasoning_tokens", "cwd")):
        yield _record(name, row["id"], "session-usage", row["input_tokens"], row["output_tokens"],
                      cached=row["cache_read_tokens"], write=row["cache_write_tokens"], reasoning=row["reasoning_tokens"],
                      inclusive=False, model=row["model"], when=row["started_at"] or row["ended_at"], project=row["cwd"])


def _opensquilla(db, name):
    events, items = _columns(db, "usage_events"), _columns(db, "usage_event_items")
    field = next((f for f in ("session_id", "conversation_id", "thread_id") if f in events), None)
    ref = "e." + field if field else next(("i." + f for f in ("session_id", "conversation_id", "thread_id") if f in items), None)
    if ref is None or not {"event_id", "completed_at_ms", "status"} <= events or not {"event_id", "ordinal"} <= items:
        return
    item_fields = ["input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens", "reasoning_tokens", "total_tokens"]
    components = ", ".join("i." + key if key in items else "NULL AS " + key for key in item_fields)
    models = "COALESCE(" + ("i.model" if "model" in items else "NULL") + "," + ("e.model" if "model" in events else "NULL") + ")"
    attribution = _columns(db, "usage_attribution_owners")
    linked = field == "session_id" and "session_epoch" in events and {"session_id", "session_epoch", "parent_session_id"} <= attribution
    parent = "a.parent_session_id" if linked else "NULL"
    join = "LEFT JOIN usage_attribution_owners AS a ON a.session_id=e.session_id AND a.session_epoch=e.session_epoch" if linked else ""
    provider = "i.provider" if "provider" in items else "NULL"
    for row in db.execute(f"""SELECT {ref} AS session, e.event_id, e.completed_at_ms, i.ordinal,
                            {models} AS model, {provider} AS vendor, {parent} AS parent, {components} FROM usage_events AS e
                            JOIN usage_event_items AS i ON i.event_id=e.event_id {join}
                            WHERE e.status='finalized' AND e.completed_at_ms IS NOT NULL"""):
        if row["event_id"] is not None and row["ordinal"] is not None:
            yield _record(name, row["session"], f'{row["event_id"]}:{row["ordinal"]}',
                          row["input_tokens"], row["output_tokens"], cached=row["cache_read_tokens"],
                          write=row["cache_write_tokens"], reasoning=row["reasoning_tokens"], total=row["total_tokens"],
                          model=row["model"], when=row["completed_at_ms"], vendor=row["vendor"], parent=row["parent"])


def _copilot(db, name):
    for row in _select(db, "assistant_usage_events", ("id", "session_id"), ("model", "input_tokens", "output_tokens",
                                "cache_read_tokens", "cache_write_tokens", "reasoning_tokens", "created_at", "request_id")):
        yield _record(name, row["session_id"], f'request:{row["request_id"] or row["id"]}', row["input_tokens"], row["output_tokens"],
                      cached=row["cache_read_tokens"], write=row["cache_write_tokens"], reasoning=row["reasoning_tokens"],
                      model=row["model"], when=row["created_at"], source="copilot-session-store")
    for row in _select(db, "sessions", ("id",), ("session_type", "provider_id", "model", "created_at", "updated_at",
                     "total_input_tokens", "total_output_tokens", "total_cached_tokens", "total_reasoning_tokens")):
        markers = [str(row[key] or "").lower() for key in ("session_type", "provider_id")]
        if any(m in ("cli", "copilot-cli") or any(s in m for s in ("vscode", "extension", "otel")) for m in markers):
            continue
        # The app DB can cover multiple models in the same session. Its aggregate has no per-request model.
        yield _record(name, row["id"], "legacy-session-usage", row["total_input_tokens"], row["total_output_tokens"],
                      cached=row["total_cached_tokens"], reasoning=row["total_reasoning_tokens"],
                      when=row["created_at"] or row["updated_at"], source="copilot-legacy")


def _goose(db, name):
    for row in _select(db, "sessions", ("id",), ("model_config_json", "provider_name", "created_at", "updated_at",
            "total_tokens", "input_tokens", "output_tokens", "accumulated_total_tokens", "accumulated_input_tokens",
            "accumulated_output_tokens", "working_dir")):
        model = _object(row["model_config_json"])
        counts = [_value(row, "accumulated_" + field, field) for field in ("input_tokens", "output_tokens", "total_tokens")]
        # Old migrations initialized accumulators to zero before the first recorded use.
        counts = [value if (_count(value) or 0) > 0 else row[field] for value, field in
                  zip(counts, ("input_tokens", "output_tokens", "total_tokens"))]
        yield _record(name, row["id"], "session-usage", counts[0], counts[1], total=counts[2],
                      model=_value(model, "model_name", "model"), when=row["created_at"] or row["updated_at"],
                      project=row["working_dir"], vendor=row["provider_name"])


def _qoder(db, name):
    selected = _columns(db, "chat_message")
    if not {"id", "session_id", "token_info", "role"} <= selected:
        return
    optional = ("request_id", "model_info", "gmt_create")
    so = ", ".join(_optional(selected, key) for key in optional)
    for row in db.execute(f"SELECT id, session_id, token_info, {so} FROM chat_message WHERE role='assistant' AND token_info IS NOT NULL"):
        usage, model = _object(row["token_info"]), _object(row["model_info"])
        yield _record(name, row["session_id"], row["id"], usage.get("prompt_tokens"), usage.get("completion_tokens"),
                      cached=usage.get("cached_tokens"), model=_value(model, "model_key", "modelKey"),
                      when=row["gmt_create"])


def _qoder_log_paths(name, home, env, override):
    china = name == "qoder-cn"
    prefix = "QODER_CN" if china else "QODER"
    explicit = _at(home, str(override)) if override else None
    if explicit and explicit.is_file() and explicit.suffix == ".log":
        yield explicit
        return
    if override and explicit and explicit.is_dir():
        roots = [explicit]
    elif env.get(prefix + "_LOG_ROOT"):
        roots = [_path(env, home, prefix + "_LOG_ROOT", home)]
    elif env.get(prefix + "_HOME"):
        roots = [_path(env, home, prefix + "_HOME", home) / "logs"]
    else:
        desktop = (home / "Library/Application Support" if sys.platform == "darwin" else
                   _path(env, home, "APPDATA", home / "AppData/Roaming") if os.name == "nt" else
                   _path(env, home, "XDG_CONFIG_HOME", home / ".config"))
        folders = ("QoderCN", "com.qodercn.app.stable") if china else ("Qoder", "com.qoder.app.stable")
        roots = [desktop / folder / "logs" for folder in folders]
    for root in roots:
        for folder, subfolders, files in os.walk(root):
            parent = Path(folder)
            if len(parent.relative_to(root).parts) >= 4:
                subfolders.clear()
            for filename in ("main.log", "renderer.log"):
                if filename in files:
                    yield parent / filename


QODER_CLOCK = dt.datetime(2001, 1, 1, tzinfo=dt.timezone.utc)
QODER_LEGACY_QUOTA = re.compile(
    r"\buserType=([\w+-]{1,32})\b.*?\bisQuotaExceeded=(?:true|false)\b.*?\buserQuota(?:=|\s+)"
    r"used=([0-9.]+),\s*total=([0-9.]+),\s*remaining=([0-9.]+),\s*percentage=[0-9.]+,\s*unit=([\w-]+)"
)


def _qoder_date(raw):
    if isinstance(raw, str):
        try:
            # Electron logs may omit an offset and use the host's local clock.
            return dt.datetime.fromisoformat(raw.replace("Z", "+00:00")).astimezone(dt.timezone.utc)
        except ValueError:
            pass
    stamp = _when(raw)
    if stamp:
        return dt.datetime.fromisoformat(stamp.replace("Z", "+00:00"))
    return None


def _qoder_quota_window(title, quota):
    if not isinstance(quota, dict):
        return None
    try:
        used, total, remaining = (float(quota[key]) if type(quota[key]) in (float, int, str) else math.nan
                                  for key in ("used", "total", "remaining"))
    except (KeyError, ValueError, OverflowError):
        return None
    if not all(math.isfinite(value) and value >= 0 for value in (used, total, remaining)) or not total or remaining > total:
        return None
    unit = quota.get("unit")
    if unit is not None and (not isinstance(unit, str) or unit.strip().lower() not in {"credit", "credits"}):
        return None
    result = {"name": title, "usedPercent": min(100, used / total * 100),
              "remainingAmount": remaining, "limitAmount": total, "unit": "credits"}
    reset = _qoder_date(_value(quota, "resetsAt", "resetAt"))
    if reset and reset.year < 2100:
        result["resetsAt"] = (reset - QODER_CLOCK).total_seconds()
    return result


def _qoder_log_reading(line):
    date = re.match(r"^\s*\[?(\d{4}-\d\d-\d\d[T ]\d\d:\d\d:\d\d(?:\.\d+)?(?:Z|[+-]\d\d:?\d\d)?)", line)
    if not date:
        return None, {}
    stamp = _qoder_date(date[1])
    if '"qoderUsage"' in line:
        start = line.find("{")
        if start >= 0:
            try:
                payload, _ = json.JSONDecoder().raw_decode(line[start:])
                data = _object(_object(payload).get("qoderUsage"))
                if data:
                    return stamp, data
            except ValueError:
                pass
    matching = QODER_LEGACY_QUOTA.search(line)
    if matching:
        return stamp, {"userType": matching[1], "userQuota": dict(zip(("used", "total", "remaining", "unit"), matching.groups()[1:]))}
    return None, {}


def qoder_quota(name, home, env, override=None):
    """Read the latest recent Qoder Desktop credits summary without using authentication."""
    if name not in ("qoder", "qoder-cn"):
        return None
    now = dt.datetime.now(dt.timezone.utc)
    oldest = (now - dt.timedelta(days=7)).timestamp()
    recent = []
    for path in _qoder_log_paths(name, Path(home), env, override):
        try:
            modified = path.stat().st_mtime
            if modified >= oldest and not path.is_symlink():
                recent.append((modified, path))
        except OSError:
            continue
    best = None
    for _, path in sorted(recent, reverse=True)[:12]:
        try:
            with path.open("rb") as log:
                end = log.seek(0, os.SEEK_END)
                log.seek(max(0, end - 2_000_000))
                lines = log.read(2_000_000).decode("utf-8", "replace").splitlines()
        except OSError:
            continue
        for line in reversed(lines):
            if '"qoderUsage"' not in line and "isQuotaExceeded=" not in line:
                continue
            at, usage = _qoder_log_reading(line)
            if at is None or at.timestamp() < oldest or at > now + dt.timedelta(minutes=5) or best and at <= best[0]:
                continue
            windows = [_qoder_quota_window(title, usage.get(key)) for title, key in
                       (("Plan credits", "userQuota"), ("Add-on credits", "addOnQuota"))]
            windows = [window for window in windows if window is not None]
            if not windows:
                continue
            reading = {"provider": name, "windows": windows, "checkedAt": (at - QODER_CLOCK).total_seconds()}
            plan = usage.get("userType")
            if isinstance(plan, str) and re.fullmatch(r"[a-zA-Z][a-zA-Z0-9_+ -]{0,31}", plan):
                reading["planName"] = plan
            best = at, reading
    return best[1] if best else None


def _claude_science(db, name):
    token_fields = ("input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens")
    auxiliaries = tuple("aux_" + key for key in token_fields)
    for row in _select(db, "frames", ("id",), (*token_fields, *auxiliaries, "model", "parent_frame_id",
                                               "created_at", "updated_at", "completed_at")):
        stamp = _value(row, "completed_at", "updated_at", "created_at")
        for prefix, model in (("", row["model"]), ("aux_", None)):
            raw = [_count(row[prefix + key]) for key in token_fields]
            # The auxiliary model isn't stored. Keep its usage under Unknown model.
            yield _record(name, row["id"], "auxiliary" if prefix else "frame", raw[0], raw[1], cached=raw[2], write=raw[3],
                          model=model, when=stamp, parent=row["parent_frame_id"])


def _zed_json(data, data_type):
    if isinstance(data, str):
        return _object(data)
    if not isinstance(data, bytes) or len(data) > 64 * 1024 * 1024:
        return {}
    if data_type == "zstd" or data.startswith(b"\x28\xb5\x2f\xfd"):
        try:
            from compression import zstd
        except ImportError:
            executable = shutil.which("zstd")
            if not executable:
                raise OSError("Zstandard support is required for compressed Zed threads")
            with tempfile.TemporaryFile() as stream:
                result = subprocess.run([executable, "-dq", "-c"], input=data, stdout=stream,
                                        stderr=subprocess.DEVNULL, timeout=20, check=False)
                size = stream.tell()
                if result.returncode != 0 or size > 64 * 1024 * 1024:
                    raise ValueError("Unable to read compressed Zed thread")
                stream.seek(0)
                data = stream.read()
        else:
            import io
            with zstd.open(io.BytesIO(data), "rb") as stream:
                data = stream.read(64 * 1024 * 1024 + 1)
                if len(data) > 64 * 1024 * 1024:
                    raise ValueError("Zed thread exceeds the size limit")
    return _object(data)


def _zed(db, name):
    for row in _select(db, "threads", ("id", "data"), ("data_type", "created_at", "updated_at")):
        thread = _zed_json(row["data"], row["data_type"])
        if thread.get("imported") is True:
            continue
        selection = _object(thread.get("model"))
        requests = thread.get("request_token_usage")
        if isinstance(requests, dict):
            items = requests.items()
        elif isinstance(requests, list):
            items = enumerate(requests)
        else:
            items = ()
        emitted = False
        for key, value in items:
            use = _object(value)
            model = _object(use.get("model")) or selection
            result = _record(name, row["id"], f"request:{key}", use.get("input_tokens"), use.get("output_tokens"),
                             cached=use.get("cache_read_input_tokens"), write=use.get("cache_creation_input_tokens"),
                             inclusive=False, model=model.get("model"), vendor=model.get("provider"),
                             when=_value(use, "timestamp", "created_at") or row["created_at"] or row["updated_at"])
            if result:
                emitted = True
                yield result
        if not emitted:
            use = _object(thread.get("cumulative_token_usage"))
            yield _record(name, row["id"], "thread-usage", use.get("input_tokens"), use.get("output_tokens"),
                          cached=use.get("cache_read_input_tokens"), write=use.get("cache_creation_input_tokens"),
                          inclusive=False, model=selection.get("model"), vendor=selection.get("provider"),
                          when=row["created_at"] or row["updated_at"])


def _unsloth(db, name):
    columns = _columns(db, "chat_messages")
    threads = _columns(db, "chat_threads")
    if {"id", "thread_id", "role", "metadata_json", "created_at"} <= columns:
        model = "t.model_id" if {"id", "model_id"} <= threads else "NULL"
        join = "LEFT JOIN chat_threads AS t ON t.id=m.thread_id" if model != "NULL" else ""
        for row in db.execute(f"""
            SELECT m.id, m.thread_id, m.created_at, {model} AS fallback_model,
                json_extract(m.metadata_json, '$.responseDetails.responseModelId') AS actual_model,
                json_extract(m.metadata_json, '$.responseDetails.providerType') AS actual_provider,
                json_extract(m.metadata_json, '$.contextUsage.modelId') AS intended_model,
                json_extract(m.metadata_json, '$.contextUsage.promptTokens') AS inp,
                json_extract(m.metadata_json, '$.contextUsage.completionTokens') AS out,
                json_extract(m.metadata_json, '$.contextUsage.cachedTokens') AS cached,
                json_extract(m.metadata_json, '$.contextUsage.cacheWriteTokens') AS written,
                json_extract(m.metadata_json, '$.contextUsage.reasoningTokens') AS reasoning,
                json_extract(m.metadata_json, '$.contextUsage.totalTokens') AS total
            FROM chat_messages AS m {join}
            WHERE m.role='assistant' AND json_valid(m.metadata_json)
        """):
            yield _record(name, row["thread_id"], row["id"], row["inp"], row["out"], cached=row["cached"],
                          write=row["written"], reasoning=row["reasoning"], total=row["total"],
                          model=row["actual_model"] or row["intended_model"] or row["fallback_model"],
                          vendor=row["actual_provider"], when=row["created_at"])
    columns = _columns(db, "api_usage_events")
    session = next((value for value in ("conversation_id", "session_id", "thread_id") if value in columns), None)
    if session:
        fields = ("model", "prompt_tokens", "completion_tokens", "total_tokens", "created_at")
        for row in _select(db, "api_usage_events", ("id", session), fields):
            yield _record(name, row[session], "api:" + str(row["id"]), row["prompt_tokens"], row["completion_tokens"],
                          total=row["total_tokens"], model=row["model"], vendor="local", when=row["created_at"])


def _anythingllm(db, name):
    columns = _columns(db, "workspace_chats")
    if not {"id", "response"} <= columns:
        return
    other = ", ".join(_optional(columns, field) for field in ("workspaceId", "thread_id", "threadId", "createdAt", "lastUpdatedAt"))
    for row in db.execute(f"""
        SELECT id, {other},
            json_extract(response, '$.metrics.prompt_tokens') AS inp,
            json_extract(response, '$.metrics.completion_tokens') AS out,
            json_extract(response, '$.metrics.total_tokens') AS total,
            json_extract(response, '$.metrics.model') AS model
        FROM workspace_chats
        WHERE json_valid(response) AND json_type(response, '$.metrics')='object'
    """):
        workspace = row["workspaceId"]
        thread = row["thread_id"] or row["threadId"]
        own = "thread:" + str(thread) if thread is not None else "workspace:" + str(workspace) if workspace is not None else None
        yield _record(name, own, row["id"], row["inp"], row["out"], total=row["total"], model=row["model"],
                      when=row["createdAt"] or row["lastUpdatedAt"])


def _devin(db, name):
    nodes = _columns(db, "message_nodes")
    sessions = _columns(db, "sessions")
    if not {"session_id", "chat_message"} <= nodes:
        return
    join = "LEFT JOIN sessions AS s ON s.id=n.session_id" if "id" in sessions else ""
    created = "s.created_at" if join and "created_at" in sessions else "NULL"
    work = "s.working_directory" if join and "working_directory" in sessions else "NULL"
    seen = set()
    for row in db.execute(f"""
        SELECT n.session_id, {work} AS project, {created} AS session_created,
            json_extract(n.chat_message, '$.metadata.request_id') AS request_id,
            json_extract(n.chat_message, '$.metadata.generation_model') AS model,
            json_extract(n.chat_message, '$.metadata.started_generation_at') AS started,
            json_extract(n.chat_message, '$.metadata.created_at') AS made,
            json_extract(n.chat_message, '$.metadata.metrics.input_tokens') AS inp,
            json_extract(n.chat_message, '$.metadata.metrics.output_tokens') AS out,
            json_extract(n.chat_message, '$.metadata.metrics.cache_read_tokens') AS cached,
            json_extract(n.chat_message, '$.metadata.metrics.cache_creation_tokens') AS written
        FROM message_nodes AS n {join}
        WHERE json_valid(n.chat_message) AND json_extract(n.chat_message, '$.role')='assistant'
        ORDER BY {created} IS NULL, {created}, n.session_id
    """):
        identity = _id(row["request_id"])
        if identity is None or identity in seen or _count(row["inp"]) is None or _count(row["out"]) is None:
            continue
        stamp = row["started"] or row["made"]
        if _when(stamp) is None:
            continue
        result = _record(name, row["session_id"], identity, row["inp"], row["out"], cached=row["cached"],
                         write=row["written"], inclusive=False, model=row["model"], when=stamp, project=row["project"])
        if result:
            seen.add(identity)
            yield result


def _kiro(db, name):
    columns = _columns(db, "tokens_generated")
    session = next((key for key in ("conversation_id", "session_id", "conversationId", "sessionId") if key in columns), None)
    if session is not None:
        for row in _select(db, "tokens_generated", ("id", session), ("model", "provider", "tokens_prompt", "tokens_generated", "timestamp")):
            yield _record(name, row[session], row["id"], row["tokens_prompt"], row["tokens_generated"],
                          model=_kiro_model(row["model"]), vendor=row["provider"], when=row["timestamp"])
    if {"conversation_id", "value"} <= _columns(db, "conversations_v2"):
        for row in db.execute("""
            SELECT c.conversation_id, json_extract(c.value, '$.model_info.model_id') AS session_model,
                   json_extract(request.value, '$.request_id') AS request_id,
                   json_extract(request.value, '$.message_id') AS message_id,
                   json_extract(request.value, '$.model_id') AS model,
                   json_extract(request.value, '$.input_token_count') AS inp,
                   json_extract(request.value, '$.output_token_count') AS out,
                   json_extract(request.value, '$.request_start_timestamp_ms') AS stamp
            FROM conversations_v2 AS c,
                 json_each(CASE WHEN json_valid(c.value) THEN c.value ELSE '{}' END, '$.user_turn_metadata.requests') AS request
            WHERE request.type='object'
        """):
            yield _record(name, row["conversation_id"], row["request_id"] or row["message_id"], row["inp"], row["out"],
                          model=_kiro_model(row["model"] or row["session_model"]), when=row["stamp"])


def _kiro_model(value):
    if isinstance(value, str) and value.strip().lower() not in ("agent", "auto", "unknown"):
        return value.strip() or None
    return None


def _kiro_file(path, name):
    if path.suffix.lower() == ".jsonl":
        metadata = _agent().optional_object(path.with_name("session.json"))
        session = metadata.get("id") or path.parent.name.removeprefix("sess_")
        for _, event in _agent().json_lines(path):
            payload = _object(event.get("payload"))
            if payload.get("type") not in ("turn_end", "usage_summary"):
                continue
            usage = _object(payload.get("usage")) or payload
            identity = payload.get("executionId") or event.get("id")
            yield _record(name, session, identity, _value(usage, "inputTokenCount", "input_tokens", "inputTokens"),
                          _value(usage, "outputTokenCount", "output_tokens", "outputTokens"),
                          model=_kiro_model(payload.get("modelId") or metadata.get("modelId")), when=event.get("timestamp"))
        return
    with path.open(encoding="utf-8-sig") as reader:
        data = _object(json.load(reader))
    state = _object(data.get("session_state"))
    metadata = _object(state.get("conversation_metadata"))
    session_model = _object(_object(state.get("rts_model_state")).get("model_info"))
    session = data.get("session_id") or path.stem
    for turn in metadata.get("user_turn_metadatas") or []:
        if not isinstance(turn, dict):
            continue
        loop = _value(_object(turn.get("loop_id")), "rand", "seed")
        messages = turn.get("message_ids")
        first = messages[0] if isinstance(messages, list) and messages else None
        identity = turn.get("request_id") or (f"{session}:{loop}" if loop is not None else first)
        yield _record(name, session, identity, turn.get("input_token_count"), turn.get("output_token_count"),
                      model=_kiro_model(turn.get("model_id") or _value(session_model, "model_id", "model_name")),
                      when=_value(turn, "request_start_timestamp_ms", "start_timestamp", "end_timestamp"))


def _fork(path, name):
    for row in _agent().opencode_db(path):
        if not row:
            continue
        if name == "mimo" and str(row.get("modelVendor") or "").lower() not in ("mimo", "xiaomi"):
            continue
        yield {**row, "provider": name}


def _extension(path, name):
    with path.open(encoding="utf-8-sig") as reader:
        messages = json.load(reader)
    if not isinstance(messages, list):
        raise ValueError("Unrecognized extension task log")
    for message in messages:
        if not isinstance(message, dict) or message.get("say") not in ("api_req_started", "api_req_deleted"):
            continue
        usage = _object(message.get("text"))
        stamp = message.get("ts")
        request_model = _value(usage, "modelId", "model", "apiModelId")
        if stamp is not None and _when(stamp) is not None:
            yield _record(name, path.parent.name, f"request:{stamp}", usage.get("tokensIn"), usage.get("tokensOut"),
                          cached=usage.get("cacheReads"), write=usage.get("cacheWrites"), inclusive=False,
                          reasoning=usage.get("reasoningTokens"), model=request_model, when=stamp)


def _otel_attributes(raw):
    if isinstance(raw, dict):
        return raw
    return {item["key"]: _value(item.get("value") or {}, "stringValue", "intValue", "doubleValue")
            for item in raw or () if isinstance(item, dict) and isinstance(item.get("key"), str)}


def _otel_records(data, parent=None):
    if "resourceSpans" in data or "resourceLogs" in data:
        for envelope in [*data.get("resourceSpans", ()), *data.get("resourceLogs", ())]:
            resources = _otel_attributes(_object(envelope.get("resource")).get("attributes"))
            for scope in [*envelope.get("scopeSpans", ()), *envelope.get("scopeLogs", ())]:
                for row in [*scope.get("spans", ()), *scope.get("logRecords", ())]:
                    yield from _otel_records(row, resources)
        return
    end = _value(data, "endTime", "startTime", "hrTime", "hrTimeObserved")
    if isinstance(end, list) and len(end) == 2:
        seconds, nanos = map(_count, end)
        end = seconds + nanos / 1_000_000_000 if seconds is not None and nanos is not None else None
    if end is None:
        nanos = _count(_value(data, "endTimeUnixNano", "timeUnixNano", "startTimeUnixNano"))
        end = nanos / 1_000_000_000 if nanos is not None else None
    attributes = {**(parent or {}), **_otel_attributes(data.get("attributes"))}
    cli = data.get("type") == "span" or "endTimeUnixNano" in data
    if attributes.get("gen_ai.operation.name") != "chat" and not (cli and str(data.get("name", "")).startswith("chat ")):
        return
    session = _value(attributes, "gen_ai.conversation.id", "copilot_chat.session_id", "session.id")
    event = _value(attributes, "gen_ai.response.id", "github.copilot.request.id") or _value(data, "spanId", "id")
    event = event or _object(data.get("spanContext")).get("spanId")
    if session is None or event is None:
        return
    input_count = _count(attributes.get("gen_ai.usage.input_tokens"))
    write = _count(_value(attributes, "gen_ai.usage.cache_write.input_tokens", "gen_ai.usage.cache_creation.input_tokens",
                          "gen_ai.usage.cache_write_input_tokens", "gen_ai.usage.cache_creation_input_tokens"))
    if not cli and input_count is not None and write is not None:
        input_count += write
    yield _record("copilot-chat", session, event, input_count, attributes.get("gen_ai.usage.output_tokens"),
                  cached=_value(attributes, "gen_ai.usage.cache_read.input_tokens", "gen_ai.usage.cache_read_input_tokens",
                                "gen_ai.usage.cached_input_tokens"),
                  write=write, reasoning=_value(attributes, "gen_ai.usage.reasoning.output_tokens",
                                                 "gen_ai.usage.reasoning_tokens", "gen_ai.usage.reasoning_output_tokens"),
                  model=_value(attributes, "gen_ai.response.model", "gen_ai.request.model"), when=end,
                  source="copilot-cli-otel" if cli else "copilot-chat-otel")


def _otel(path, name):
    if path.suffix.lower() == ".json":
        with path.open(encoding="utf-8-sig") as reader:
            yield from _otel_records(_object(json.load(reader)))
        return
    for _, data in _agent().json_lines(path):
        yield from _otel_records(data)


TRAE_COUNTS = ("prompt_tokens", "prompt_tokens_total", "input_tokens", "completion_tokens",
               "completion_tokens_total", "output_tokens", "total_tokens", "cache_read_input_tokens",
               "cache_creation_input_tokens", "reasoning_tokens", "reasoning_output_tokens")
TRAE_MODELS = ("persist_user_message_context.model_info.display_model_name",
               "persist_user_message_context.model_info.model_name", "persist_user_message_context.model_info.config_name",
               "model_name", "model", "agent_model", "selected_model.name", "selectedModel.name")


def _trae_cipher_runtime(environment):
    folders = [part for part in environment.get("PATH", os.defpath).split(os.pathsep) if Path(part).is_absolute()]
    if sys.platform == "darwin":
        folders.extend(("/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"))
    executable = shutil.which("sqlcipher", path=os.pathsep.join(dict.fromkeys(folders)))
    return executable if executable and Path(executable).is_absolute() else None


def _trae_cipher_query(executable, path, key, sql):
    if not isinstance(key, str) or not re.fullmatch(r"[0-9a-fA-F]{64}", key):
        raise ValueError("TRAE SQLCipher requires an explicit 64-character hexadecimal key.")
    # The SQLite shell starts without user init commands. Feed the user key
    # through stdin so it is absent from process arguments and output files.
    preamble = (f'.mode json\nPRAGMA key = "x\'{key}\'";\nPRAGMA cipher_compatibility = 4;\n'
                'PRAGMA query_only = ON;\nPRAGMA trusted_schema = OFF;\n')
    environment = {key: value for key, value in os.environ.items() if key not in TRAE_PROCESS_ENVIRONMENT}
    run = subprocess.run([executable, "-batch", "-bail", "-readonly", "-init", os.devnull, str(path.resolve())],
                         input=(preamble + sql + ";\n").encode("utf-8"), stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, env=environment, timeout=20, check=False)
    if run.returncode or len(run.stdout) > 45_000_000:
        raise ValueError("TRAE SQLCipher could not read the selected database.")
    # SQLCipher 4's PRAGMA key may emit a separate JSON acknowledgment.
    decoder = json.JSONDecoder()
    result = []
    remaining = run.stdout.decode("utf-8").lstrip()
    while remaining:
        result, end = decoder.raw_decode(remaining)
        remaining = remaining[end:].lstrip()
    if not isinstance(result, list) or not all(isinstance(row, dict) for row in result):
        raise ValueError("TRAE SQLCipher returned an invalid metadata result.")
    if result == [{"ok": "ok"}]:
        return []
    return result


def _trae_projection(columns):
    if not {"session_id", "context"} <= columns or not {"created_at", "updated_at"} & columns:
        raise ValueError("The TRAE chat_turn usage schema is unavailable.")
    created = '"created_at"' if "created_at" in columns else '"updated_at"'
    updated = '"updated_at"' if "updated_at" in columns else created
    turn = '"turn_id"' if "turn_id" in columns else "NULL"
    native_id = '"id"' if "id" in columns else "rowid"
    fields = [f"json_extract(context, '$.token_usage.{name}') AS {name}" for name in TRAE_COUNTS]
    valid = [f"COALESCE(json_type(context, '$.token_usage.{name}') IN ('integer','real','null'), 1)"
             for name in TRAE_COUNTS]
    models = [f"CASE WHEN json_type(context,'$.{path}') = 'text' THEN NULLIF(NULLIF(TRIM(json_extract(context,'$.{path}')),''),'-') END"
              for path in TRAE_MODELS]
    return (f"SELECT CAST(session_id AS TEXT) AS session_id, CAST({turn} AS TEXT) AS turn_id, "
            f"CAST({native_id} AS TEXT) AS local_id, COALESCE({created}, {updated}) AS created_at, {updated} AS updated_at, "
            f"COALESCE({', '.join(models)}) AS model, {', '.join(fields)} FROM chat_turn "
            f"WHERE CASE WHEN json_valid(context) THEN json_type(context, '$.token_usage') = 'object' AND {' AND '.join(valid)} "
            "ELSE 0 END LIMIT 75001")


def _trae_exact_tokens(row):
    values = {}
    for name in TRAE_COUNTS:
        value = row.get(name)
        if value is None:
            continue
        if type(value) is float and value.is_integer():
            value = int(value)
        if type(value) is not int or _count(value) is None:
            return None
        values[name] = value
    for first, second in (("prompt_tokens", "input_tokens"), ("completion_tokens", "output_tokens"),
                          ("reasoning_tokens", "reasoning_output_tokens")):
        if first in values and second in values and values[first] != values[second]:
            return None
    inp = _value(values, "prompt_tokens", "input_tokens", "prompt_tokens_total")
    out = _value(values, "completion_tokens", "output_tokens", "completion_tokens_total")
    reported = values.get("total_tokens")
    cached = values.get("cache_read_input_tokens")
    write = values.get("cache_creation_input_tokens")
    reasoning = _value(values, "reasoning_tokens", "reasoning_output_tokens")
    if inp is None or out is None:
        return (inp, out, reported, None, None, None) if reported is not None else None
    aggregate_in = values.get("prompt_tokens_total") or inp
    aggregate_out = values.get("completion_tokens_total") or out
    if aggregate_in < inp or aggregate_out < out:
        return None
    cache_part = cached or 0
    write_part = write or 0
    reasoning_part = reasoning or 0
    if reported is None and (cache_part or write_part or reasoning_part):
        return None
    expected = inp + out if reported is None else reported
    normalized = {(inp - in_delta + cache_part + write_part, out - out_delta + reasoning_part)
                  for in_delta in (0, cache_part, cache_part + write_part) for out_delta in (0, reasoning_part)
                  if inp >= in_delta and out >= out_delta
                  and inp - in_delta + cache_part + write_part + out - out_delta + reasoning_part == expected}
    if len(normalized) != 1:
        return None
    inclusive_input, inclusive_output = normalized.pop()
    inclusive_input += aggregate_in - inp
    inclusive_output += aggregate_out - out
    if not all(_count(value) is not None for value in (inclusive_input, inclusive_output, inclusive_input + inclusive_output)):
        return None
    if aggregate_in != inp:
        cached = write = None  # Cache detail was recorded only for the final request.
    if aggregate_out != out:
        reasoning = None
    return inclusive_input, inclusive_output, inclusive_input + inclusive_output, cached, write, reasoning


def _trae_cipher_matches(path, environment):
    key = environment.get(TRAE_KEY)
    if not isinstance(key, str) or not re.fullmatch(r"[0-9a-fA-F]{64}", key):
        raise ValueError("TRAE SQLCipher requires an explicit 64-character hexadecimal key.")
    executable = _trae_cipher_runtime(environment)
    if not executable:
        raise ValueError("TRAE needs a SQLCipher 4 command-line runtime for the selected database.")
    columns = {row.get("name") for row in _trae_cipher_query(executable, path, key,
               "SELECT name FROM pragma_table_info('chat_turn')")}
    rows = _trae_cipher_query(executable, path, key, _trae_projection(columns))
    if len(rows) > 75000:
        raise ValueError("The TRAE usage query exceeds the configured row limit.")
    namespace = hashlib.sha256(os.fsencode(os.path.normcase(str(path.resolve())))).hexdigest()[:20]
    for value in rows:
        tokens = _trae_exact_tokens(value)
        stamp = _when(value.get("created_at"))
        turn = _id(value.get("turn_id"))
        local = _id(value.get("local_id"))
        if not tokens or not stamp or not (turn or local):
            continue
        event = "turn:" + turn if turn else "local:" + namespace + ":" + local
        inp, out, total, cached, write, reasoning = tokens
        model = value.get("model")
        if not isinstance(model, str) or len(model) > 256:
            model = None
        record = _record("trae", value.get("session_id"), event, inp, out, total=total, cached=cached, write=write,
                         reasoning=reasoning, model=model, when=stamp, source="trae-sqlcipher")
        if record:
            modified = _when(value.get("updated_at")) or stamp
            yield record, dt.datetime.fromisoformat(modified.replace("Z", "+00:00")).timestamp()


def _trae_enterprise_record(name, row, source):
    usage = _object(row["usage"])
    model, stamp = row.get("model_name"), row.get("start_time")
    # Preserve existing export IDs so a saved API response and a live request
    # for the same measured activity merge together.
    fields = (row["session_id"], model, stamp, row.get("client"), row.get("consumption_source"))
    digest = hashlib.sha256(json.dumps(fields, separators=(",", ":")).encode("utf-8")).hexdigest()
    return _record(name, row["session_id"], "enterprise:" + digest, usage.get("prompt_tokens"),
                   usage.get("completion_tokens"), total=usage.get("total_tokens"),
                   cached=usage.get("cache_read_input_tokens"), write=usage.get("cache_creation_input_tokens"),
                   model=model, when=stamp, source=source)


def _trae_enterprise_records(name, rows, source):
    # The documented API splits a usage group by department before pagination.
    # Merge exact counters for those fragments without exposing the department.
    buckets = {}
    for row in rows:
        record = _trae_enterprise_record(name, row, source)
        if not record:
            continue
        sections = row.get("departments")
        ids = (_id(_object(section).get("department_id")) for section in sections) if isinstance(sections, list) else ()
        section = tuple(sorted(filter(None, ids)))
        copies = buckets.setdefault((record["conversationID"], record["eventID"]), {})
        if section in copies and copies[section]["tokens"] != record["tokens"]:
            raise ValueError("The TRAE Enterprise response contains inconsistent usage for the same activity.")
        copies[section] = record
    for copies in buckets.values():
        parts = list(copies.values())
        count_sets = [part["tokens"] for part in parts]
        common = set.intersection(*(set(counts) for counts in count_sets))
        counts = {field: sum(item[field] for item in count_sets) for field in sorted(common)}
        if counts and all(_count(amount) is not None for amount in counts.values()):
            yield {**parts[0], "tokens": counts}


class _TraeNoRedirect(request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def _trae_cn_fetch(environment):
    token = environment.get(TRAE_CN_TOKEN, "")
    member = environment.get(TRAE_CN_MEMBER, "")
    if not re.fullmatch(r"[!-~]{1,16384}", token) or not re.fullmatch(r"[A-Za-z0-9_.:-]{1,128}", member):
        raise ValueError("TRAE Enterprise needs a scoped access token and one member ID.")
    opener = request.build_opener(_TraeNoRedirect())
    now = int(dt.datetime.now(dt.timezone.utc).timestamp())
    deadline = time.monotonic() + 40
    rows = []
    for page in range(1, 41):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise ValueError("TRAE Enterprise usage discovery timed out.")
        body = {"start_time": now - 30 * 86400, "end_time": now, "user_ids": [member], "page": page, "page_size": 500}
        api = request.Request(TRAE_CN_URL, data=json.dumps(body).encode("utf-8"), method="POST",
                              headers={"Authorization": "Bearer " + token, "Content-Type": "application/json",
                                       "Accept": "application/json"})
        with opener.open(api, timeout=min(10, remaining)) as response:
            raw = response.read(4_000_001)
        if len(raw) > 4_000_000:
            raise ValueError("TRAE Enterprise returned an oversized usage response.")
        payload = _object(json.loads(raw))
        data = _object(payload.get("data"))
        items, paging = data.get("items"), _object(data.get("pagination"))
        if payload.get("code") != 0 or not isinstance(items, list) or len(items) > 500:
            raise ValueError("TRAE Enterprise did not return a supported usage response.")
        for row in items:
            if (isinstance(row, dict) and str(row.get("user_id")) == member and _id(row.get("session_id"))
                    and "usage" in row and row.get("client") in {"solo_desktop_work", "solo_web_work", "solo_mobile_work"}):
                rows.append(row)
        pages = _count(paging.get("total_pages"))
        if not items or (pages is not None and page >= pages) or (pages is None and len(items) < 500):
            return list(_trae_enterprise_records("trae-cn", rows, "trae-enterprise-api"))
    raise ValueError("TRAE Enterprise usage requires more pages than the collector can read safely.")


def _export(path, name):
    if path.suffix.lower() in (".jsonl", ".ndjson"):
        rows = (data for _, data in _agent().json_lines(path))
    else:
        with path.open(encoding="utf-8-sig") as reader:
            value = json.load(reader)
        rows = value if isinstance(value, list) else ()
        if isinstance(value, dict):
            rows = value.get("records") or _object(value.get("data")).get("items") or ()
    enterprise_rows = []
    for row in rows:
        if not isinstance(row, dict) or row.get("provider", name) != name:
            continue
        if name in EXPORT_ONLY and "session_id" in row and "usage" in row:
            # TRAE Enterprise's documented statistics response is an explicitly acquired export.
            # It includes identity and billing fields that are irrelevant to token accounting.
            enterprise_rows.append(row)
            continue
        # Explicit usage exports may contain other details. Carry only canonical metadata.
        counts = _object(row.get("tokens"))
        yield _record(name, row.get("conversationID"), row.get("eventID"), counts.get("input"), counts.get("output"),
                      total=counts.get("total"), cached=counts.get("cachedInput"), write=counts.get("cacheWrite"),
                      reasoning=counts.get("reasoning"), model=row.get("model"), vendor=row.get("modelVendor"),
                      when=row.get("timestamp"), project=row.get("project"), parent=row.get("parentConversationID"),
                      source="authorized-export")
    yield from _trae_enterprise_records(name, enterprise_rows, "authorized-export")


def _scan_trae(name, home, environment, override):
    files = list(_files(name, home, environment, override))
    exports = [path for path in files if path.suffix.lower() in TRAE_EXPORT_SUFFIXES]
    selected = exports or files
    output = {}
    failures = 0
    note = EXPORT_NOTE

    def keep(record, revision):
        identity = record["conversationID"], record["eventID"]
        prior = output.get(identity)
        if prior is None or revision > prior[0]:
            output[identity] = revision, record

    for path in selected:
        encrypted = path.suffix.lower() in TRAE_DB_SUFFIXES
        try:
            rows = _trae_cipher_matches(path, environment) if encrypted else ((row, "") for row in _export(path, name))
            for row, revision in rows:
                if row:
                    keep(row, revision)
            if encrypted:
                note = "Read-only SQLCipher usage for the explicitly configured TRAE database."
        except (ValueError, TypeError, OSError, sqlite3.Error, subprocess.SubprocessError):
            failures += 1
    if name == "trae" and failures and not exports:
        note = "The TRAE database could not be read with the supplied key and SQLCipher 4 runtime."
    elif name == "trae" and not selected and override and Path(override).suffix.lower() in TRAE_DB_SUFFIXES:
        note = "A compatible TRAE database requires an explicit SQLCipher key and SQLCipher 4 runtime."

    if name == "trae-cn" and not override and environment.get(TRAE_CN_TOKEN) and environment.get(TRAE_CN_MEMBER):
        try:
            for row in _trae_cn_fetch(environment):
                keep(row, "")
            note = "TRAE Enterprise API usage for the explicitly selected Work member."
        except (ValueError, TypeError, OSError):
            failures += 1
            note = "TRAE Enterprise usage could not be read. Check the scoped access token and member ID."
    return [record for _, record in output.values()], len(selected), failures, note


SQLITE = {
    "hermes": _hermes, "opensquilla": _opensquilla, "copilot": _copilot, "qoder": _qoder, "qoder-cn": _qoder,
    "goose": _goose, "claude-science": _claude_science, "zed": _zed, "unsloth": _unsloth,
    "anythingllm": _anythingllm, "devin": _devin, "kiro": _kiro,
}
DIRECT = {"kilo-cli": _fork, "mimo": _fork, "dumate": _fork, "kilocode": _extension, "roocode": _extension,
          "copilot-chat": _otel}


def _read(path, name):
    if name in DIRECT:
        yield from DIRECT[name](path, name)
    elif name == "kiro" and path.suffix.lower() in (".json", ".jsonl"):
        yield from _kiro_file(path, name)
    elif name in SQLITE:
        with _database(path) as db:
            yield from SQLITE[name](db, name)


def scan(name, home, environment, override=None):
    home = Path(home)
    if name in EXPORT_ONLY:
        return _scan_trae(name, home, environment, override)
    files = failures = 0
    records = {}
    for path in _files(name, home, environment, override):
        files += 1
        try:
            for row in _read(path, name):
                if row is not None:
                    records.setdefault((row["conversationID"], row["eventID"]), row)
        except (ValueError, TypeError, OSError, sqlite3.Error, subprocess.SubprocessError):
            failures += 1
    if name in ("copilot", "zed"):
        exact = {row["conversationID"] for row in records.values()
                 if row.get("source") == "copilot-session-store" or (name == "zed" and row["eventID"].startswith("request:"))}
        records = {key: row for key, row in records.items() if key[0] not in exact or
                   (row.get("source") != "copilot-legacy" and row["eventID"] != "thread-usage")}
    if name == "copilot-chat" and any(row.get("source") == "copilot-cli-otel" for row in records.values()):
        measured = set()
        for path in _files("copilot", home, environment, None):
            try:
                with _database(path) as db:
                    if "session_id" in _columns(db, "assistant_usage_events"):
                        measured.update(row["session_id"] for row in db.execute("SELECT DISTINCT session_id FROM assistant_usage_events"))
            except (OSError, sqlite3.Error):
                continue
        records = {key: row for key, row in records.items()
                   if row.get("source") != "copilot-cli-otel" or row["conversationID"] not in measured}
    if name == "devin":
        requests = {}
        for key, row in records.items():
            requests.setdefault(key[1], row)
        records = requests
    note = None
    if name == "kiro" and files and not records:
        note = "Kiro usage does not report exact token counts with conversation identifiers in this version."
    elif files and not records:
        note = MISSING_SESSION_NOTE
    return list(records.values()), files, failures, note
