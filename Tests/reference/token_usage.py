#!/usr/bin/env python3
"""Terminal edition of All Token Usage for Linux, Windows, and macOS."""

import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
import contextlib
import datetime as dt
from decimal import Decimal, InvalidOperation, ROUND_HALF_UP
import glob
import hashlib
import io
import json
import os
import math
from pathlib import Path
import platform
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from urllib import parse, request
import zipfile

import token_usage_agent as agent
import portable_accounts as accounts
import portable_profiles
import extended_scan
import extended_hooks

VERSION = "1.7.0"
NAMES = {
    "codex": "Codex", "claude": "Claude Code", "antigravity": "Antigravity", "grok": "Grok Build CLI", "cursor": "Grok Build",
    "opencode": "OpenCode", "zcode": "ZCode", "kimi": "KIMI", "devin": "Devin", "minimax": "MiniMax",
}
QUOTA_PROVIDERS = (*NAMES, "qoder", "qoder-cn")
NAMES.update({
    "acode": "AStudio",
    "kiro": "Kiro",
    "gemini": "Gemini CLI",
    "opensquilla": "OpenSquilla",
    "openclaw": "OpenClaw",
    "every-code": "Every Code",
    "hermes": "Hermes Agent",
    "copilot": "GitHub Copilot App / CLI",
    "copilot-chat": "GitHub Copilot Chat / Legacy CLI",
    "omp": "oh-my-pi",
    "codebuddy": "CodeBuddy",
    "workbuddy": "WorkBuddy",
    "workbuddy-ai": "WorkBuddy AI",
    "kilo-cli": "Kilo CLI",
    "kilocode": "Kilo Code",
    "omo": "OmO",
    "pi": "pi",
    "dots": "Dots",
    "prime-agent": "Prime Agent",
    "craft": "Craft Agents",
    "reasonix": "Reasonix",
    "muse": "Muse Code",
    "roocode": "Roo Code",
    "zed": "Zed Agent",
    "goose": "Goose",
    "droid": "Droid",
    "mimo": "Mimo Code",
    "dumate": "DuMate",
    "qoder": "Qoder",
    "qoder-cn": "Qoder CN",
    "lmstudio": "LM Studio",
    "unsloth": "Unsloth Studio",
    "anythingllm": "AnythingLLM Desktop",
    "cline": "Cline CLI v3",
    "minimax-code": "MiniMax Code",
    "command-code": "Command Code",
    "deepai": "DeepAI Code",
    "claude-science": "Claude Science",
    "dsh": "DeepSeek Harness",
    "trae": "TRAE International",
    "trae-cn": "TRAE Work CN"
})
PROVIDERS = tuple(NAMES)
USAGE_PROVIDERS = tuple(name for name in PROVIDERS if name != "minimax")
DEFAULT_POLLING_SECONDS = 900
TOKEN_KEYS = ("input", "output", "total", "cachedInput", "cacheWrite", "reasoning")
REFERENCE = dt.datetime(2001, 1, 1, tzinfo=dt.timezone.utc)
DESTINATION = re.compile(r"(?:[A-Za-z0-9_.-]+@)?(?:[A-Za-z0-9][A-Za-z0-9_.-]*|\[[0-9a-fA-F:]+\])")
DEFAULTS = {
    "language": "english", "appIcon": "light", "showMenuBar": True, "showDock": True, "refreshPricesAutomatically": True,
    "polling": {}, "remoteHosts": [],
}
MENU_DEFAULTS = {"label": "quota", "density": "compact", "measure": "used", "order": "configured",
                 "quotaWindowPreference": "fiveHour"}
RUNTIME_FILES = ("token_usage_agent.py", "token_usage.py", "portable_accounts.py", "portable_profiles.py", "extended_scan.py", "extended_logs.py", "extended_sqlite.py", "extended_hooks.py", "lmstudio_reader.py")
GITHUB_REPOSITORY = "ReFac/All-Token-Usage"
GITHUB = f"https://github.com/{GITHUB_REPOSITORY}"
GITHUB_RELEASE = f"https://api.github.com/repos/{GITHUB_REPOSITORY}/releases/latest"
SERVER_ASSET = "All-Token-Usage-server.zip"
LEGACY_SERVER_ASSET = "Clis-Token-Usage-server.zip"
SIGNING_PUBLIC_KEY = "DSSB65hsVNP2FnR26cKjM1pV00EjOKNM0/6hhMoUFzM="


def status_quota_enabled(menu):
    status_quota = menu.get("showStatusQuota")
    if status_quota is None:
        status_quota = menu.get("showPlanQuota")
    return status_quota is not False


def status_quota_name(provider):
    return {"codex": "Codex", "antigravity": "agy", "cursor": "cursor-agent", "minimax": "mmx",
            "qoder": "qodercli", "qoder-cn": "qodercn"}.get(provider, provider)


def activity_calendar_months(config, menu=False):
    keys = ("menuCalendarMonths", "calendarMonths") if menu else ("calendarMonths",)
    for key in keys:
        value = config.get(key)
        if type(value) is int and 3 <= value <= 12:
            return value
    return 5


def set_overview_calendar_months(config, value):
    previous_menu = activity_calendar_months(config, menu=True)
    config["calendarMonths"] = value
    if activity_calendar_months(config, menu=True) != previous_menu:
        config["menuCalendarMonths"] = previous_menu


def set_menu_plan_quota(menu, enabled):
    previous = menu.get("showPlanQuota") is not False
    if enabled != previous and menu.get("showStatusQuota") is None:
        # Preserve the inline setting inherited by a legacy configuration.
        menu["showStatusQuota"] = previous
    menu["showPlanQuota"] = enabled


def data_root():
    custom = os.environ.get("TOKEN_USAGE_DATA_DIR")
    if custom:
        return Path(custom).expanduser()
    if os.name == "nt":
        return Path(os.environ.get("LOCALAPPDATA", Path.home())) / "CLI Token Usage"
    if sys.platform == "darwin":
        home = Path(os.environ.get("CFFIXED_USER_HOME", Path.home()))
        return home / "Library" / "Application Support" / "CLI Token Usage"
    return Path(os.environ.get("XDG_DATA_HOME", Path.home() / ".local" / "share")) / "cli-token-usage"


def runtime_command(arguments, worker=False):
    if getattr(sys, "frozen", False):
        return [sys.executable, "--agent" if worker else "--cli", *arguments]
    script = "token_usage_agent.py" if worker else "token_usage.py"
    return [sys.executable, str(Path(__file__).resolve().with_name(script)), *arguments]


def runtime_directory():
    if getattr(sys, "frozen", False):
        bundled = Path(sys.executable).resolve().parent.parent / "remote"
        return Path(os.environ.get("TOKEN_USAGE_RUNTIME_DIR", bundled))
    return Path(__file__).resolve().parent


class Store:
    UNCHANGED = object()

    def __init__(self, root):
        self.root = root

    def read(self, name, default):
        try:
            return json.loads((self.root / name).read_bytes())
        except FileNotFoundError:
            return default

    @contextlib.contextmanager
    def lock(self):
        self.root.mkdir(mode=0o700, parents=True, exist_ok=True)
        with (self.root / ".lock").open("ab+") as stream:
            if os.name == "nt":
                import msvcrt
                if stream.seek(0, os.SEEK_END) == 0:
                    stream.write(b"\0")
                    stream.flush()
                stream.seek(0)
                msvcrt.locking(stream.fileno(), msvcrt.LK_LOCK, 1)
            else:
                import fcntl
                fcntl.flock(stream.fileno(), fcntl.LOCK_EX)
            yield

    def mutate(self, name, default, update):
        with self.lock():
            value = self.read(name, default)
            if update(value) is self.UNCHANGED:
                return value
            with tempfile.NamedTemporaryFile(dir=self.root, prefix=".temp-", delete=False) as stream:
                temporary = Path(stream.name)
                stream.write(json.dumps(value, ensure_ascii=True, separators=(",", ":")).encode())
            try:
                for attempt in range(6):
                    try:
                        os.replace(temporary, self.root / name)
                        break
                    except PermissionError:
                        # Windows may hold a read handle while the desktop and CLI share this store.
                        if os.name != "nt" or attempt == 5:
                            raise
                        time.sleep(0.02 * (attempt + 1))
            finally:
                temporary.unlink(missing_ok=True)
            return value

    def settings(self):
        settings = {**DEFAULTS, **self.read("settings.json", {})}
        settings["menuBarOptions"] = {**MENU_DEFAULTS, **(settings.get("menuBarOptions") or {})}
        return settings

    def observations(self):
        return {"sources": {}, "accounts": {}, "remoteStatus": {}, **self.read("observations.json", {})}


def as_date(raw):
    stamp = agent.timestamp(raw)
    return dt.datetime.fromisoformat(stamp.replace("Z", "+00:00")) if stamp else None


def wire_date(value):
    return value.astimezone(dt.timezone.utc).isoformat().replace("+00:00", "Z")


def output_token_speed(rows):
    minutes = {}
    missing = 0
    for row in rows:
        count = row["tokens"].get("output")
        stamp = row.get("_desktopDate") or as_date(row.get("timestamp"))
        if count is None or stamp is None:
            missing += 1
        elif count > 0:
            minute = stamp.astimezone(dt.timezone.utc).replace(second=0, microsecond=0)
            minutes[minute] = minutes.get(minute, 0) + count
    result = {"activeMinutes": len(minutes), "average": None, "peak": None,
              "latestHour": [], "missingEvents": missing}
    if minutes:
        peak = max(minutes, key=lambda minute: (minutes[minute], minute))
        latest = max(minutes)
        recent = [latest - dt.timedelta(minutes=offset) for offset in range(59, -1, -1)]
        result.update(average=sum(minutes.values()) / len(minutes),
                      peak={"start": wire_date(peak), "tokens": minutes[peak]},
                      latestHour=[{"start": wire_date(minute), "tokens": minutes.get(minute, 0)} for minute in recent])
    return result


def live_speed_interval(config):
    value = config.get("liveSpeedSeconds")
    return value if type(value) is int and 15 <= value <= 60 else 15


class LiveOutputObserver:
    def __init__(self):
        self.known = {}
        self.deltas = []
        self.cache = {}
        self.remote_pool = None
        self.remote_reads = {}
        self.inventory = []

    def read(self, store, config, origin="all", provider=None, cached=None, refresh_remote=False):
        start = dt.datetime.now(dt.timezone.utc) - dt.timedelta(minutes=3)
        options = config.get("sourceOptions") or {}
        observations = store.observations()
        remotes = observations.get("hostSettings") or {}
        self.inventory = observations.get("inventory") or []
        hosts = {row["destination"] for row in config["remoteHosts"]}
        rows = {}

        def add(incoming):
            for row in incoming:
                stamp = row.get("_desktopDate") or as_date(row.get("timestamp"))
                if stamp is None or stamp < start:
                    continue
                if row["eventID"].startswith("cursor-dashboard:"):
                    continue
                tool = row["provider"]
                host = row.get("origin")
                selection = "remote:" + host if host else "local"
                if origin not in ("all", selection) or provider not in (None, tool):
                    continue
                if not host_cli_switch(config, tool, host, "usageEnabled"):
                    continue
                source = options.get(tool, {}) if not host else (
                    (remotes.get(host, {}).get("sources") or {}).get(tool, {}).get("preference", {}))
                if (host and host not in hosts) or source.get("mode") == "removed":
                    continue
                output = row["tokens"].get("output")
                if output is not None:
                    key = record_id(row)
                    prior = rows.get(key)
                    if prior is None:
                        rows[key] = {**row, "_desktopDate": stamp}
                    else:
                        if output >= prior["tokens"]["output"]:
                            rows[key] = {**row, "_desktopDate": stamp}
                        for field in ("title", "parentConversationID", "parentTitle"):
                            if value := row.get(field) or prior.get(field):
                                rows[key][field] = value

        add(records(store) if cached is None else cached)
        if refresh_remote and origin != "local":
            for host in sorted(hosts):
                if origin in ("all", f"remote:{host}"):
                    add(self.remote_output(host))
        if origin in ("all", "local"):
            secrets = Store(store.root / "Credentials")
            profiles = portable_profiles.registry(store)["profiles"]
            for tool in ("codex", "claude", "antigravity", "grok", "cursor", "opencode", "zcode", "kimi"):
                option = options.get(tool, {})
                if (provider not in (None, tool) or option.get("mode") == "removed"
                        or not host_cli_switch(config, tool, None, "usageEnabled")):
                    continue
                add(agent.scan(tool, status={}, override=option.get("path"), recent_since=start, recent_cache=self.cache))
                for profile in profiles:
                    if profile["provider"] != tool:
                        continue
                    try:
                        env = portable_profiles.profile_environment(store, secrets, profile, os.environ)
                        add(agent.scan(tool, status={}, environment=env, recent_since=start, recent_cache=self.cache))
                    except (OSError, ValueError, KeyError):
                        continue
            self.cache = {key: cached for key, cached in self.cache.items()
                          if max(cached[0][0], cached[0][2]) / 1_000_000_000 >= start.timestamp()}
        ranks = {}
        preferred = [(row, source_priority(row)) for row in rows.values()]
        for _, priority in preferred:
            if priority:
                group, rank = priority
                ranks[group] = max(ranks.get(group, rank), rank)
        return [row for row, priority in preferred if not priority or ranks[priority[0]] == priority[1]]

    def remote_output(self, host):
        if self.remote_pool is None:
            self.remote_pool = ThreadPoolExecutor(max_workers=4)
        entries, runner, future, next_read = self.remote_reads.get(host, ([], None, None, 0))
        now = time.monotonic()
        if future is not None and future.done():
            try:
                runner, entries = future.result()
                next_read = now
            except (OSError, ValueError, subprocess.SubprocessError):
                entries, runner, next_read = [], None, now + 30
            future = None
        if future is None and now >= next_read:
            future = self.remote_pool.submit(fetch_live_remote, host, runner)
            next_read = now + 1
        self.remote_reads[host] = entries, runner, future, next_read
        return entries

    def sample(self, rows, now, interval):
        window = max(30, interval * 2)
        start = now - dt.timedelta(seconds=window)
        self.known = {key: seen for key, seen in self.known.items() if (now - seen[1]).total_seconds() < 300}
        self.deltas = [item for item in self.deltas if start < item[0] <= now]
        for row in rows:
            stamp = row["_desktopDate"]
            if stamp > now:
                continue
            key = record_id(row)
            count = row["tokens"]["output"]
            before = self.known.get(key)
            self.known[key] = (max(before[0] if before else 0, count), now)
            added = count - (before[0] if before else 0)
            reported = now if before else stamp
            if added > 0 and reported > start:
                self.deltas.append((reported, row, added))
        groups = {}
        if not self.deltas:
            return {"sampledAt": wire_date(now), "windowSeconds": window, "sessions": []}
        metadata = [row for _, row, _ in self.deltas] + rows
        root, _ = conversation_hierarchy(metadata, self.inventory)
        names = conversation_titles(metadata, self.inventory)
        for _, row, amount in self.deltas:
            identity = tuple(row.get(field) for field in ("provider", "conversationID", "origin", "model"))
            session = groups.setdefault(identity, dict(zip(("provider", "conversationID", "origin", "model"), identity),
                                                        output=0, title=names.get(root(conversation_key(row)))))
            session["output"] += amount
        sessions = sorted(groups.values(), key=lambda row: (-row["output"], row["provider"], row["conversationID"]))
        return {"sampledAt": wire_date(now), "windowSeconds": window, "sessions": sessions}


def storage_date(raw):
    value = as_date(raw)
    return (value - REFERENCE).total_seconds() if value else None


def read_storage_date(value):
    if type(value) in (int, float):
        try:
            return wire_date(REFERENCE + dt.timedelta(seconds=value))
        except (OverflowError, ValueError):
            return None
    return agent.timestamp(value)


def normalize(record):
    if not isinstance(record, dict) or record.get("provider") not in PROVIDERS:
        raise ValueError("Invalid usage provider")
    for key in ("eventID", "conversationID"):
        if not isinstance(record.get(key), str) or not record[key]:
            raise ValueError("Usage requires a conversation and event ID")
    tokens = record.get("tokens")
    if not isinstance(tokens, dict):
        raise ValueError("Usage requires token counts")
    clean = {key: tokens[key] for key in TOKEN_KEYS if tokens.get(key) is not None}
    if not clean or any(type(value) is not int or not 0 <= value <= agent.MAX_COUNT for value in clean.values()):
        raise ValueError("Invalid token counts")
    if clean.get("input") is not None and (clean.get("cachedInput", 0) + clean.get("cacheWrite", 0)) > clean["input"]:
        raise ValueError("Cache counters cannot exceed input")
    if clean.get("output") is not None and clean.get("reasoning", 0) > clean["output"]:
        raise ValueError("Reasoning counter cannot exceed output")
    result = {key: record[key] for key in ("provider", "conversationID", "eventID")}
    if "reportedCostUSD" in record:
        amount = record["reportedCostUSD"]
        if type(amount) not in (int, float) or not math.isfinite(amount) or amount < 0:
            raise ValueError("Invalid reported cost")
        result["reportedCostUSD"] = amount
    result["tokens"] = clean
    for key in ("model", "title", "project", "origin", "modelVendor", "source", "parentConversationID", "parentTitle", "agentID"):
        if isinstance(record.get(key), str) and record[key]:
            result[key] = record[key]
    if record.get("isAutomaticReview") is True:
        result["isAutomaticReview"] = True
    if record.get("timestamp") is not None:
        date = agent.timestamp(record["timestamp"])
        if not date:
            raise ValueError("Invalid usage timestamp")
        result["timestamp"] = date
    if isinstance(record.get("cacheWriteLong"), int) and 0 <= record["cacheWriteLong"] <= clean.get("cacheWrite", 0):
        result["cacheWriteLong"] = record["cacheWriteLong"]
    return result


def record_id(record):
    parts = (record["provider"], record["conversationID"], record.get("origin", ""), record["eventID"])
    return "".join(f"{len(value.encode())}:{value}" for value in parts)


def conversation_key(record):
    return record["provider"], record["conversationID"], record.get("origin", "")


def source_priority(record):
    prefix = record["eventID"].partition(":")[0]
    if record["provider"] == "grok":
        rank = {"native-turn": 3, "native-update": 2, "headless": 1}.get(prefix)
        return (conversation_key(record), rank) if rank else None
    if record["provider"] == "cursor" and record.get("source") == "ide":
        value = record.get("timestamp")
        seconds = value if isinstance(value, (int, float)) else storage_date(value) if value else None
        day = seconds // 86400 if seconds is not None else None
        return (*conversation_key(record), day), {"cursor-dashboard": 1, "cursor-hook": 2}.get(prefix, 3)
    return None


def records(store):
    result = []
    for row in store.read("usage.json", {}).values():
        if row.get("timestamp") is not None:
            row["timestamp"] = read_storage_date(row["timestamp"])
        result.append(row)
    return result


def merge(store, incoming):
    if not incoming:
        return 0
    if executable := agent.rust_executable():
        try:
            payload = json.dumps([normalize(row) for row in incoming], ensure_ascii=True, separators=(",", ":"))
            environment = {**os.environ, "TOKEN_USAGE_DATA_DIR": str(store.root)}
            result = subprocess.run([executable, "__merge-usage"], input=payload.encode(),
                                    env=environment, capture_output=True, timeout=60, check=True)
            updated = json.loads(result.stdout)
            if type(updated) is int and updated >= 0:
                return updated
        except (OSError, ValueError, subprocess.SubprocessError):
            pass
    updates = 0

    def edit(existing):
        nonlocal updates
        priorities = {}
        obsolete = []
        for row in incoming:
            target = source_priority(row)
            if target:
                key, rank = target
                priorities[key] = max(rank, priorities.get(key, 0))
        if priorities:
            for row in existing.values():
                target = source_priority(row)
                if target and target[0] in priorities:
                    key, rank = target
                    priorities[key] = max(rank, priorities[key])
            obsolete = [key for key, row in existing.items()
                        if (target := source_priority(row)) and target[1] < priorities.get(target[0], 0)]
            for key in obsolete:
                del existing[key]
        for source in incoming:
            row = normalize(source)
            target = source_priority(row)
            if target and target[1] < priorities.get(target[0], 0):
                continue
            if row.get("timestamp") is not None:
                row["timestamp"] = storage_date(row["timestamp"])
            key = record_id(row)
            old = existing.get(key)
            if old:
                for field in ("title", "parentConversationID", "parentTitle", "agentID", "isAutomaticReview"):
                    if old.get(field) and field not in row:
                        row[field] = old[field]
            if old and row["provider"] == "claude" and old["tokens"].get("output", 0) > row["tokens"].get("output", 0):
                continue
            if old != row:
                existing[key] = row
                updates += 1
        if not updates and not obsolete:
            return Store.UNCHANGED

    store.mutate("usage.json", {}, edit)
    return updates


def provider(value):
    exact = next((key for key, title in NAMES.items() if title.casefold() == value.strip().casefold()), None)
    if exact is not None:
        return exact
    folded = re.sub(r"[^a-z0-9]", "", value.lower())
    aliases = {"claudecode": "claude", "codexcli": "codex", "pidots": "dots", "astudio": "acode",
               "grokbuild": "grok", "grokbuilddesktop": "cursor", "kimicli": "kimi", "kimicode": "kimi", "copilotcli": "copilot",
               "githubcopilot": "copilot", "githubcopilotchat": "copilot-chat", "copilototel": "copilot-chat"}
    value = aliases.get(folded, next((key for key, title in NAMES.items()
                       if folded in (re.sub(r"[^a-z0-9]", "", title.lower()), key.replace("-", ""))), value.lower()))
    if value not in PROVIDERS:
        raise argparse.ArgumentTypeError("Unknown provider " + value)
    return value


def duration(value):
    value = value.strip().lower().translate(str.maketrans("“”″＂‘’′＇", '""""' + "''''"))
    if value == "off":
        return None
    if value == "default":
        return DEFAULT_POLLING_SECONDS
    try:
        match = re.fullmatch(r"""([0-9]+)\s*["']\s*([0-9]+)["']?""", value)
        if match:
            minutes, seconds = map(int, match.groups())
            if seconds >= 60:
                raise ValueError()
            amount = minutes * 60 + seconds
        else:
            if not re.fullmatch(r"(?:[0-9]+(?:\.[0-9]+)?|\.[0-9]+)", value):
                raise ValueError()
            exact = Decimal(value) * 60
            if not 15 <= exact <= 86_400:
                raise ValueError()
            amount = int(exact.quantize(Decimal(1), rounding=ROUND_HALF_UP))
        if 15 <= amount <= 86_400:
            return amount
    except (InvalidOperation, ValueError):
        pass
    raise argparse.ArgumentTypeError('Enter 0.25–1,440 minutes, e.g. 4.5 or 4"30, off, or default.')


def displayed_duration(seconds, zh):
    if seconds is None:
        return "关闭" if zh else "Off"
    minutes, remainder = divmod(seconds, 60)
    if remainder % 3 == 0:
        value = format((Decimal(seconds) / 60).normalize(), "f")
    else:
        value = f'{minutes}"{remainder:02d}'
    return value + (" 分钟" if zh else " min")


def display_order(config):
    return list(dict.fromkeys([item for item in config.get("providerOrder") or [] if item in PROVIDERS] + list(PROVIDERS)))


def overview_providers(config, selected=None):
    options = config.get("sourceOptions") or {}
    return {name for name in PROVIDERS if (not selected or name == selected)
            and options.get(name, {}).get("mode") != "removed"}


def host_cli_switch(config, provider, origin, field):
    host = "remote:" + origin if origin else "local"
    return (config.get("hostCLISwitches") or {}).get(host + "/" + provider, {}).get(field) is not False


def polling_for(config, name):
    if name in (config.get("polling") or {}):
        # Swift's synthesized Codable omits explicitly disabled fields.
        current = config["polling"][name]
        return {key: current.get(key) for key in ("usageSeconds", "quotaSeconds")}
    return {"usageSeconds": DEFAULT_POLLING_SECONDS, "quotaSeconds": DEFAULT_POLLING_SECONDS}


def set_host_polling(store, name, usage, quota):
    updates = {}
    for field, value in (("usageSeconds", usage), ("quotaSeconds", quota)):
        if value is None:
            continue
        if value != "off" and (not re.fullmatch(r"[0-9]{1,5}", value) or not 15 <= int(value) <= 86_400):
            raise ValueError("Invalid polling interval.")
        updates[field] = None if value == "off" else int(value)
    if not updates or name not in (*PROVIDERS, "all"):
        raise ValueError("Choose a CLI and at least one polling interval.")

    def edit(config):
        for selected in PROVIDERS if name == "all" else (name,):
            fields = {key: value for key, value in updates.items()
                      if name != "all" or selected in (USAGE_PROVIDERS if key == "usageSeconds" else QUOTA_PROVIDERS)}
            if fields:
                current = polling_for(config, selected)
                config.setdefault("polling", {})[selected] = {**current, **fields}

    return store.mutate("settings.json", dict(DEFAULTS), edit)


def toggle(value):
    return value.lower() == "on"


def show_json(value, compact=False):
    print(json.dumps(value, ensure_ascii=True, indent=None if compact else 2,
                     separators=(",", ":") if compact else None, sort_keys=not compact), flush=True)


def safe(text):
    return "".join(character for character in str(text) if ord(character) >= 32 and not 127 <= ord(character) <= 159)


def ssh_configuration():
    raw = os.environ.get("TOKEN_USAGE_SSH_CONFIG")
    if not raw:
        return []
    path = Path(raw)
    if not path.is_absolute():
        raise ValueError("TOKEN_USAGE_SSH_CONFIG must be an absolute path")
    return ["-F", str(path)]


def native_ssh(request, timeout):
    executable = agent.rust_executable()
    if executable is None:
        return None  # Standalone Python distribution on a legacy host.
    completed = subprocess.run([executable, "__ssh"], input=json.dumps(request).encode("utf-8"),
                               capture_output=True, timeout=timeout, check=False)
    if completed.returncode:
        raise OSError("The native SSH runtime failed")
    reply = json.loads(completed.stdout)
    if reply.get("error"):
        raise OSError(reply["error"])
    return reply["result"]


def ssh_hosts():
    result = native_ssh({"op": "discover", "home": str(Path.home())}, 15)
    if result is not None:
        return result
    directory = Path.home() / ".ssh"
    config = ssh_configuration()
    pending = [Path(config[-1]) if config else directory / "config"]
    aliases, visited = set(), set()
    while pending and len(visited) < 128:
        path = pending.pop().resolve()
        if path in visited:
            continue
        visited.add(path)
        try:
            if path.stat().st_size > 1_048_576:
                continue
            lines = path.read_text(encoding="utf-8").splitlines()
        except (OSError, UnicodeError):
            continue
        for line in lines:
            try:
                words = shlex.split(re.sub(r"^\s*(host|include)\s*=\s*", r"\1 ", line, flags=re.I),
                                    comments=True, posix=os.name != "nt")
            except ValueError:
                continue
            if not words:
                continue
            keyword, *rest = words
            if keyword.lower() == "host":
                aliases.update(word for word in rest if "@" not in word and DESTINATION.fullmatch(word))
            elif keyword.lower() == "include":
                for match in rest:
                    item = Path(match.strip('"')).expanduser()
                    pending.extend(Path(name) for name in glob.glob(str(item if item.is_absolute() else directory / item))[:128])
    return sorted(aliases, key=str.casefold)


def ssh(host, command, payload=None):
    if command and command[0] in ("@atu-ssh-v1", "@atu-native-v1", "token-usage-agent"):
        size = 1 if command[0] == "token-usage-agent" else 3
        result = native_ssh({"op": "execute", "host": host, "runner": command[:size],
                             "args": command[size:], "timeout": 90}, 100)
        if result is not None:
            return subprocess.CompletedProcess(command, result["status"], json.dumps(result["output"]).encode())
    if not DESTINATION.fullmatch(host):
        raise ValueError("Enter an SSH alias or user@host")
    executable = shutil.which("ssh")
    if not executable:
        raise OSError("OpenSSH client is not installed")
    args = [executable, *ssh_configuration(), "-o", "BatchMode=yes", "-o", "ConnectTimeout=8",
            "-o", "StrictHostKeyChecking=yes", "--", host, *command]
    local_only = extended_scan.extended_sqlite.TRAE_PROCESS_ENVIRONMENT
    environment = {key: value for key, value in os.environ.items() if key not in local_only}
    return subprocess.run(args, input=payload or b"", stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                          timeout=45, check=False, env=environment)


def ssh_runner(host):
    directory = runtime_directory()
    result = native_ssh({"op": "prepare", "host": host, "runtime": str(directory)}, 185)
    if result is not None:
        return result
    files = {}
    for name in RUNTIME_FILES:
        path = directory / name
        if path.is_file():
            files[name] = base64.b64encode(path.read_bytes()).decode("ascii")
    if "token_usage_agent.py" not in files:
        return ["token-usage-agent"]
    wire = json.dumps(files, sort_keys=True, separators=(",", ":")).encode()
    digest = hashlib.sha256(wire).hexdigest()
    prelude = f'''import hashlib,pathlib,sys
if sys.version_info < (3,9): sys.exit(91)
if sys.platform == "darwin":
    import platform
    if platform.machine() != "arm64" or int(platform.mac_ver()[0].split(".")[0]) < 26: sys.exit(91)
digest = {digest!r}
base = pathlib.Path.home()/'.cli-token-usage'/'ssh'
target = base/digest
def valid():
    try:
        return (target/'.verified').read_text(encoding='ascii') == digest and (target/'token_usage_agent.py').is_file()
    except OSError:
        return False
'''

    def command(python, script):
        code = base64.b64encode((prelude + script).encode()).decode("ascii")
        return [*python, "-c", f'"exec(__import__(\'base64\').b64decode(\'{code}\'))"']

    for python in (["python3"], ["py", "-3"], ["python"]):
        status = ssh(host, command(python, "print('TOKEN_USAGE_READY' if valid() else 'TOKEN_USAGE_INSTALL')"))
        if status.returncode == 255:
            raise OSError("SSH authentication or host verification failed")
        message = status.stdout.strip().splitlines()
        if status.returncode != 0 or not message:
            continue
        if message[-1] == b"TOKEN_USAGE_INSTALL":
            script = '''import base64,json,shutil,tempfile
wire = sys.stdin.buffer.read(8000000)
if hashlib.sha256(wire).hexdigest() != digest: sys.exit(92)
files = json.loads(wire)
if 'token_usage_agent.py' not in files or files.keys()-{'token_usage_agent.py','token_usage.py','portable_accounts.py','portable_profiles.py','extended_scan.py','extended_sqlite.py','extended_logs.py','extended_hooks.py','lmstudio_reader.py'}: sys.exit(93)
base.mkdir(parents=True,exist_ok=True,mode=0o700)
stage = pathlib.Path(tempfile.mkdtemp(prefix='install-',dir=base))
try:
    for name,value in files.items():
        (stage/name).write_bytes(base64.b64decode(value,validate=True))
        (stage/name).chmod(0o600)
    (stage/'.verified').write_text(digest,encoding='ascii')
    try:
        stage.rename(target)
    except OSError:
        if not valid(): raise
finally:
    if stage.exists(): shutil.rmtree(stage)
print('TOKEN_USAGE_READY')
'''
            installed = ssh(host, command(python, script), wire)
            if installed.returncode or not installed.stdout.strip().endswith(b"TOKEN_USAGE_READY"):
                raise OSError("SSH connected, but the remote collector could not be installed")
        elif message[-1] != b"TOKEN_USAGE_READY":
            continue
        return command(python, """import runpy
if not valid(): sys.exit(94)
runner=target/'token_usage_agent.py'
sys.path.insert(0,str(target))
sys.argv[0]=str(runner)
runpy.run_path(str(runner),run_name='__main__')
""")
    raise OSError("SSH connected, but Python 3.9 or later was not found on the remote host")


def fetch_live_remote(host, runner):
    runner = runner or ssh_runner(host)
    result = ssh(host, [*runner, "live"])
    if result.returncode != 0 or len(result.stdout) > 16 * 1024 * 1024:
        raise OSError("Could not read recent output from this SSH host.")
    received = json.loads(result.stdout)
    if not isinstance(received, list):
        raise ValueError("Invalid recent usage response.")
    rows = []
    for row in received:
        try:
            rows.append({**normalize(row), "origin": host})
        except ValueError:
            continue
    return runner, rows


def fetch_remote(host, providers):
    received, runner = [], None
    status = "Connected"
    try:
        runner = ssh_runner(host)
        if runner[0] in ("@atu-ssh-v1", "@atu-native-v1", "token-usage-agent"):
            rows = native_ssh({"op": "fetch", "host": host, "runner": runner, "providers": providers}, 165)
            if rows is not None:
                readings = [event for row in rows for event in row["records"]]
                inventory = next((row.get("inventory") for row in rows if row["provider"] == "cursor"), None)
                status = next((row["error"] for row in rows if row.get("error")), status)
                return readings, status, inventory
        grouped = {}
        if len(providers) > 1:
            result = ssh(host, [*runner, "batch", *providers])
            if result.returncode:
                raise OSError("The remote source scan failed")
            grouped = json.loads(result.stdout)
        for name in providers:
            if len(providers) == 1:
                result = ssh(host, [*runner, "scan", "--provider", name])
                if result.returncode:
                    raise OSError(f"Collector returned exit {result.returncode} for {name}")
                parsed = json.loads(result.stdout)
            else:
                entry = grouped.get(name, {})
                parsed = entry.get("records")
                if entry.get("failures"):
                    status = "Some remote sources could not be read"
            if not isinstance(parsed, list):
                raise ValueError("Remote collector returned the wrong data format")
            for record in parsed:
                record = normalize(record)
                if record["provider"] == name:
                    record["origin"] = host
                    received.append(record)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        status = safe(error)
    inventory = fetch_remote_cursor_inventory(host, runner) if runner and "cursor" in providers else None
    return received, status, inventory


def fetch_host_settings(host, refresh=False, polling=None, force_quota=None):
    try:
        runner = ssh_runner(host)
        reply = ssh(host, [*runner, "metadata", *(["--refresh"] if refresh else []), *(polling or []),
                           *(["--force-quota", force_quota] if force_quota else [])])
        if reply.returncode:
            raise OSError("The remote collector could not read host settings.")
        reading = clean_host_settings(json.loads(reply.stdout))
        return reading, "Connected"
    except (OSError, ValueError, TypeError, subprocess.SubprocessError) as error:
        return None, safe(error)


def update_remote_polling(store, host, provider, usage, quota):
    if host not in {item["destination"] for item in store.settings()["remoteHosts"]}:
        raise ValueError("Choose a configured SSH host.")
    flags = ["--polling-provider", provider]
    for flag, value in (("--usage-seconds", usage), ("--quota-seconds", quota)):
        if value is not None:
            flags.extend((flag, value))
    reading, status = fetch_host_settings(host, polling=flags)
    if reading is None:
        raise ValueError(status)

    save_remote_readings(store, {host: (reading, status)})
    return reading


def save_remote_readings(store, results):
    def save(state):
        current = {item["destination"] for item in store.settings()["remoteHosts"]}
        readings = state.setdefault("hostSettings", {})
        errors = state.setdefault("hostSettingsStatus", {})
        for host, (reading, status) in results.items():
            if host not in current:
                continue
            if reading is None:
                errors[host] = status
            elif (readings.get(host, {}).get("checkedAt") or 0) <= (reading.get("checkedAt") or 0):
                readings[host] = reading
                errors.pop(host, None)

    store.mutate("observations.json", {}, save)


def fetch_remote_cursor_inventory(host, runner):
    # A legacy worker or a partial inventory failure leaves the last successful host inventory intact.
    try:
        reply = ssh(host, [*runner, "inventory", "--provider", "cursor"])
        if reply.returncode:
            return None
        rows = json.loads(reply.stdout)
    except (OSError, ValueError, subprocess.SubprocessError):
        return None
    if not isinstance(rows, list):
        return None
    inventory = {}
    for row in rows:
        if not isinstance(row, dict) or row.get("provider") != "cursor" or row.get("source") != "ide" \
                or not isinstance(row.get("conversationID"), str) or not row["conversationID"]:
            return None
        metadata = {"provider": "cursor", "source": "ide", "conversationID": row["conversationID"], "origin": host}
        for field in ("title", "project", "parentConversationID"):
            if isinstance(row.get(field), str) and row[field]:
                metadata[field] = row[field]
        if row.get("timestamp") is not None:
            stamp = agent.timestamp(row["timestamp"])
            if stamp is None:
                return None
            metadata["timestamp"] = stamp
        inventory[row["conversationID"]] = metadata
    return [inventory[key] for key in sorted(inventory)]


@contextlib.contextmanager
def skip_standalone_profile_discovery():
    key = "TOKEN_USAGE_SKIP_MANAGED"
    previous = os.environ.get(key)
    os.environ[key] = "1"
    try:
        yield
    finally:
        if previous is None:
            os.environ.pop(key, None)
        else:
            os.environ[key] = previous


class Collector:
    def __init__(self, store):
        self.store = store
        self.last_checked = {}
        self.hook_versions = {}
        self.last_quota_profile = {}
        self.last_prices = None
        self.last_host_quota = {}

    def tick(self, selector=None, mode="usage", force=False, refresh_pricing=True, origin="all"):
        config = self.store.settings()
        now = time.monotonic()
        sources, results, remote, observed_accounts = {}, [], {}, {}
        inventory_by_origin = {}
        registry = portable_profiles.registry(self.store)
        active = registry["active"]
        named = {(row["provider"], row["id"]): row for row in registry["profiles"]}
        cursor_reading = None
        remote_settings = self.store.observations().get("hostSettings") or {}
        secrets = Store(self.store.root / "Credentials")
        try:
            plans_changed = (secrets.root / "plans.json").stat().st_mtime_ns
        except OSError:
            plans_changed = None

        def due(name, kind, host=None):
            field = kind + "Seconds"
            remote_reading = (remote_settings.get(host) or {}).get("polling", {}) if host else None
            interval = (polling_for(config, name) if remote_reading is None
                        else remote_reading.get(name, {})).get(field, DEFAULT_POLLING_SECONDS)
            key = host, name, kind
            last = self.last_checked.get(key)
            selection = (active.get(name), plans_changed) if name == "cursor" else active.get(name)
            if kind == "quota" and self.last_quota_profile.get(name) != selection:
                last = None
            dirty = False
            if host is None and kind == "usage" and interval is not None and name in extended_hooks.PROVIDERS:
                try:
                    version = (self.store.root / "HookNotifications" / (name + ".stamp")).stat().st_mtime_ns
                    dirty = self.hook_versions.get(name) != version
                    self.hook_versions[name] = version
                except FileNotFoundError:
                    pass
            if force or dirty or interval is not None and (last is None or now - last >= interval):
                self.last_checked[key] = now
                if kind == "quota":
                    self.last_quota_profile[name] = selection
                return True
            return False

        choices = config.get("sourceOptions") or {}
        requested = [selector] if selector else display_order(config)
        candidates = [name for name in requested if choices.get(name, {}).get("mode") != "removed"]
        local = origin in ("all", "local")
        usage = [name for name in candidates if local and mode != "quota" and name in USAGE_PROVIDERS
                 and host_cli_switch(config, name, None, "usageEnabled") and due(name, "usage")]
        quota = [name for name in candidates if local and mode != "usage" and name in QUOTA_PROVIDERS and due(name, "quota")]
        if usage:
            profiles = [] if os.environ.get("TOKEN_USAGE_SKIP_MANAGED") else registry["profiles"]
            # This collector scans each managed profile itself to retain per-profile source diagnostics.
            with skip_standalone_profile_discovery():
                for name in usage:
                    path = choices.get(name, {}).get("path")
                    local = (agent.scan(name, status=sources, override=path) if path
                             else agent.scan(name, status=sources))
                    if name == "cursor":
                        cursor_inventory, ide_status = agent.scan_cursor_ide()
                        inventory_by_origin[None] = cursor_inventory
                        for key in ("files", "failures"):
                            sources[name][key] += ide_status[key]
                        if ide_status.get("note") and not sources[name].get("note"):
                            sources[name]["note"] = ide_status["note"]
                    for profile in profiles:
                        if profile["provider"] != name:
                            continue
                        reading = {}
                        environment = portable_profiles.profile_environment(self.store, secrets, profile, os.environ)
                        local.extend(agent.scan(name, status=reading, environment=environment))
                        for key in ("files", "failures"):
                            sources[name][key] += reading[name][key]
                    sources[name]["events"] = len({record_id(row) for row in local})
                    results.extend(local)
        for name in quota:
            if name == "codex":
                profiles = portable_profiles.codex_quota_rows(self.store, secrets, refresh=True)
                selected_row = next((item for item in profiles if item["id"] == (active.get("codex") or "default")), None)
                if selected_row:
                    observed_accounts[name] = selected_row["status"]
                continue
            if name in ("qoder", "qoder-cn"):
                source = {"id": name, "path": choices.get(name, {}).get("path"), "read": False, "quota": True}
                quota_reading = extended_scan.batch({
                    "home": str(agent.scan_home()), "environment": dict(os.environ), "sources": [source],
                }).get(name, {}).get("quota")
                if quota_reading:
                    observed_accounts[name] = quota_reading
                continue
            selected = active.get(name)
            try:
                profile = named[(name, selected)] if selected else None
                environment = portable_profiles.environment(self.store, secrets, name, os.environ, profile=profile)
            except (OSError, ValueError, KeyError, TypeError):
                observed_accounts[name] = {
                    "provider": name, "windows": [], "message": "The selected account configuration is unavailable.",
                    "checkedAt": (dt.datetime.now(dt.timezone.utc) - REFERENCE).total_seconds(),
                }
                continue
            if name == "cursor":
                credentials = accounts.cursor_usage_credentials(environment)
                observed_accounts[name] = accounts.probe(name, NAMES[name], self.store.root, environment,
                                                          cursor_credentials=credentials)
                cursor_reading = read_cursor_dashboard(credentials)
            else:
                observed_accounts[name] = accounts.probe(name, NAMES[name], self.store.root, environment)
        if "cursor" in usage and cursor_reading is None:
            cursor_reading = read_cursor_dashboard(cursor_usage_credentials(self.store))
        if origin != "local" and mode != "quota":
            for host in config.get("remoteHosts", []):
                destination = host["destination"]
                if origin not in ("all", "remote:" + destination):
                    continue
                sources_remote = (remote_settings.get(destination) or {}).get("sources") or {}
                selected = [name for name in requested if name in USAGE_PROVIDERS
                            and ((sources_remote.get(name) or {}).get("preference") or {}).get("mode") != "removed"
                            and host_cli_switch(config, name, destination, "usageEnabled")
                            and due(name, "usage", destination)]
                if not selected:
                    continue
                actual, status, inventory = fetch_remote(destination, selected)
                results.extend(actual)
                remote[destination] = status
                if inventory is not None:
                    inventory_by_origin[destination] = inventory
        if origin != "local" and mode != "usage":
            readers = []
            for host in config.get("remoteHosts", []):
                destination = host["destination"]
                if origin not in ("all", "remote:" + destination):
                    continue
                intervals = [values.get("quotaSeconds") for name, values in
                             (remote_settings.get(destination) or {}).get("polling", {}).items()
                             if name in QUOTA_PROVIDERS]
                interval = min([900, *(seconds for seconds in intervals if type(seconds) is int and seconds >= 15)])
                if force or now - self.last_host_quota.get(destination, -10**9) >= interval:
                    self.last_host_quota[destination] = now
                    readers.append(destination)
            if readers:
                target = (selector or "all") if force else None
                with ThreadPoolExecutor(max_workers=4) as pool:
                    readings = dict(zip(readers, pool.map(lambda host: fetch_host_settings(
                        host, refresh=True, force_quota=target), readers)))
                save_remote_readings(self.store, readings)
        if usage or remote:
            merge(self.store, results)
        if usage or quota or remote:
            def edit(state):
                state.setdefault("sources", {}).update(sources)
                if cursor_reading:
                    save_cursor_dashboard(state, cursor_reading)
                if observed_accounts:
                    current = portable_profiles.registry(self.store)["active"]
                    selections = state.get("accountSelection") or {}
                    account_cache = state.setdefault("accounts", {})
                    for name, reading in observed_accounts.items():
                        selected = active.get(name)
                        if current.get(name) != selected:
                            continue
                        account_cache[name] = reading
                        if name == "cursor" and cursor_reading:
                            state["cursorQuotaCredential"] = cursor_reading[1]
                        if selected:
                            selections[name] = selected
                        else:
                            selections.pop(name, None)
                    state["accountSelection"] = selections
                state.setdefault("remoteStatus", {}).update(remote)
                if inventory_by_origin:
                    remaining = [row for row in state.get("inventory") or []
                                 if row.get("provider") != "cursor" or row.get("source") != "ide"
                                 or row.get("origin") not in inventory_by_origin]
                    for inventory in inventory_by_origin.values():
                        for row in inventory:
                            if row.get("timestamp"):
                                row = {**row, "timestamp": storage_date(row["timestamp"])}
                            remaining.append(row)
                    state["inventory"] = remaining
                if usage or remote:
                    state["scannedAt"] = (dt.datetime.now(dt.timezone.utc) - REFERENCE).total_seconds()
            self.store.mutate("observations.json", {}, edit)
        if (refresh_pricing and mode == "all" and not selector and config.get("refreshPricesAutomatically")
                and (self.last_prices is None or now - self.last_prices > 86_400)):
            self.last_prices = now
            catalog = self.store.read("prices.json", {})
            previous = catalog.get("lastAttemptAt")
            if previous is None or (dt.datetime.now(dt.timezone.utc) - REFERENCE).total_seconds() - previous >= 86_400:
                accounts.refresh_prices(self.store, REFERENCE)
        return self.store.observations()


def record_total(tokens):
    if "total" in tokens:
        return tokens["total"]
    if "input" in tokens and "output" in tokens:
        return tokens["input"] + tokens["output"]
    return None


def measure(row, key):
    tokens = row["tokens"]
    if key == "total":
        return record_total(tokens)
    if key == "cacheHit":
        return tokens.get("cachedInput")
    if key == "cacheMiss":
        known = tokens.get("input"), tokens.get("cachedInput")
        return known[0] - known[1] if None not in known else None
    if key == "cacheTokens":
        known = tokens.get("cachedInput"), tokens.get("cacheWrite")
        return sum(known) if None not in known else None
    return tokens.get(key)


def summarize(rows, catalog):
    keys = ("total", "input", "output", "cacheHit", "cacheMiss", "cacheWrite", "cacheTokens", "reasoning")
    totals = dict.fromkeys(keys, 0)
    known = dict.fromkeys(keys, 0)
    prices = catalog if isinstance(catalog, accounts.PriceIndex) else accounts.PriceIndex(catalog)
    priced_events = eligible = input_sum = hit_sum = 0
    cost = Decimal(0)
    for row in rows:
        for key in keys:
            value = measure(row, key)
            if value is not None:
                totals[key] += value
                known[key] += 1
        estimate = prices.price(row)
        if estimate is not None:
            cost += estimate
            priced_events += 1
        inputs = row["tokens"].get("input")
        hits = row["tokens"].get("cachedInput")
        if inputs is not None and hits is not None:
            input_sum += inputs
            hit_sum += hits
            eligible += 1
    count = len(rows)
    report = {key: {"sum": min(totals[key], agent.MAX_COUNT), "knownEvents": known[key],
                    "missingEvents": count - known[key], "overflowed": totals[key] > agent.MAX_COUNT}
              for key in keys}
    report["eventCount"] = count
    report["cacheHitRateEvents"] = eligible
    report["cacheHitRate"] = hit_sum / input_sum if 0 < input_sum <= agent.MAX_COUNT else None
    report["cost"] = {"estimatedUSD": float(cost), "pricedEvents": priced_events,
                      "unpricedEvents": count - priced_events}
    return report


def select(rows, args, family=None):
    since = getattr(args, "start", None)
    until = getattr(args, "until", None)
    if args.days and (since or until):
        raise ValueError("Choose --days or a date range")
    if since and until and since >= until:
        raise ValueError("The start must precede the end")
    if args.days:
        since = dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=args.days)
    for row in rows:
        if args.provider and row["provider"] != args.provider:
            continue
        if args.model and (row.get("model") or "Unknown model") != args.model:
            continue
        if (args.session and args.session not in (row["conversationID"], row.get("parentConversationID"), row.get("agentID"))
                and (family is None or family(row)[1] != args.session)):
            continue
        if since or until:
            stamp = as_date(row.get("timestamp"))
            if not stamp or (since and stamp < since) or (until and stamp >= until):
                continue
        if args.search and not any(args.search.casefold() in row.get(key, "").casefold()
                                   for key in ("model", "conversationID", "project", "title", "origin", "parentConversationID", "parentTitle", "agentID")):
            continue
        yield row


def group(rows, key):
    grouped = {}
    for row in rows:
        grouped.setdefault(key(row), []).append(row)
    return grouped


def conversation_hierarchy(rows, inventory):
    parents = {}
    for source in (inventory, rows):
        for row in source:
            key = conversation_key(row)
            parent = row.get("parentConversationID")
            if parent and parent != key[1]:
                parents[key] = (key[0], parent, key[2])
    roots = {}

    def root(key):
        current = key
        seen = set()
        while current in parents and current not in roots and current not in seen:
            seen.add(current)
            current = parents[current]
        resolved = min(seen) if current in seen else roots.get(current, current)
        for item in seen:
            roots[item] = resolved
        return resolved

    def family(row):
        key = conversation_key(row)
        if row.get("isAutomaticReview") and key not in parents:
            return key[0], "unlinked-reviews:" + (row.get("project") or ""), key[2]
        return root(key)

    return root, family


def conversation_titles(rows, inventory):
    titles = {}

    def remember(key, title):
        if isinstance(title, str) and (value := title.strip()) and value != key[1] and not re.fullmatch(
                r"[\da-f]{8}(?:-[\da-f]{4}){3}-[\da-f]{12}", value, re.I | re.ASCII):
            titles.setdefault(key, value)

    for row in inventory:
        remember(conversation_key(row), row.get("title"))
    for row in reversed(rows):
        key = conversation_key(row)
        remember(key, row.get("title"))
        if parent := row.get("parentConversationID"):
            remember((key[0], parent, key[2]), row.get("parentTitle"))
    return titles


def build_report(command, rows, catalog, order, inventory=(), sort_by="tokens", ascending=None,
                 include_session_models=True, include_summary=True):
    if not isinstance(catalog, accounts.PriceIndex):
        catalog = accounts.PriceIndex(catalog)

    def models_for(items):
        indexed = group(items, lambda row: (row["provider"], row.get("model"), row.get("modelVendor")))
        values = []
        for (name, model, vendor), events in indexed.items():
            latest = max((row.get("_desktopDate") or as_date(row["timestamp"])
                          for row in events if row.get("timestamp")), default=None)
            summary = summarize(events, catalog)
            total = summary["total"]
            metrics = {
                "tokens": total["sum"] if total["knownEvents"] and not total["overflowed"] else None,
                "cost": summary["cost"]["estimatedUSD"] if summary["cost"]["pricedEvents"] else None,
                "cacheHitRate": summary["cacheHitRate"], "recent": latest, "name": model.casefold() if model else None,
            }
            for field in ("input", "output", "cacheHit", "cacheMiss", "cacheWrite", "cacheTokens", "reasoning"):
                value = summary[field]
                metrics[field] = value["sum"] if value["knownEvents"] and not value["overflowed"] else None
            metrics["events"] = summary["eventCount"]
            row = {"name": model or "Unknown model", "provider": name, "modelVendor": vendor,
                   "usage": summary, "latest": wire_date(latest) if latest else None}
            values.append((metrics[sort_by], (model or "", name, vendor or ""), row))
        values.sort(key=lambda value: value[1])
        ordered = [item for item in values if item[0] is not None]
        descending = sort_by != "name" if ascending is None else not ascending
        ordered.sort(key=lambda value: value[0], reverse=descending)
        return [row for _, _, row in ordered] + [row for value, _, row in values if value is None]

    summary_rows = rows
    if command == "models":
        values = models_for(rows)
    elif command == "sessions":
        values = []
        summary_rows = []
        root, family = conversation_hierarchy(rows, inventory)
        indexed = {}
        for row in inventory:
            key = root(conversation_key(row))
            indexed.setdefault(key, []).append(row)
        measured = group(rows, family)
        for key, all_events in measured.items():
            name, identity, origin = key
            seen = {row.get("agentID") or row["conversationID"] for row in all_events
                    if any(amount > 0 for amount in row["tokens"].values())}
            if not seen:
                continue
            events = [row for row in all_events if (row.get("agentID") or row["conversationID"]) in seen]
            if include_summary:
                summary_rows.extend(events)
            entries = indexed.get(key, [])
            metadata = next((entry for entry in entries if conversation_key(entry) == key), {})
            events.sort(key=lambda value: value.get("timestamp") or "", reverse=True)
            main = next((row for row in all_events if row["conversationID"] == identity and not row.get("agentID")), {})
            reviews = bool(events) and not main and all(row.get("isAutomaticReview") for row in events)
            title = (metadata.get("title") or main.get("title")
                     or next((row["parentTitle"] for row in events if row.get("parentTitle")), None)
                     or ("Automatic reviews" if reviews else identity))
            members = sorted(seen - {identity})
            if identity in seen:
                members.insert(0, identity)
            values.append({
                "provider": name, "conversationID": identity, "origin": origin or None,
                "source": metadata.get("source") or next((row["source"] for row in events if row.get("source")), None),
                "name": title, "members": members,
                "project": metadata.get("project") or main.get("project") or next((row["project"] for row in events if row.get("project")), None),
                "latest": max(max((row.get("timestamp") or "" for row in entries if row["conversationID"] in seen), default=""), (events[0].get("timestamp") or "") if events else "") or None,
                "usage": summarize(events, catalog) if events else None,
                "models": models_for(events) if include_session_models else [],
            })
            if not include_session_models:
                values[-1]["modelNames"] = list(dict.fromkeys(row["model"] for row in events if row.get("model")))
        values.sort(key=lambda value: value["conversationID"])
        values.sort(key=lambda value: value.get("latest") or "", reverse=True)
    else:
        indexed = group(rows, lambda row: row["provider"])
        values = [{"provider": name, "name": NAMES[name], "usage": summarize(indexed[name], catalog)}
                  for name in order if name in indexed]
    return {"summary": summarize(summary_rows, catalog), "rows": values} if include_summary else {"rows": values}


def print_report(command, report, zh, model_columns=None):
    titles = {"overview": ("Usage overview", "用量概览"), "sessions": ("Conversation usage", "对话用量"),
              "models": ("Model usage", "模型用量")}
    labels = {"tokens": ("Tokens", "Token"), "input": ("Input", "输入"), "output": ("Output", "输出"),
              "cacheHit": ("Cache hit", "缓存命中"), "cacheMiss": ("Cache miss", "未命中缓存"),
              "cacheWrite": ("Cache write", "缓存写入"), "cacheTokens": ("Cache tokens", "缓存 Token"),
              "reasoning": ("Reasoning", "推理"), "cacheHitRate": ("Cache hit rate", "缓存命中率"),
              "cost": ("Estimated cost", "预估成本"), "events": ("Requests", "请求")}
    default_columns = tuple(key for key in labels if key != "events")
    columns = []
    if command == "models" and isinstance(model_columns, list):
        columns = list(dict.fromkeys(key for key in model_columns
                                     if isinstance(key, str) and (key in labels or key in ("name", "recent"))))

    def metric(summary, key):
        if key == "cacheHitRate":
            rate = summary.get(key)
            amount = f"{rate:.2%}" if rate is not None else "—"
            if rate is not None and summary["cacheHitRateEvents"] < summary["eventCount"]:
                amount += " +"
        elif key == "cost":
            cost = summary[key]
            amount = f"${cost['estimatedUSD']:.6f}".rstrip("0").rstrip(".") if cost["pricedEvents"] else "—"
        elif key == "events":
            amount = f"{summary['eventCount']:,}"
        else:
            value = summary["total" if key == "tokens" else key]
            amount = "—" if not value["knownEvents"] or value["overflowed"] else f"{value['sum']:,}"
            if amount != "—" and value["missingEvents"]:
                amount += " +"
        return labels[key][zh] + " " + amount

    def counts(summary):
        return " · ".join(metric(summary, key) for key in (columns or default_columns) if key in labels)

    def model_column(row, name, key):
        if key == "name":
            identity = [name, NAMES[row["provider"]]]
            if row.get("modelVendor"):
                identity.append(safe(row["modelVendor"]))
            return ("模型" if zh else "Model") + " " + " / ".join(identity)
        if key == "recent":
            return ("最近使用" if zh else "Last used") + " " + (row.get("latest") or "—")
        return metric(row["usage"], key)

    def item(row, indent):
        name = "未知模型" if zh and row["name"] == "Unknown model" else safe(row["name"])
        if columns:
            print(indent + " · ".join(model_column(row, name, key) for key in columns))
            return
        source = {"ide": "IDE", "cli": "CLI"}.get(row.get("source"))
        print(indent + " · ".join([name, *([source] if source else []),
                                    *[safe(row[key]) for key in ("origin", "modelVendor") if row.get(key)]]))
        if row.get("conversationID"):
            print(indent + "  " + safe(row["conversationID"]))
        children = [safe(member) for member in row.get("members", []) if member != row.get("conversationID")]
        if children:
            print(indent + "  " + ("子代理 ID" if zh else "Agent IDs") + " · " + ", ".join(children))
        print(indent + "  " + (counts(row["usage"]) if row["usage"] else
                              ("暂无 Token 用量" if zh else "Token usage unavailable")))
        for model in row.get("models", []):
            item(model, indent + "  ")

    print(titles[command][zh])
    summary = counts(report["summary"])
    if summary:
        print(summary)
    for row in report["rows"]:
        item(row, "  ")
    if report.get("planQuota"):
        print("套餐剩余额度" if zh else "Remaining plan allowance")
        print_accounts(report["planQuota"], False, zh)


def read_import(path, name):
    data = path.read_bytes()
    try:
        decoded = json.loads(data)
        entries = [normalize(row) for row in (decoded if isinstance(decoded, list) else [decoded])]
        return [row for row in entries if not name or row["provider"] == name]
    except (ValueError, UnicodeError):
        try:
            entries = [normalize(json.loads(line)) for line in data.splitlines() if line.strip()]
            return [row for row in entries if not name or row["provider"] == name]
        except (ValueError, UnicodeError):
            parsers = {"cursor": agent.cursor_file, "grok": agent.grok_capture, "codex": lambda source: agent.codex_file(source, {}),
                       "claude": agent.claude_file, "antigravity": agent.antigravity_transcript}
            if name not in parsers:
                raise ValueError("Provide canonical JSON/JSONL or a supported native usage file")
            return [row for row in parsers[name](path) if row]


def date_bound(raw):
    try:
        if re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", raw):
            return dt.datetime.fromisoformat(raw).astimezone()
        bound = dt.datetime.fromisoformat(raw.replace("Z", "+00:00"))
        if bound.tzinfo is not None:
            return bound
    except ValueError:
        pass
    raise argparse.ArgumentTypeError("Enter YYYY-MM-DD or an ISO 8601 timestamp with a timezone")


def query_options(parser):
    parser.add_argument("--from", dest="start", type=date_bound, help="Inclusive local date or timestamp with timezone")
    parser.add_argument("--until", type=date_bound, help="Exclusive local date or timestamp with timezone")
    parser.add_argument("--provider", type=provider, help="Only include this CLI")
    parser.add_argument("--model", help="Exact model ID")
    parser.add_argument("--session", help="Exact conversation ID")
    parser.add_argument("--search", default="", help="Search models and conversation metadata")
    parser.add_argument("--days", type=day_count, metavar="N", help="Limit to the last N days")
    parser.add_argument("--json", action="store_true", help="Print machine-readable output")
    parser.add_argument("--cached", action="store_true", help="Use saved readings without a new scan")


def day_count(value):
    days = int(value)
    if 1 <= days <= 36_500:
        return days
    raise argparse.ArgumentTypeError("Days must be between 1 and 36,500")


def argument_parser():
    root = argparse.ArgumentParser(prog="token-usage", description="Track tokens by CLI, conversation, model and host.")
    root.add_argument("--version", action="version", version=f"token-usage {VERSION}")
    sub = root.add_subparsers(dest="command", required=True)
    for command, description in {
        "overview": "Total usage and usage by CLI", "sessions": "Usage by conversation and model",
        "models": "Usage by model", "speed": "Recorded output tokens per minute",
        "sources": "Check local sources and remote connections",
        "accounts": "Account plans and quota windows", "scan": "Refresh usage and quota immediately",
        "watch": "Follow automatically refreshed usage and quotas",
    }.items():
        node = sub.add_parser(command, help=description, description=description)
        query_options(node)
        if command == "speed":
            node.add_argument("--live", action="store_true", help="Read output tokens reported by running CLI sessions")
            node.add_argument("--follow", action="store_true", help="Keep sampling live output")
        if command == "sources":
            node.add_argument("--all", action="store_true", help="Show the full tool catalog")
            node.add_argument("action", nargs="?", choices=("add", "remove", "restore", "path", "hooks", "notify"))
            node.add_argument("tool", nargs="?", type=provider, help="Tool ID to configure")
            node.add_argument("value", nargs="?", help="Local path, or hook status|enable|disable")
        if command == "models":
            node.add_argument("--sort", choices=("tokens", "cost", "cacheHitRate", "name", "recent", "input", "output", "cacheHit", "cacheMiss", "cacheWrite", "cacheTokens", "reasoning", "events"), default="tokens",
                              help="Sort by tokens (default), estimated cost, cache hit rate, model name, or last activity")
            direction = node.add_mutually_exclusive_group()
            direction.add_argument("--ascending", dest="ascending", action="store_true", help="Lowest or earliest first")
            direction.add_argument("--descending", dest="ascending", action="store_false", help="Highest or latest first")
            node.set_defaults(ascending=None)
        if command == "watch":
            node.add_argument("--every", type=int, choices=range(1, 61), default=5, metavar="DISPLAY_SECONDS")
    refresh = sub.add_parser("refresh", help="Refresh usage and account quotas immediately",
                             description="Refresh usage and account quotas immediately.")
    refresh.add_argument("--provider", type=provider, metavar="ID", help="Refresh only this CLI")
    refresh.add_argument("--json", action="store_true", help="Print machine-readable output")
    cmd = sub.add_parser("settings", help="Show or change shared preferences")
    cmd.add_argument("--json", action="store_true")
    prefs = cmd.add_subparsers(dest="setting")
    for key, values in (("language", ("system", "en", "zh-CN", "english", "simplifiedChinese")),
                        ("logo-style", ("official", "monochrome")), ("app-icon", ("dark", "light")), ("menu-bar", ("on", "off")),
                        ("menu-quota", ("on", "off")), ("menu-status-quota", ("on", "off")),
                        ("menu-live-speed", ("on", "off")),
                        ("menu-account-labels", ("on", "off")), ("dock", ("on", "off")), ("price-auto", ("on", "off")),
                        ("update-auto", ("on", "off")), ("menu-label", ("iconOnly", "tokensToday", "spendToday", "spendTotal", "quota")),
                        ("menu-layout", ("compact", "detailed")), ("menu-tab", ("plans", "tokens")), ("menu-trend", ("day", "week", "month", "total")),
                        ("menu-order", ("configured", "mostUsed", "nearestReset", "name"))):
        option = prefs.add_parser(key, help=f"Set {key}")
        option.add_argument("value", choices=values)
    option = prefs.add_parser("theme", help="Set the main window color scheme")
    option.add_argument("value", choices=("dark", "light", "glass", "system"), metavar="dark|light|system")
    option = prefs.add_parser("surface-theme", help="Set the color scheme of the window, menu or widgets")
    option.add_argument("surface", choices=("app", "menu", "sidebar", "widgets"))
    option.add_argument("value", choices=("dark", "light", "system"))
    for key, surface in (("activity-calendar", "overview"), ("menu-activity-calendar", "menu bar")):
        option = prefs.add_parser(key, help=f"Set the {surface} calendar to 3–12 months (default: 5)")
        option.add_argument("value", type=int, choices=range(3, 13), metavar="MONTHS")
    option = prefs.add_parser("quota-window", help="Choose which plan limit appears first",
                              description="Prefer the five-hour limit (default) or other periods when available.")
    option.add_argument("value", choices=("fiveHour", "other"))
    option = prefs.add_parser("polling", help="Set usage and account polling intervals",
                              description='Set polling intervals in minutes, e.g. 4.5 or 4"30. The default is 15 minutes.')
    option.add_argument("provider", type=lambda value: "all" if value.lower() == "all" else provider(value),
                        metavar="PROVIDER|all")
    option.add_argument("kind", type=str.lower, choices=("usage", "quota", "both"), metavar="usage|quota|both")
    option.add_argument("minutes", type=duration, metavar="MINUTES|off|default")
    option.add_argument("--host", metavar="SSH_HOST", help="Save the intervals on a configured SSH host")
    option = prefs.add_parser("live-speed", help="Set live CLI output updates to 0.25–1 minute")
    option.add_argument("minutes", type=duration, metavar="MINUTES")
    option = prefs.add_parser("update-feed", help="Configure an HTTPS update feed")
    option.add_argument("value")
    option = prefs.add_parser("surface", help="Set materials independently for the app, menu, sidebar or widgets")
    option.add_argument("surface", choices=("app", "menu", "sidebar", "widgets"))
    option.add_argument("value", choices=("theme", "standard", "glass", "clearGlass"))
    option = prefs.add_parser("menu-token-sections", help="Choose which token sections the menu displays")
    option.add_argument("value", help="cards,heatmap,trend,models or all")
    option = prefs.add_parser("menu-token-host", help="Choose the host for the menu's token usage")
    option.add_argument("value", metavar="all|local|remote:SSH_HOST")
    option = prefs.add_parser("model-columns", help="Set the visible model table fields or restore defaults")
    option.add_argument("value", help="Comma-separated model metric names or default")
    for key, description in (("provider-order", "Set comma-separated display order, or use default"),
                             ("menu-providers", "Set comma-separated menu providers, all or none"),
                             ("menu-status-providers", "Set quota labels beside the icon, or use default or none"),
                             ("menu-custom-order", "Set independent menu provider order or default")):
        option = prefs.add_parser(key, help=description)
        option.add_argument("values", nargs="+")
    for command, descriptions in (
        ("remote", {"list": "List saved SSH hosts", "discover": "List OpenSSH config aliases", "add": "Add and deploy an SSH host",
                    "remove": "Remove a saved SSH host", "install": "Install the collector on an SSH host",
                    "deploy": "Install the collector on an SSH host",
                    "scan": "Refresh local and SSH sources", "check": "Check SSH source connectivity"}),
        ("pricing", {"sources": "Show official pricing sources", "refresh": "Refresh rates from official sources"}),
        ("updates", {"check": "Check for a newer release", "install": "Install the signed portable update"}),
    ):
        parent = sub.add_parser(command, help=f"Manage {command}")
        children = parent.add_subparsers(dest="action")
        for action, description in descriptions.items():
            node = children.add_parser(action, help=description, description=description)
            node.add_argument("--json", action="store_true")
            if command == "remote" and action in ("add", "remove", "install", "deploy"):
                node.add_argument("host")
            if command == "remote" and action in ("scan", "check"):
                node.add_argument("--provider", type=provider)
    node = sub.add_parser("import", help="Import normalized events or a CLI capture")
    node.add_argument("file", type=Path)
    node.add_argument("--provider", type=provider)
    node = sub.add_parser("export", help="Export normalized usage as JSON")
    node.add_argument("file")
    query_options(node)
    node = sub.add_parser("cursor-usage", help="Show separate Grok Build dashboard billing totals by UTC day and model")
    node.add_argument("--days", type=day_count, metavar="N")
    node.add_argument("--json", action="store_true")
    node.add_argument("--cached", action="store_true", help="Use the saved account report without a dashboard request")
    node.add_argument("--imported", action="store_true", help="Show the imported Grok Build dashboard CSV report")
    hooks = sub.add_parser("cursor-hooks", help="Manage Grok Build desktop turn capture")
    hooks.add_argument("action", choices=("enable", "disable", "status", "record"))
    node = sub.add_parser("capture", help="Import structured Grok Build results from stdin")
    node.add_argument("provider", choices=("cursor", "grok"))
    sub.add_parser("help", help="Print command help").add_argument("topic", nargs="*")
    sub.add_parser("version", help="Show the installed version")
    portable_profiles.add_parsers(sub, QUOTA_PROVIDERS)
    return root


def set_preferences(store, args, zh):
    if not args.setting:
        config = store.settings()
        if args.json:
            return show_json(config)
        print(("语言" if zh else "Language") + " · " + config["language"])
        print(("提供商图标" if zh else "Provider logos") + " · " + (config.get("logoStyle") or "official"))
        print(("应用图标" if zh else "App icon") + " · " + (config.get("appIcon") or "light"))
        theme = config.get("theme") or "system"
        materials = config.get("surfaceAppearance") or {}
        for surface, value in (("app", theme), ("menu", config.get("menuTheme") or theme),
                               ("sidebar", config.get("sidebarTheme") or theme),
                               ("widgets", config.get("widgetTheme") or theme)):
            material = materials.get(surface, "glass" if theme == "glass" else "standard")
            print(f"{surface} · {'system' if value == 'glass' else value} / {material}")
        for menu, sections in ((False, ("Overview activity calendar", "概览活动日历")),
                               (True, ("Menu bar activity calendar", "菜单栏活动日历"))):
            months = activity_calendar_months(config, menu)
            print(f"{sections[zh]} · {months} " + ("个月" if zh else "months"))
        for label, key, default in (
            (("Menu bar", "菜单栏"), "showMenuBar", True), (("Dock", "程序坞"), "showDock", True),
            (("Automatic pricing refresh", "自动刷新价格"), "refreshPricesAutomatically", True),
            (("Automatic updates", "自动更新"), "installUpdatesAutomatically", True),
        ):
            print(label[zh] + " · " + (("开启" if config.get(key, default) else "关闭") if zh
                                       else ("On" if config.get(key, default) else "Off")))
        menu = {**MENU_DEFAULTS, **(config.get("menuBarOptions") or {})}
        for label, visible in (
            (("Show plans in menu", "在弹出菜单中显示套餐"), menu.get("showPlanQuota") is not False),
            (("Show quota in menu bar", "在菜单栏显示配额"), status_quota_enabled(menu)),
        ):
            print(label[zh] + " · " + (("开启" if zh else "On") if visible else ("关闭" if zh else "Off")))
        selected = menu.get("statusQuotaProviders")
        values = (", ".join(selected) or ("无" if zh else "None")) if selected is not None else ("默认" if zh else "Default")
        print(("图标旁显示配额的 CLI" if zh else "Quota labels beside the icon") + " · " + values)
        print(("菜单栏布局" if zh else "Menu layout") + " · " + " / ".join(menu.get(key, "plans") for key in ("label", "density", "menuTab", "order")))
        print(("菜单栏 Token 主机" if zh else "Menu token host") + " · " + safe(menu.get("tokenHost") or "all"))
        print(("优先显示的配额周期" if zh else "Preferred quota window") + " · " +
              (("其他周期" if zh else "Other periods") if menu["quotaWindowPreference"] == "other"
               else ("5 小时" if zh else "5 hours")))
        for name in display_order(config):
            p = polling_for(config, name)
            usage = displayed_duration(p.get("usageSeconds"), zh)
            quota = displayed_duration(p.get("quotaSeconds"), zh)
            print(f"{NAMES[name]} · {'用量' if zh else 'Usage'} {usage} · {'配额' if zh else 'Quota'} {quota}")
        return

    if args.setting == "polling":
        value = str(args.minutes) if args.minutes is not None else "off"
        usage = value if args.kind in ("usage", "both") else None
        quota = value if args.kind in ("quota", "both") else None
        if args.host:
            update_remote_polling(store, args.host, args.provider, usage, quota)
        else:
            set_host_polling(store, args.provider, usage, quota)
        print("设置已保存。" if zh else "Settings saved.")
        return

    def edit(config):
        if args.setting == "live-speed":
            if args.minutes is None or not 15 <= args.minutes <= 60:
                raise ValueError("Enter 0.25–1 minute for live output updates.")
            config["liveSpeedSeconds"] = args.minutes
        elif args.setting == "surface":
            values = config.get("surfaceAppearance") or {}
            if args.value == "theme":
                values.pop(args.surface, None)
            else:
                values[args.surface] = args.value
            config["surfaceAppearance"] = values or None
        elif args.setting == "menu-token-host":
            host = args.value
            if host not in ("all", "local") and (not host.startswith("remote:") or not DESTINATION.fullmatch(host[7:])):
                raise ValueError("Choose all, local, or remote:SSH_HOST")
            menu = {**MENU_DEFAULTS, **(config.get("menuBarOptions") or {})}
            if host == "all":
                menu.pop("tokenHost", None)
            else:
                menu["tokenHost"] = host
            config["menuBarOptions"] = menu
        elif args.setting == "menu-token-sections":
            choices = {"cards", "heatmap", "trend", "models"}
            selected = choices if args.value == "all" else set(args.value.split(","))
            if not selected or not selected.issubset(choices):
                raise ValueError("Choose cards, heatmap, trend, models or all")
            config["menuBarOptions"] = {**MENU_DEFAULTS, **(config.get("menuBarOptions") or {}),
                                        "tokenDisplay": {key: key in selected for key in choices}}
        elif args.setting == "model-columns":
            fields = args.value.split(",")
            allowed = {"name", "tokens", "input", "output", "cost", "cacheHit", "cacheMiss", "cacheWrite",
                       "cacheTokens", "reasoning", "cacheHitRate", "events", "recent"}
            if fields == ["default"]:
                config.pop("modelUsageColumns", None)
            elif set(fields) <= allowed and len(fields) == len(set(fields)):
                config["modelUsageColumns"] = fields
            else:
                raise ValueError("Choose distinct model column names")
        elif args.setting in ("provider-order", "menu-providers", "menu-custom-order", "menu-status-providers"):
            if args.values == (["default"] if args.setting != "menu-providers" else ["all"]):
                identifiers = None
            elif args.setting in ("menu-providers", "menu-status-providers") and args.values == ["none"]:
                identifiers = []
            else:
                identifiers = [provider(x.strip()) for item in args.values for x in item.split(",")]
                if len(set(identifiers)) != len(identifiers):
                    raise ValueError("Enter each CLI only once")
                if args.setting == "menu-status-providers" and not set(identifiers) <= set(QUOTA_PROVIDERS):
                    raise ValueError("Choose a CLI that supports plan quotas")
            if args.setting == "provider-order":
                config["providerOrder"] = identifiers
            else:
                field = {"menu-custom-order": "customOrder", "menu-providers": "visibleProviders",
                         "menu-status-providers": "statusQuotaProviders"}[args.setting]
                config["menuBarOptions"] = {**MENU_DEFAULTS, **(config.get("menuBarOptions") or {}),
                                             field: identifiers}
        elif args.setting == "menu-account-labels":
            config["menuBarOptions"] = {**MENU_DEFAULTS, **(config.get("menuBarOptions") or {}), "showMultipleAccountLabels": args.value == "on"}
        elif args.setting in ("menu-quota", "menu-status-quota", "menu-live-speed"):
            menu = {**MENU_DEFAULTS, **(config.get("menuBarOptions") or {})}
            if args.setting == "menu-quota":
                set_menu_plan_quota(menu, args.value == "on")
            elif args.setting == "menu-status-quota":
                menu["showStatusQuota"] = args.value == "on"
                if menu["showStatusQuota"]:
                    menu["label"] = "quota"
            else:
                menu["showLiveSpeed"] = args.value == "on"
            config["menuBarOptions"] = menu
        elif args.setting in ("menu-label", "menu-layout", "menu-tab", "menu-trend", "menu-order", "quota-window"):
            key = {"menu-label": "label", "menu-layout": "density", "menu-tab": "menuTab", "menu-trend": "tokenTrend",
                   "menu-order": "order", "quota-window": "quotaWindowPreference"}[args.setting]
            menu = {**MENU_DEFAULTS, **(config.get("menuBarOptions") or {}), key: args.value}
            if args.setting == "menu-label" and args.value == "quota":
                menu["showStatusQuota"] = True
            config["menuBarOptions"] = menu
        elif args.setting == "language":
            config["language"] = {"en": "english", "zh-CN": "simplifiedChinese"}.get(args.value, args.value)
        elif args.setting == "update-feed":
            if args.value != "off" and not args.value.startswith("https://"):
                raise ValueError("The update feed must use HTTPS")
            config["updateManifestURL"] = None if args.value == "off" else args.value
        elif args.setting == "logo-style":
            config["logoStyle"] = args.value
        elif args.setting == "app-icon":
            config["appIcon"] = args.value
        elif args.setting in ("theme", "surface-theme"):
            surface = "app" if args.setting == "theme" else args.surface
            if surface == "app" and args.value != "glass":
                previous = config.get("theme") or "system"
                for key in ("menuTheme", "sidebarTheme", "widgetTheme"):
                    selected = config.get(key) or previous
                    config[key] = "system" if selected == "glass" else selected
                if previous == "glass":
                    materials = config.get("surfaceAppearance") or {}
                    for area in ("app", "menu", "sidebar", "widgets"):
                        materials.setdefault(area, "glass")
                    config["surfaceAppearance"] = materials
            key = {"app": "theme", "menu": "menuTheme", "sidebar": "sidebarTheme", "widgets": "widgetTheme"}[surface]
            config[key] = args.value
        elif args.setting == "activity-calendar":
            set_overview_calendar_months(config, args.value)
        elif args.setting == "menu-activity-calendar":
            config["menuCalendarMonths"] = args.value
        else:
            key = {"menu-bar": "showMenuBar", "dock": "showDock", "price-auto": "refreshPricesAutomatically",
                   "update-auto": "installUpdatesAutomatically"}[args.setting]
            config[key] = toggle(args.value)

    saved = store.mutate("settings.json", dict(DEFAULTS), edit)
    print("设置已保存。" if saved.get("language") == "simplifiedChinese" else "Settings saved.")


def manage_source(store, args, zh):
    action, name, value = args.action, args.tool, args.value
    if not name or (value is not None and action not in ("hooks", "path", "add", "notify")):
        raise ValueError("Specify a source and valid arguments (see sources --help)")
    if action == "notify":
        extended_hooks.record_hook(name, agent.scan_home(), {**os.environ, "TOKEN_USAGE_DATA_DIR": str(store.root)})
        return show_json({})
    if action == "hooks":
        if value not in ("status", "enable", "disable"):
            raise ValueError("Choose status, enable or disable")
        result = extended_hooks.configure(name, value, agent.scan_home(), os.environ,
            runtime_command(["sources", "notify", name]),
            (store.settings().get("sourceOptions") or {}).get(name, {}).get("path"))
        return show_json(result) if args.json else print(result.get("message") or result["status"])
    if action == "path" and value is None:
        raise ValueError("Specify an absolute path or - to clear the override")
    if value and value != "-":
        path = Path(value).expanduser()
        if not path.is_absolute() or any(ord(char) < 32 for char in value):
            raise ValueError("Use an absolute source path")
        value = str(path.resolve())
    def edit(config):
        choices = config.setdefault("sourceOptions", {})
        choice = choices.setdefault(name, {"mode": "automatic"})
        if action == "remove" and choice.get("mode") != "removed":
            choice["restoreMode"], choice["mode"] = choice.get("mode", "automatic"), "removed"
        elif action == "restore" and choice.get("mode") == "removed":
            choice["mode"] = choice.pop("restoreMode", "automatic")
        elif action == "add":
            choice["mode"] = "added"
            choice.pop("restoreMode", None)
        if value == "-":
            choice.pop("path", None)
        elif value:
            choice["path"] = value
    store.mutate("settings.json", DEFAULTS, edit)
    print("数据源设置已保存。" if zh else "Source preference saved.")


def print_sources(state, selected, as_json, zh, store=None, show_all=False, search="", include_removed=True):
    config = store.settings() if store else {}
    choices = config.get("sourceOptions") or {}
    detected = {key for key, row in state["sources"].items() if row.get("detected") or row.get("files") or row.get("events")}
    detected.update(key for key, row in state.get("accounts", {}).items() if row.get("windows") or row.get("executablePath"))
    detected.update(row["provider"] for row in state.get("inventory") or [])
    if store:
        detected.update(row.get("provider") for row in store.read("usage.json", {}).values())
    sources = []
    for key in display_order(config):
        option = choices.get(key, {})
        if selected and key != selected:
            continue
        if not include_removed and option.get("mode") == "removed":
            continue
        if search and search.casefold() not in (key + " " + NAMES[key]).casefold():
            continue
        if not show_all and not selected and (option.get("mode") == "removed" or (option.get("mode") != "added" and key not in detected)):
            continue
        sources.append({"provider": key, "files": 0, "events": 0, "failures": 0, **state["sources"].get(key, {}),
                        "detected": key in detected})
    if as_json:
        return show_json({"sources": sources, "preferences": {item["provider"]: choices.get(item["provider"], {"mode": "automatic"}) for item in sources}, "remote": state["remoteStatus"]})
    for source in sources:
        print(f"{NAMES[source['provider']]} · {source['files']} {'个文件' if zh else 'files'} · "
              f"{source['events']} {'个事件' if zh else 'events'} · {source['failures']} {'项错误' if zh else 'errors'}")
        if source.get("note") == agent.CURSOR_IDE_NOTE:
            print("已读取 Grok Build IDE 的会话信息。只有 Grok Build 提供该会话的用量时，才显示 Token 计数。"
                  if zh else agent.CURSOR_IDE_NOTE.replace("Cursor", "Grok Build"))
        elif source.get("note") == agent.CURSOR_HOOK_NOTE:
            print("  " + ("读取 Grok Build 桌面端钩子记录的每轮用量。子智能体用量和自动路由的实际模型可能缺失。"
                  if zh else agent.CURSOR_HOOK_NOTE.replace("Cursor", "Grok Build")))
        elif source.get("note"):
            note = source["note"]
            localized = {
                "Import an authorized usage export with explicit conversation, model, and token fields.": "请导入含有对话、模型及 Token 计数的用量文件。",
                "Rows without a vendor conversation ID are omitted from conversation usage.": "只有含服务商对话 ID 的记录才会计入对话用量。",
                "Read-only SQLCipher usage for the explicitly configured TRAE database.": "已从指定的 TRAE 数据库以只读方式获取用量。",
                "The TRAE database could not be read with the supplied key and SQLCipher 4 runtime.": "无法读取 TRAE 数据库，请检查提供的密钥和 SQLCipher 4 运行环境。",
                "A compatible TRAE database requires an explicit SQLCipher key and SQLCipher 4 runtime.": "读取此 TRAE 数据库需要提供密钥并安装 SQLCipher 4。",
                "TRAE Enterprise API usage for the explicitly selected Work member.": "通过 TRAE 企业接口读取所选 Work 成员的用量。",
                "TRAE Enterprise usage could not be read. Check the scoped access token and member ID.": "无法读取 TRAE 企业用量，请检查访问令牌的权限和成员 ID。",
                "Kiro usage does not report exact token counts with conversation identifiers in this version.": "此版本的 Kiro 未提供可关联到对话 ID 的精确 Token 计数。",
                "Could not read the configured usage source.": "无法读取指定的用量来源。",
                "The source reader is unavailable.": "用量采集器不可用。",
            }
            print("  " + safe(localized.get(note, note) if zh else note))
    for host, status in sorted(state["remoteStatus"].items()):
        print(f"{safe(host)} · {safe(status)}")


def account_rows(state, chosen, store, cursor_credentials=None, *, display_settings=None):
    active = portable_profiles.registry(store)["active"]
    selections = state.get("accountSelection") or {}
    values = []
    for name in QUOTA_PROVIDERS:
        if chosen and name != chosen:
            continue
        existing = state["accounts"].get(name) if active.get(name) == selections.get(name) else None
        if name == "cursor" and existing and existing.get("windows"):
            _, fingerprint, _ = cursor_credentials or cursor_usage_credentials(store)
            if not fingerprint or state.get("cursorQuotaCredential") != fingerprint:
                existing = None
        row = {"provider": name, "windows": [], **(existing or {"message": "Account quota has not been checked."})}
        row["executablePath"] = accounts.find_executable(name)
        if row.get("checkedAt") is not None:
            row["checkedAt"] = read_storage_date(row["checkedAt"])
        row["windows"] = [{**item, "resetsAt": read_storage_date(item.get("resetsAt"))}
                          for item in row.get("windows", [])]
        if display_settings is not None:
            row["windows"] = accounts.quota_window_selection(row["windows"], display_settings).windows
        values.append(row)
    return values


def clean_host_settings(payload):
    if not isinstance(payload, dict):
        raise ValueError("Invalid host settings response.")

    def text(value, limit):
        return safe(value).strip()[:limit] or None if isinstance(value, str) else None

    def counted(value):
        return value if type(value) is int and 0 <= value <= agent.MAX_COUNT else 0

    def date(value):
        if type(value) in (int, float) and math.isfinite(value) and read_storage_date(value):
            return value
        return storage_date(value) if isinstance(value, str) else None

    sources = {}
    for provider, item in agent.obj(payload.get("sources")).items():
        if provider not in PROVIDERS or not isinstance(item, dict):
            continue
        option = agent.obj(item.get("preference"))
        mode = option.get("mode")
        sources[provider] = {
            "provider": provider, "detected": item.get("detected") is True,
            **{field: counted(item.get(field)) for field in ("files", "events", "failures")},
            "note": text(item.get("note"), 900), "executablePath": text(item.get("executablePath"), 4096),
            "preference": {"mode": mode if mode in ("automatic", "added", "removed") else "automatic",
                           "path": text(option.get("path"), 4096)},
        }
    polling = {}
    for provider, item in agent.obj(payload.get("polling")).items():
        if provider not in PROVIDERS or not isinstance(item, dict):
            continue
        polling[provider] = {
            key: item[key] if item.get(key) is None or type(item[key]) is int and 15 <= item[key] <= 86_400
            else DEFAULT_POLLING_SECONDS for key in ("usageSeconds", "quotaSeconds") if key in item
        }
    entries = []
    for row in payload.get("accounts", [])[:500] if isinstance(payload.get("accounts"), list) else ():
        if not isinstance(row, dict) or row.get("provider") not in QUOTA_PROVIDERS:
            continue
        provider = row["provider"]
        status = agent.obj(row.get("status"))
        windows = []
        for item in status.get("windows", [])[:100] if isinstance(status.get("windows"), list) else ():
            if not isinstance(item, dict):
                continue
            used = accounts.number(item.get("usedPercent"))
            name = text(item.get("name"), 240)
            if name and used is not None:
                windows.append({"name": name, "usedPercent": min(100, max(0, used)),
                                "resetsAt": date(item.get("resetsAt")),
                                "durationMinutes": counted(item.get("durationMinutes")) or None,
                                "remainingAmount": accounts.number(item.get("remainingAmount")),
                                "limitAmount": accounts.number(item.get("limitAmount")),
                                "unit": text(item.get("unit"), 80)})
        identity = row.get("identityKey")
        entries.append({
            "provider": provider, "profileID": text(row.get("profileID"), 80),
            "identityKey": identity if isinstance(identity, str) and re.fullmatch(r"[0-9a-f]{64}", identity) else None,
            "label": text(row.get("label"), 160), "isSelected": row.get("isSelected") is True,
            "status": {"provider": provider, "windows": windows, "checkedAt": date(status.get("checkedAt")),
                       "executablePath": text(status.get("executablePath"), 4096),
                       "message": text(status.get("message"), 900), "planName": text(status.get("planName"), 160)},
        })
    return {"sources": sources, "polling": polling, "accounts": entries, "checkedAt": date(payload.get("checkedAt"))}


def host_settings(store, refresh=False, state=None, local_sources=None, cursor_credentials=None, force_quota=None):
    config = store.settings()
    state = store.observations() if state is None else state
    secrets = Store(store.root / "Credentials")
    registry = portable_profiles.registry(store)
    active = registry["active"]
    options = config.get("sourceOptions") or {}
    profiled = {profile["provider"] for profile in registry["profiles"]}
    plans = secrets.read("plans.json", {})
    configured = {provider for name, provider in portable_profiles.PLAN_PROVIDERS.items() if plans.get(name)}
    executables = {provider: accounts.find_executable(provider) for provider in QUOTA_PROVIDERS}
    if local_sources is None:
        stored_detected = {row.get("provider") for row in store.read("usage.json", {}).values() if not row.get("origin")}
        stored_detected.update(row.get("provider") for row in state.get("inventory") or [] if not row.get("origin"))
        discovery = extended_scan.InstallationDiscovery(agent.scan_home(), os.environ)
        local_sources = {}
        for provider in PROVIDERS:
            row = state["sources"].get(provider, {})
            preference = options.get(provider, {})
            executable = executables.get(provider)
            detected = bool(row.get("detected") or row.get("files") or row.get("events")
                            or provider in stored_detected or executable or discovery.has(provider))
            if detected or preference:
                local_sources[provider] = {**row, "detected": detected, "executablePath": executable,
                                           "preference": preference}
    known = {provider for provider, row in local_sources.items() if row.get("detected") or row.get("events")}
    known.update(provider for provider, row in state["accounts"].items() if row.get("windows") or row.get("executablePath"))
    known.update(profiled | configured)
    now = (dt.datetime.now(dt.timezone.utc) - REFERENCE).total_seconds()
    if refresh or force_quota:
        due = []
        for provider in QUOTA_PROVIDERS:
            if provider not in known or options.get(provider, {}).get("mode") == "removed":
                continue
            if force_quota and force_quota not in ("all", provider):
                continue
            interval = polling_for(config, provider).get("quotaSeconds")
            previous = state["accounts"].get(provider, {}).get("checkedAt")
            selected = (state.get("accountSelection") or {}).get(provider)
            if force_quota or (interval and (type(previous) not in (int, float) or now - previous >= interval or selected != active.get(provider))):
                due.append(provider)
        if due:
            def read_quota(provider):
                Collector(store).tick(selector=provider, mode="quota", refresh_pricing=False)
            with ThreadPoolExecutor(max_workers=4) as pool:
                list(pool.map(read_quota, due))
            state = store.observations()

    def identity_for(provider, profile=None):
        try:
            environment = portable_profiles.environment(store, secrets, provider, os.environ, profile)
            return accounts.hosted_account_identity(provider, environment)
        except (OSError, ValueError, KeyError, TypeError):
            return None, None

    quotas = []
    for reading in account_rows(state, None, store, cursor_credentials):
        provider = reading["provider"]
        if provider not in known or options.get(provider, {}).get("mode") == "removed":
            continue
        if provider == "codex":
            profiles = {row["id"]: row for row in registry["profiles"] if row["provider"] == provider}
            for observation in portable_profiles.codex_quota_rows(store, secrets, include_host_identity=True):
                profile = profiles.get(observation["id"])
                status = observation["status"]
                identity, label = identity_for(provider, profile)
                quotas.append({"provider": provider, "profileID": profile["id"] if profile else None,
                               "identityKey": observation.get("hostIdentityKey") or identity,
                               "label": observation["label"] if observation["label"] != "System default" else label,
                               "isSelected": observation["isSelected"],
                               "status": status if status.get("checkedAt") else {
                                   **reading, **status, "windows": status.get("windows") or reading["windows"]
                               } if observation["isSelected"] else status})
            continue
        entries = [row for row in registry["profiles"] if row["provider"] == provider]
        selected = active.get(provider)
        aliases = (config.get("quotaAccountAliases") or {}).get(provider, {})
        for profile in [None, *entries]:
            profile_id = profile["id"] if profile else None
            if not profile and selected is not None:
                identity, label = identity_for(provider)
                if not identity:
                    continue
            else:
                identity, label = identity_for(provider, profile)
            status = reading if selected == profile_id else {"provider": provider, "windows": [],
                                                               "executablePath": executables.get(provider)}
            if provider == "antigravity" and selected == profile_id:
                identity = reading.get("hostIdentityKey") or identity
            quotas.append({"provider": provider, "profileID": profile_id, "identityKey": identity,
                           "label": aliases.get(profile_id or "default") or (profile["name"] if profile else label),
                           "isSelected": selected == profile_id, "status": status})
    return clean_host_settings({"sources": local_sources,
                                "polling": {provider: polling_for(config, provider) for provider in PROVIDERS
                                            if provider in known or provider in config.get("polling", {})},
                                "accounts": quotas, "checkedAt": now})


def plan_allowance(config, entries):
    rows = {row["provider"]: row for row in entries if row.get("windows") and polling_for(config, row["provider"]).get("quotaSeconds")
            and host_cli_switch(config, row["provider"], None, "quotaVisible")}
    return [{"provider": name, "planName": row.get("planName"), "checkedAt": row.get("checkedAt"),
             "windows": [{**window, "remainingPercent": 100 - min(100, max(0, window["usedPercent"]))}
                         for window in row["windows"]]}
            for name in display_order(config) if (row := rows.get(name)) is not None]


def print_accounts(values, as_json, zh=False):
    if as_json:
        return show_json(values)
    labels = {
        "Five-hour limit": "5 小时上限", "Weekly limit": "每周上限", "Monthly limit": "每月上限",
        "Monthly membership credits": "每月会员共享额度",
        "Account subscription quota is unavailable for this API or cloud credential.": "此 API 或云端凭证无法读取账户订阅配额。",
        "The selected account configuration is unavailable.": "无法读取所选账户的配置。",
        "Account quota has not been checked.": "尚未检测账户配额。",
        "Kimi Open Platform is billed separately. Select Kimi Code API key in subscription settings to check membership quota.":
            "Kimi 开放平台单独计费。如需查询会员配额，请在订阅设置中选择 Kimi Code API 密钥。",
        "Kimi Code quota requires a Kimi Code Console API key. Open Platform keys are billed separately.":
            "Kimi Code 配额需要 Kimi Code 控制台的 API 密钥。开放平台密钥单独计费。",
        "Kimi Code account quota requires a current run of kimi login. View shared credits in Kimi Membership.":
            "请运行 kimi login 以获取 Kimi Code 账户配额。可在 Kimi 会员页面查看共享额度。",
        "Kimi Code returned no membership quota. Open Kimi Membership to view available credits.":
            "Kimi Code 未返回会员配额。请打开 Kimi 会员页面查看可用额度。",
        "Kimi Code did not return shared monthly credits. View them in Kimi Membership.":
            "Kimi Code 未返回每月共享额度。请在 Kimi 会员页面查看。",
    } if zh else {}
    for row in values:
        plan = [safe(row["planName"])] if row.get("planName") else []
        print(" · ".join([NAMES[row["provider"]], *plan]))
        if row.get("executablePath"):
            print("  " + safe(row["executablePath"]))
        for window in row["windows"]:
            remaining = 100 - min(100, max(0, window["usedPercent"]))
            name = window["name"].replace("Cursor Models", "Grok Build 模型" if zh else "Grok Build Models")
            detail = [safe(labels.get(name, name)),
                      f"{remaining:.2f}% " + ("剩余" if zh else "remaining"),
                      f"{window['usedPercent']:.2f}% " + ("已用" if zh else "used")]
            if window.get("remainingAmount") is not None:
                detail.append(f"{window['remainingAmount']:g} {safe(window.get('unit') or '')}".strip()
                              + (" 剩余" if zh else " remaining"))
            if window.get("resetsAt"):
                detail.append(("重置 " if zh else "resets ") + window["resetsAt"])
            print("  " + " · ".join(detail))
        if row.get("message"):
            print("  " + safe(labels.get(row["message"], row["message"]).replace("Cursor", "Grok Build")))


def version_parts(value):
    if isinstance(value, str) and re.fullmatch(r"\d+\.\d+\.\d+", value):
        return tuple(int(part) for part in value.split("."))
    return ()


class ReleaseRedirects(request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if not valid_github_url(newurl):
            raise ValueError("The release redirected to an untrusted host")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def valid_github_url(address):
    url = parse.urlsplit(address)
    return url.scheme == "https" and url.hostname in (
        "api.github.com", "github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com",
    ) and not url.username and not url.password


def download(address, limit, strict=False):
    url = parse.urlsplit(address)
    if url.scheme != "https" or not url.hostname or url.username or url.password or strict and not valid_github_url(address):
        raise ValueError("The update feed must be an HTTPS URL")
    opener = request.build_opener(ReleaseRedirects()) if strict else request.build_opener()
    message = request.Request(address, headers={"User-Agent": "CLI-Token-Usage"})
    with opener.open(message, timeout=45 if strict else 15) as stream:
        final = stream.geturl()
        if not final.startswith("https://") or strict and not valid_github_url(final):
            raise ValueError("The update was served from an untrusted address")
        contents = stream.read(limit + 1)
        if len(contents) > limit:
            raise ValueError("The update download is larger than expected")
        return contents


def check_update(feed):
    info = obj_release(json.loads(download(feed, 1_000_000, strict=feed == GITHUB_RELEASE)))
    if feed == GITHUB_RELEASE:
        tag = info.get("tag_name")
        if not isinstance(tag, str) or not tag.startswith("v") or info.get("draft") or info.get("prerelease"):
            return None
        release = {"version": tag[1:], "url": f"{GITHUB}/releases/tag/{tag}", "notes": info.get("body"),
                   "assets": info.get("assets")}
    else:
        release = {"version": info.get("version"), "url": info.get("url"), "notes": info.get("notes")}
        if not isinstance(release["url"], str) or not release["url"].startswith("https://"):
            raise ValueError("The update feed contains an invalid download URL")
    if not version_parts(release["version"]):
        raise ValueError("The update feed contains an invalid version")
    return release if version_parts(release["version"]) > version_parts(VERSION) else None


def obj_release(value):
    if not isinstance(value, dict):
        raise ValueError("Invalid release metadata")
    return value


def verified_asset(release, name, maximum):
    assets = [item for item in release.get("assets") or [] if item.get("name") == name and item.get("state") == "uploaded"]
    if len(assets) != 1:
        raise ValueError("This release does not contain a signed portable update")
    asset = assets[0]
    digest, size = asset.get("digest"), asset.get("size")
    if not isinstance(digest, str) or not re.fullmatch(r"sha256:[a-f0-9]{64}", digest) or type(size) is not int or not 0 < size <= maximum:
        raise ValueError("Invalid release asset metadata")
    url = f"{GITHUB}/releases/download/v{release['version']}/{name}"
    data = download(url, size, strict=True)
    if size != len(data) or f"sha256:{hashlib.sha256(data).hexdigest()}" != digest:
        raise ValueError("The release asset checksum does not match")
    return data


def terminal_variant():
    os_name = {"linux": "linux", "win32": "windows", "darwin": "macos"}.get(sys.platform)
    arch = {"x86_64": "x64", "amd64": "x64", "aarch64": "arm64", "arm64": "arm64"}.get(platform.machine().lower())
    return f"{os_name}-{arch}" if os_name and arch else None


def portable_release_package(release, variant=None):
    names = {item.get("name") for item in release.get("assets") or [] if item.get("state") == "uploaded"}
    specific = f"All-Token-Usage-terminal-{variant}.zip" if variant else None
    name = next((name for name in (specific, SERVER_ASSET, LEGACY_SERVER_ASSET) if name in names), None)
    if name is None:
        raise ValueError("This release does not contain a portable Terminal update")
    if "update.json" in names:
        manifest = obj_release(json.loads(verified_asset(release, "update.json", 64 * 1024)))
        if manifest.get("version") != release["version"]:
            raise ValueError("The update manifest version does not match the release")
        signatures = manifest.get("signatures", {})
        if not isinstance(signatures, dict):
            raise ValueError("Invalid update manifest signatures")
        if name in signatures:
            return name, decode_release_signature(signatures[name])
    encoded = verified_asset(release, name + ".sig", 512).decode("ascii").strip()
    return name, decode_release_signature(encoded)


def decode_release_signature(encoded):
    if not isinstance(encoded, str):
        raise ValueError("Invalid Ed25519 release signature")
    signature = base64.b64decode(encoded, validate=True)
    if len(signature) != 64 or base64.b64encode(signature).decode("ascii") != encoded:
        raise ValueError("Invalid Ed25519 release signature")
    return signature


def openssl():
    executable = shutil.which("openssl")
    if executable:
        return executable
    if os.name == "nt":
        for variable in ("ProgramFiles", "ProgramFiles(x86)"):
            if variable in os.environ:
                path = Path(os.environ[variable]) / "Git" / "usr" / "bin" / "openssl.exe"
                if path.is_file():
                    return str(path)
    return None


def verify_signature(payload, signature, staging, public_key=SIGNING_PUBLIC_KEY):
    executable = openssl()
    if executable is None:
        raise ValueError("Installing updates requires OpenSSL with Ed25519 support (3.0 or later)")
    raw_key = base64.b64decode(public_key, validate=True)
    if len(signature) != 64 or len(raw_key) != 32:
        raise ValueError("Invalid release signature")
    archive = staging / "archive.zip"
    signature_path = staging / "archive.sig"
    key_path = staging / "public.der"
    archive.write_bytes(payload)
    signature_path.write_bytes(signature)
    key_path.write_bytes(bytes.fromhex("302a300506032b6570032100") + raw_key)
    result = subprocess.run(
        (executable, "pkeyutl", "-verify", "-pubin", "-inkey", str(key_path), "-keyform", "DER", "-rawin",
         "-in", str(archive), "-sigfile", str(signature_path)),
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10, check=False,
    )
    if result.returncode:
        raise ValueError("The release signature could not be verified with OpenSSL")


def install_update(release, store):
    runtime = Path(__file__).resolve().parent
    terminal = None
    marker = runtime / "terminal.sha256"
    variant = None
    installed_digest = None
    if frontend := os.environ.get("TOKEN_USAGE_FRONTEND"):
        terminal = (runtime if os.name == "nt" else runtime.parent) / ("token-usage.exe" if os.name == "nt" else "token-usage")
        if Path(frontend).resolve() != terminal.resolve() or not terminal.is_file() or not marker.is_file():
            raise ValueError("Run the installed portable token-usage command to install updates")
        installed_digest = hashlib.sha256(terminal.read_bytes()).hexdigest()
        if installed_digest != marker.read_text().strip().lower():
            raise ValueError("Run the installed portable token-usage command to install updates")
        variant = terminal_variant()
        if not variant:
            raise ValueError("This Terminal platform is unsupported")
    elif runtime.name != ".token-usage-runtime" and not (runtime / "token-usage.cmd").is_file():
        raise ValueError("Run the installed portable token-usage command to install updates")
    name, signed = portable_release_package(release, variant)
    data = verified_asset(release, name, 20_000_000)
    with tempfile.TemporaryDirectory(prefix=".update-", dir=runtime) as scratch:
        staging = Path(scratch)
        verify_signature(data, signed, staging)
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            names = set(archive.namelist())
            roots = [Path(candidate).stem for candidate in (SERVER_ASSET, LEGACY_SERVER_ASSET)
                     if Path(candidate).stem + "/token_usage.py" in names]
            if len(roots) != 1:
                raise ValueError("The signed update has an invalid portable runtime directory")
            for name in RUNTIME_FILES:
                member = archive.getinfo(roots[0] + "/" + name)
                if not 0 < member.file_size < 2_000_000:
                    raise ValueError("The signed update does not contain a valid portable runtime")
                (staging / name).write_bytes(archive.read(member))
            if terminal:
                member = f"{roots[0]}/bin/{variant}/{terminal.name}"
                if member not in names or not 0 < archive.getinfo(member).file_size < 20_000_000:
                    raise ValueError("The signed update does not contain this Terminal executable")
                replacement = staging / terminal.name
                replacement.write_bytes(archive.read(member))
                replacement.chmod(0o755)
        check = subprocess.run((sys.executable, str(staging / "token_usage.py"), "--version"),
                               capture_output=True, text=True, timeout=10, check=False)
        if check.returncode or check.stdout.strip() != "token-usage " + release["version"]:
            raise ValueError("The signed runtime version does not match the release")
        if terminal:
            check = subprocess.run((str(replacement), "--version"), capture_output=True, text=True, timeout=10, check=False)
            if check.returncode or check.stdout.strip() != "token-usage " + release["version"]:
                raise ValueError("The signed Terminal executable version does not match the release")
        with store.lock():
            if terminal and hashlib.sha256(terminal.read_bytes()).hexdigest() != installed_digest:
                raise ValueError("Another process updated the Terminal command")
            for name in RUNTIME_FILES:
                (staging / ("old-" + name)).write_bytes((runtime / name).read_bytes())
            changed = []
            old_terminal = None
            saved_terminal = False
            try:
                for name in RUNTIME_FILES:
                    os.replace(staging / name, runtime / name)
                    changed.append(name)
                if terminal:
                    old_terminal = (runtime / ".token-usage-previous.exe") if os.name == "nt" else staging / "old-terminal"
                    if os.name == "nt":
                        # Windows keeps an image mapped while its parent waits for this updater.
                        os.replace(terminal, old_terminal)
                    else:
                        shutil.copy2(terminal, old_terminal)
                    saved_terminal = True
                    (staging / marker.name).write_text(hashlib.sha256(replacement.read_bytes()).hexdigest() + "\n")
                    os.replace(replacement, terminal)
                    os.replace(staging / marker.name, marker)
            except OSError:
                if saved_terminal:
                    os.replace(old_terminal, terminal)
                for name in changed:
                    os.replace(staging / ("old-" + name), runtime / name)
                raise


def cursor_usage_credentials(store):
    environment = portable_profiles.environment(store, Store(store.root / "Credentials"), "cursor", os.environ)
    return accounts.cursor_usage_credentials(environment)


def read_cursor_dashboard(credentials):
    cookie, fingerprint, message = credentials
    started = time.time()
    report, message = accounts.cursor_dashboard(cookie) if cookie else (None, message)
    return started, fingerprint, report, message


def save_cursor_dashboard(state, reading):
    started, fingerprint, report, message = reading
    if started < state.get("cursorAccountCheckedAt", 0):
        return
    if report is not None:
        state["cursorAccountUsage"] = report
    elif not fingerprint or state.get("cursorAccountCredential") != fingerprint or message == accounts.CURSOR_AUTH_MESSAGE:
        state.pop("cursorAccountUsage", None)
    state["cursorAccountCredential"] = fingerprint
    state["cursorAccountCheckedAt"] = started
    state["cursorAccountUsageMessage"] = message


def cached_cursor_dashboard(state, credentials):
    _, fingerprint, message = credentials
    if not fingerprint or state.get("cursorAccountCredential") != fingerprint:
        return None, message
    return state.get("cursorAccountUsage"), state.get("cursorAccountUsageMessage")


def show_cursor_dashboard(store, args, zh):
    state = store.observations()
    if args.imported:
        report = state.get("cursorImportedUsage")
        message = ("No Cursor usage CSV has been imported." if report is None else None)
    else:
        credentials = cursor_usage_credentials(store)
        if not args.cached:
            reading = read_cursor_dashboard(credentials)
            state = store.mutate("observations.json", {}, lambda values: save_cursor_dashboard(values, reading))
        report, message = cached_cursor_dashboard(state, credentials)
        if report is None:
            report = state.get("cursorImportedUsage")
    output = {}
    if report is not None:
        start = read_storage_date(report.get("startAt"))
        fetched = read_storage_date(report.get("fetchedAt"))
        since = (dt.datetime.now(dt.timezone.utc).date() - dt.timedelta(days=args.days - 1)).isoformat() if args.days else None
        rows = []
        for bucket in report.get("buckets") or []:
            day = read_storage_date(bucket.get("day"))
            if day and (since is None or day[:10] >= since):
                rows.append({**bucket, "day": day})
        output["report"] = {"startAt": start, "fetchedAt": fetched, "buckets": rows}
        if report.get("importedFromCSV"):
            output["report"]["importedFromCSV"] = True
    if message:
        output["message"] = message
    if args.json:
        return show_json(output)
    print("Grok Build 账户活动" if zh else "Grok Build account activity")
    if report is not None:
        if report.get("importedFromCSV"):
            stamp_label = "已导入 CSV" if zh else "CSV imported"
        else:
            stamp_label = "更新于" if zh else "Updated"
        print(stamp_label + " · " + (fetched or "—"))
        sources = {"ide": "IDE", "cli": "CLI", "cloud": "云端" if zh else "Cloud"}
        for row in rows:
            amount = record_total(row["tokens"])
            values = [row["day"][:10], row.get("model") or ("未知模型" if zh else "Unknown model"),
                      sources.get(row.get("source"), "来源未知（全账户）" if zh else "Source unknown (account-wide)"),
                      f"{amount:,}" if amount is not None else "—"]
            print("  " + " · ".join(map(safe, values)))
    if message:
        localized = {
            "Sign in to Cursor to load dashboard token usage.": "设置 CURSOR_USAGE_COOKIE 后可读取 Cursor 账户用量。",
            "Cursor dashboard token usage is temporarily unavailable.": "暂时无法读取 Cursor 账户面板的 Token 用量。",
            "Cursor dashboard returned an incomplete usage history.": "Cursor 账户面板返回的用量记录不完整。",
            "No Cursor usage CSV has been imported.": "尚未导入 Cursor 用量 CSV。",
            "Account subscription quota is unavailable for this API or cloud credential.": "此 API 或云端凭证无法读取账户订阅配额。",
        }
        print(safe((localized.get(message, message) if zh else message).replace("Cursor", "Grok Build")))


def configure_cursor_hook(action):
    words = runtime_command(["cursor-hooks", "record"])
    if os.name == "nt":
        quoted = ["'" + value.replace("'", "''") + "'" for value in words]
        command_line = "& " + " ".join(quoted)
    else:
        command_line = shlex.join(words)
    return agent.cursor_hook_config(command_line, {"enable": True, "disable": False}.get(action))


def run(root, store, args):
    config = store.settings()
    zh = config["language"] == "simplifiedChinese" or (config["language"] == "system" and
                                                         os.environ.get("LANG", "").lower().startswith("zh_cn"))
    collector = Collector(store)
    command = args.command
    if command == "speed" and (args.live or args.follow):
        if not args.live or args.start or args.until or args.days or args.cached or args.search:
            raise ValueError("Use --live with --follow, --provider, --model, --session, or --json.")
        observer = LiveOutputObserver()
        interval = live_speed_interval(config)
        while True:
            rows = [row for row in observer.read(store, config, provider=args.provider, refresh_remote=args.follow)
                    if (not args.model or (row.get("model") or "").casefold() == args.model.casefold())
                    and (not args.session or args.session in (row["conversationID"], row.get("parentConversationID")))]
            sample = observer.sample(rows, dt.datetime.now(dt.timezone.utc), interval)
            if args.json:
                show_json(sample, compact=args.follow)
            elif sample["sessions"]:
                unit = "Token/秒" if zh else "tokens/s"
                for row in sample["sessions"]:
                    label = [NAMES[row["provider"]], row["model"], row["title"] or row["conversationID"], row["origin"]]
                    print(" · ".join(safe(value) for value in label if value) +
                          f" · {row['output'] / sample['windowSeconds']:.2f} {unit}", flush=True)
            else:
                print("等待 CLI 报告输出…" if zh else "Waiting for a CLI to report output…", flush=True)
            if not args.follow:
                return
            time.sleep(interval)
    if command == "sources" and args.action:
        return manage_source(store, args, zh)
    if command in ("account", "plan"):
        def check_quota(provider_id, output_json):
            state = collector.tick(selector=provider_id, mode="quota", force=True)
            print_accounts(account_rows(state, provider_id, store, display_settings=config), output_json, zh)

        return portable_profiles.run(args, store, Store(store.root / "Credentials"), zh, check_quota=check_quota)
    if command == "version":
        print(f"token-usage {VERSION}")
    elif command == "help":
        root.parse_args([*args.topic, "--help"])
    elif command == "settings":
        set_preferences(store, args, zh)
    elif command == "cursor-usage":
        show_cursor_dashboard(store, args, zh)
    elif command == "cursor-hooks":
        if args.action == "record":
            agent.cursor_hook_record(sys.stdin.buffer.read(agent.CURSOR_HOOK_PAYLOAD_LIMIT + 1), store.root / "CursorHooks")
            print("{}")
        else:
            enabled = configure_cursor_hook(args.action)
            if enabled:
                print("已启用 Grok Build 桌面端采集。" if zh else "Grok Build desktop capture is enabled.")
            else:
                print("已关闭 Grok Build 桌面端采集。" if zh else "Grok Build desktop capture is disabled.")
    elif command == "refresh":
        state = collector.tick(selector=args.provider, mode="all", force=True, refresh_pricing=False)
        visible = overview_providers(config, args.provider)
        entries = [row for row in records(store) if row["provider"] in visible
                   and host_cli_switch(config, row["provider"], row.get("origin"), "usageEnabled")]
        report = build_report("overview", entries, store.read("prices.json", {}), display_order(config))
        quotas = [row for row in account_rows(state, args.provider, store, display_settings=config) if row["provider"] in visible]
        if args.json:
            sources = [source for name, source in state["sources"].items() if name in visible]
            return show_json({**report, "planQuota": plan_allowance(config, quotas), "sources": sources, "accounts": quotas, "remote": state["remoteStatus"]})
        print_report("overview", report, zh)
        print("数据源" if zh else "Usage sources")
        print_sources(state, args.provider, False, zh, store=store, include_removed=False)
        print("账户配额" if zh else "Account quota")
        print_accounts(quotas, False, zh)
    elif command in ("overview", "sessions", "models", "speed", "scan", "watch", "sources", "accounts", "export"):
        mode = "quota" if command == "accounts" else "all" if command in ("overview", "scan", "watch") else "usage"
        while True:
            state = store.observations() if args.cached else collector.tick(
                selector=args.provider, mode=mode, force=command in ("scan", "sources", "accounts"))
            if command == "sources":
                return print_sources(state, args.provider, args.json, zh, store, args.all, args.search)
            if command == "accounts":
                return print_accounts(account_rows(state, args.provider, store, display_settings=config), args.json, zh)
            inventory = []
            if command == "sessions" or args.session:
                for stored in state.get("inventory") or []:
                    row = {key: value for key, value in stored.items() if value is not None}
                    if row.get("provider") in PROVIDERS and isinstance(row.get("conversationID"), str):
                        date = read_storage_date(row.get("timestamp"))
                        if date:
                            row["timestamp"] = date
                        inventory.append(row)
            metadata = {conversation_key(row): {key: row[key] for key in ("title", "project", "source") if key in row}
                        for row in inventory}
            stored = records(store)
            if command != "export":
                stored = [row for row in stored if host_cli_switch(config, row["provider"], row.get("origin"), "usageEnabled")]
            is_overview = command in ("overview", "scan", "watch")
            if is_overview or command == "speed":
                config = store.settings()
                visible = overview_providers(config, args.provider)
                stored = [row for row in stored if row["provider"] in visible]
            family = conversation_hierarchy(stored, inventory)[1] if args.session else None
            rows = list(select(({**metadata.get(conversation_key(row), {}), **row} for row in stored), args, family))
            if command == "speed":
                speed = output_token_speed(rows)
                if args.json:
                    return show_json(speed)
                print("已记录的输出 Token 速度" if zh else "Recorded output token speed")
                if speed["peak"]:
                    unit = "Token/分钟" if zh else "tokens/min"
                    peak = speed["peak"]
                    print(("活跃分钟平均" if zh else "Average per active minute") + f" · {speed['average']:,.1f} {unit}")
                    print(("峰值分钟" if zh else "Peak minute") + f" · {peak['tokens']:,} {unit} · {peak['start']}")
                else:
                    print("当前视图没有带时间的输出用量。" if zh else "No timed output usage in this view.")
                if speed["missingEvents"]:
                    print(("不完整记录" if zh else "Incomplete records") + f" · {speed['missingEvents']:,}")
                return
            if command == "export":
                if args.file == "-":
                    return show_json(rows)
                Path(args.file).write_text(json.dumps(rows, ensure_ascii=True, indent=2) + "\n", encoding="utf-8")
                print(f"{len(rows)} {'条用量记录已导出' if zh else 'usage records exported'}")
                return
            # Keep ancestors for grouping even if the query selected only a child's model or date.
            report = build_report(command, rows, store.read("prices.json", {}), display_order(config), inventory,
                                  getattr(args, "sort", "tokens"), getattr(args, "ascending", None))
            if is_overview:
                quotas = [row for row in account_rows(state, args.provider, store, display_settings=config) if row["provider"] in visible]
                report["planQuota"] = plan_allowance(config, quotas)
            if command == "watch":
                report["accounts"] = quotas
                report["remote"] = state["remoteStatus"]
            if args.json:
                show_json(report, compact=command == "watch")
            else:
                print_report(command if command in ("sessions", "models") else "overview", report, zh,
                             model_columns=config.get("modelUsageColumns"))
            if command != "watch":
                break
            time.sleep(args.every)
    elif command in ("import", "capture"):
        if command == "import" and args.file.suffix.lower() == ".csv" and args.provider in (None, "cursor"):
            report = accounts.cursor_csv_report(args.file)
            store.mutate("observations.json", {}, lambda state: state.update(cursorImportedUsage=report))
            count = sum(bucket["events"] for bucket in report["buckets"])
            print(f"{count} {'条 Grok Build 账户事件已导入' if zh else 'Grok Build account events imported'}")
            return
        if command == "capture":
            with tempfile.TemporaryDirectory(prefix="token-usage-capture-") as folder:
                path = Path(folder) / f"{Path(folder).name}.jsonl"
                with path.open("wb") as stream:
                    shutil.copyfileobj(sys.stdin.buffer, stream)
                incoming = read_import(path, args.provider)
        else:
            incoming = read_import(args.file, args.provider)
        if not incoming:
            raise ValueError("No attributable usage records were found")
        count = merge(store, incoming)
        print(f"{count} {'条用量记录已更新' if zh else 'usage records updated'}")
    elif command == "remote":
        action = args.action or "list"
        output_json = getattr(args, "json", False)
        if action in ("list", "discover"):
            values = ssh_hosts() if action == "discover" else [row["destination"] for row in config["remoteHosts"]]
            if output_json:
                return show_json(values)
            for item in values:
                print(item)
        elif action in ("add", "remove", "install", "deploy"):
            host = args.host.strip()
            if not DESTINATION.fullmatch(host):
                raise ValueError("Enter an SSH alias or user@host")
            if action in ("add", "install", "deploy"):
                ssh_runner(host)
            if action in ("add", "remove"):
                def edit(settings):
                    hosts = [value for value in settings.get("remoteHosts", []) if value["destination"] != host]
                    if action == "add":
                        hosts.append({"destination": host})
                    settings["remoteHosts"] = hosts
                store.mutate("settings.json", dict(DEFAULTS), edit)
            print(("SSH 主机已更新" if zh else "SSH host updated") + " · " + host)
        else:
            print_sources(collector.tick(args.provider, force=True), args.provider, output_json, zh)
    elif command == "pricing":
        prices = accounts.refresh_prices(store, REFERENCE) if args.action == "refresh" else store.read("prices.json", {})
        sources = accounts.pricing_sources(prices)
        if getattr(args, "json", False):
            return show_json({**prices, "sources": sources})
        for source in sources:
            name = NAMES["cursor"] if source["id"] == "cursor" else source["name"]
            print(f"{name} · {source['url']} · {len(source.get('rates', []))} {'个价格条目' if zh else 'rates'}")
            if source.get("message"):
                print("  " + safe(source["message"]))
    elif command == "updates":
        install = args.action == "install"
        result = check_update(GITHUB_RELEASE if install else config.get("updateManifestURL") or GITHUB_RELEASE)
        if result and install:
            install_update(result, store)
            print(("已安装更新" if zh else "Update installed") + " · " + result["version"])
            return
        if result:
            result.pop("assets", None)
        if getattr(args, "json", False):
            return show_json(result)
        if result:
            print(f"{'有可用更新' if zh else 'Update available'} · {safe(result['version'])} · {safe(result['url'])}")
        else:
            print("当前已是最新版本。" if zh else "You're using the latest version.")


def prepare_rust_report(store, arguments):
    parser = argparse.ArgumentParser(prog="token-usage")
    parser.add_argument("mode", choices=("overview", "usage"))
    parser.add_argument("--provider", type=provider)
    parser.add_argument("--cached", action="store_true")
    parser.add_argument("--text", action="store_true")
    options = parser.parse_args(arguments)
    overview = options.mode == "overview"
    state = (store.observations() if options.cached else
             Collector(store).tick(selector=options.provider, mode="all" if overview else "usage"))
    quotas = []
    text = io.StringIO()
    if overview:
        config = store.settings()
        visible = overview_providers(config, options.provider)
        results = account_rows(state, options.provider, store, display_settings=config)
        quotas = plan_allowance(config, [result for result in results if result["provider"] in visible])
        if options.text and quotas:
            zh = config["language"] == "simplifiedChinese" or (
                config["language"] == "system" and os.environ.get("LANG", "").lower().startswith("zh_cn"))
            with contextlib.redirect_stdout(text):
                print("套餐剩余额度" if zh else "Remaining plan allowance")
                print_accounts(quotas, False, zh)
    show_json({"planQuota": quotas, "quotaText": text.getvalue()}, compact=True)


def main():
    agent.require_supported_mac()
    store = Store(data_root())
    args = sys.argv[1:] or ["overview"]
    try:
        if args[0] == "__prepare-rust-report":
            prepare_rust_report(store, args[1:])
            return 0
        parser = argument_parser()
        if args[0] in {"--provider", "--days", "--model", "--search", "--session", "--json", "--cached"}:
            args.insert(0, "overview")
        result = run(parser, store, parser.parse_args(args))
    except KeyboardInterrupt:
        return 130
    except (ValueError, OSError, KeyError, zipfile.BadZipFile, subprocess.SubprocessError, argparse.ArgumentTypeError) as error:
        print(f"Error · {safe(error)}", file=sys.stderr)
        return 1
    return result if type(result) is int else 0


if __name__ == "__main__":
    raise SystemExit(main())
