"""Account and official pricing sources for the portable Terminal edition."""

from concurrent.futures import ThreadPoolExecutor
from collections import namedtuple
from contextlib import closing
import base64
import binascii
import csv
import datetime as dt
from decimal import Decimal, InvalidOperation
from functools import lru_cache
from html import unescape
from html.parser import HTMLParser
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import queue
import re
import shutil
import sqlite3
import subprocess
import tempfile
import threading
import time
from urllib import error, parse, request

from token_usage_agent import rust_executable, MAX_COUNT, cursor_ide_directory, directory, first, integer, obj, optional_object, timestamp

EXECUTABLES = {
    "codex": ("codex",), "claude": ("claude",), "grok": ("grok",), "cursor": ("cursor-agent", "agent"),
    "antigravity": ("agy", "antigravity"), "opencode": ("opencode",), "zcode": ("zcode",), "kimi": ("kimi",),
    "devin": ("devin",), "minimax": ("minimax", "minimax-code"),
}
REFERENCE = dt.datetime(2001, 1, 1, tzinfo=dt.timezone.utc)
PERIODS = {300: "Five-hour limit", 1440: "Daily limit", 10080: "Weekly limit", 43200: "Monthly limit"}
CURSOR_API_KEY_MESSAGE = "Account subscription quota is unavailable for this API or cloud credential."
CURSOR_AUTH_MESSAGE = "Cursor rejected this session. Sign in again or update the saved session cookie."


class NoRedirect(request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def find_executable(provider, environment=None):
    environment = os.environ if environment is None else environment
    local = (".local/bin", "bin", ".grok/bin", ".cursor/bin", ".opencode/bin", ".bun/bin", ".gemini/bin")
    extra = [Path.home() / item for item in local]
    if os.name == "nt":
        extra.extend((Path(environment.get("LOCALAPPDATA", Path.home())) / "agy" / "bin",
                      Path(environment.get("APPDATA", Path.home())) / "npm"))
    path = os.pathsep.join([environment.get("PATH", ""), *map(str, extra)])
    for name in EXECUTABLES.get(provider, ()):
        executable = shutil.which(name, path=path)
        if executable:
            return executable
    return None


def secret(value):
    if isinstance(value, str) and len(value) <= 32_768 and not any(ord(ch) < 32 or ord(ch) == 127 for ch in value):
        return value.strip() or None
    return None


def account_identity_key(login=None, account_id=None):
    email = secret(login)
    if email and len(email) <= 254 and re.fullmatch(r"[^\s@]+@[^\s@]+", email):
        identity = "login:" + email.lower()
    else:
        account_id = secret(account_id)
        if not account_id or not re.fullmatch(r"[A-Za-z0-9_.:-]{1,128}", account_id):
            return None
        identity = "id:" + account_id.lower()
    return sha256(identity.encode("utf-8")).hexdigest()


def hosted_token_claims(value, *, allow_expired=False):
    token = secret(value)
    if not token or not re.fullmatch(r"[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+", token):
        return {}
    payload = token.split(".")[1]
    try:
        claims = obj(json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4))))
    except (ValueError, UnicodeError, binascii.Error):
        return {}
    expiry = number(claims.get("exp"))
    return {} if not allow_expired and expiry is not None and expiry <= time.time() else claims


def hosted_account_identity(provider, env):
    if env.get("TOKEN_USAGE_PROFILE_AUTHENTICATION") not in (None, "", "native"):
        return None, None
    home = Path(env.get("USERPROFILE" if os.name == "nt" else "HOME") or Path.home())
    if provider == "antigravity":
        if env.get("AGY_ADC_AUTH", "").lower() in ("1", "true"):
            return None, None
        folder = Path(env.get("ANTIGRAVITY_CLI_DIR") or home / ".gemini" / "antigravity-cli").expanduser()
        auth = optional_object(folder / "oauth_creds.json")
        if not (secret(auth.get("access_token")) or secret(auth.get("refresh_token"))):
            return None, None
        claims = hosted_token_claims(auth.get("id_token"), allow_expired=True)
        if claims.get("iss") not in ("accounts.google.com", "https://accounts.google.com"):
            return None, None
        email = secret(claims.get("email")) if claims.get("email_verified") is True else None
        label = email[0] + "•••@•••" if email and email[0].isalnum() else None
        return account_identity_key(email, claims.get("sub")), label
    if provider == "claude":
        folder = Path(env.get("CLAUDE_CONFIG_DIR") or home / ".claude").expanduser()
        identity = obj(optional_object(folder / ".claude.json").get("oauthAccount"))
        if not identity and not env.get("TOKEN_USAGE_PROFILE_AUTHENTICATION"):
            identity = obj(optional_object(home / ".claude.json").get("oauthAccount"))
        return account_identity_key(identity.get("emailAddress"), identity.get("accountUuid")), secret(identity.get("displayName"))
    if provider == "codex":
        folder = Path(env.get("CODEX_HOME") or home / ".codex").expanduser()
        tokens = obj(optional_object(folder / "auth.json").get("tokens"))
        if identity := hosted_token_claims(tokens.get("id_token")):
            email = secret(identity.get("email"))
            label = email[0] + "•••@•••" if email and email[0].isalnum() else None
            return account_identity_key(email if identity.get("email_verified") is not False else None, tokens.get("account_id")), label
    if provider == "cursor" and not env.get("CURSOR_USAGE_COOKIE"):
        configs = (Path(env.get("CURSOR_CONFIG_DIR") or home / ".cursor"),
                   Path(env.get("XDG_CONFIG_HOME") or home / ".config") / "cursor")
        for folder in configs:
            auth = optional_object(folder / "auth.json")
            if hosted_token_claims(auth.get("accessToken") or auth.get("access_token")).get("sub"):
                email = secret(auth.get("email"))
                return account_identity_key(email), email
        database = cursor_ide_directory(env) / "state.vscdb"
        if database.is_file():
            try:
                with closing(sqlite3.connect(database.resolve().as_uri() + "?mode=ro", uri=True, timeout=.3)) as connection:
                    rows = dict(connection.execute("SELECT key, substr(value, 1, 24001) FROM ItemTable "
                                                   "WHERE key IN ('cursorAuth/accessToken', 'cursorAuth/cachedEmail')"))
                token = rows.get("cursorAuth/accessToken")
                if isinstance(token, bytes):
                    token = token.decode("utf-8", "replace")
                if isinstance(token, str) and (token.startswith("cursor-safe-storage:") or hosted_token_claims(token).get("sub")):
                    email = rows.get("cursorAuth/cachedEmail")
                    if isinstance(email, bytes):
                        email = email.decode("utf-8", "replace")
                    return account_identity_key(email), secret(email)
            except (OSError, ValueError, sqlite3.Error):
                pass
    return None, None


def cookie_header(value, name):
    value = secret(value)
    if value and value.lower().startswith("cookie:"):
        value = value[7:].strip()
    return value if value and cookie_value(value, name) else None


def cookie_value(value, name):
    for part in value.split(";"):
        key, _, field = part.strip().partition("=")
        if key == name and field:
            return field
    return None


def get_json(url, headers=None):
    accepted = {"User-Agent": "CLI-Token-Usage", "Accept": "application/json", **(headers or {})}
    opener = request.build_opener(NoRedirect())
    with opener.open(request.Request(url, headers=accepted), timeout=12) as source:
        return obj(json.loads(source.read(2_000_000)))


def bearer(key):
    return {"Authorization": "Bearer " + key}


def number(value):
    if isinstance(value, bool):
        return None
    try:
        val = float(value)
        return val if math.isfinite(val) else None
    except (ValueError, TypeError, OverflowError):
        return None


def ratio(used, limit):
    used, limit = number(used), number(limit)
    return 100 * used / limit if used is not None and limit is not None and limit > 0 else None


def measured_reset(value):
    stamp = timestamp(value) or (timestamp(number(value)) if isinstance(value, str) else None)
    return (dt.datetime.fromisoformat(stamp.replace("Z", "+00:00")) - REFERENCE).total_seconds() if stamp else None


def is_five_hour_window(window):
    if window.get("durationMinutes") is not None:
        return window["durationMinutes"] == 300
    label = window.get("name", "").rsplit("·", 1)[-1].casefold()
    label = re.sub(r"[\s_-]+", "", label)
    return re.fullmatch(r"(?:5h|(?:5|five)hours?|300minutes?|5小时)(?:limit|上限)?", label) is not None


QuotaWindowSelection = namedtuple("QuotaWindowSelection", "windows primary next_reset")


def quota_window_selection(windows, settings):
    """Choose a summary within the preferred active period, preserving provider order for details."""
    prefer_five = (settings.get("menuBarOptions") or {}).get("quotaWindowPreference") != "other"
    now = (dt.datetime.now(dt.timezone.utc) - REFERENCE).total_seconds()
    groups = {}
    for window in windows:
        reset = window.get("resetsAt")
        if isinstance(reset, str):
            reset = measured_reset(reset)
        priority = (reset is not None and reset <= now, is_five_hour_window(window) != prefer_five)
        groups.setdefault(priority, []).append((window, reset))
    ordered = []
    primary = next_reset = None
    for _, group in sorted(groups.items()):
        ordered.extend(row for row, _ in group)
        if primary is None:
            metered = [row for row, _ in group if number(row.get("usedPercent")) is not None]
            primary = max(metered, key=lambda row: float(row["usedPercent"]), default=None)
            next_reset = min((at for _, at in group if at is not None and at > now), default=None)
    if primary is not None and ordered[0] is not primary:
        ordered.remove(primary)
        ordered.insert(0, primary)
    return QuotaWindowSelection(ordered, primary, next_reset)


def quota_unit(value):
    if isinstance(value, str):
        raw = value.strip().lower().removeprefix("unit_")
        for unit in ("tokens", "requests", "credits", "prompts"):
            if raw in (unit, unit[:-1]):
                return unit
        if raw in ("usd", "cny"):
            return raw.upper()
    return None


def window(name, percent, resets=None, duration=None, remaining_amount=None, limit_amount=None, unit=None):
    percent = number(percent)
    if percent is None or percent < 0:
        return None
    value = {"name": name, "usedPercent": min(100, percent)}
    reset = measured_reset(resets)
    if reset is not None:
        value["resetsAt"] = reset
    if duration is not None:
        value["durationMinutes"] = duration
    remaining, limit = number(remaining_amount), number(limit_amount)
    if remaining is not None and limit is not None and limit > 0 and 0 <= remaining <= limit:
        value.update(remainingAmount=remaining, limitAmount=limit)
        if unit:
            value["unit"] = unit
    return value


def present(values):
    return [value for value in values if value is not None]


def command(executable, arguments, environment):
    return subprocess.check_output((executable, *arguments), stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                   timeout=12, env={**environment, "LC_ALL": "C", "LANG": "C"}).decode("utf-8", "replace")


def codex(executable, environment):
    if not executable:
        return [], None
    if binary := rust_executable():
        result = subprocess.run([binary, "__codex-account", executable], env=environment, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, timeout=17, check=True)
        reading = json.loads(result.stdout)
        return reading["windows"], reading.get("plan")
    result = queue.Queue(maxsize=1)
    with subprocess.Popen((executable, "app-server", "--listen", "stdio://"), stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, encoding="utf-8", env=environment) as process:
        def read():
            responses = {}
            try:
                initialize = {"id": 1, "method": "initialize",
                              "params": {"clientInfo": {"name": "cli-token-usage", "version": "1.1.0"}}}
                process.stdin.write(json.dumps(initialize) + "\n")
                process.stdin.flush()
                for line in process.stdout:
                    try:
                        row = obj(json.loads(line))
                    except ValueError:
                        continue
                    if row.get("id") == 1:
                        calls = ({"method": "initialized"}, {"id": 2, "method": "account/rateLimits/read"},
                                 {"id": 3, "method": "account/read", "params": {"refreshToken": False}})
                        process.stdin.write("".join(json.dumps(call) + "\n" for call in calls))
                        process.stdin.flush()
                    elif row.get("id") in (2, 3):
                        responses[row["id"]] = obj(row.get("result"))
                        if len(responses) == 2:
                            break
            except (OSError, UnicodeError, ValueError):
                pass
            result.put(responses)

        thread = threading.Thread(target=read, daemon=True)
        thread.start()
        try:
            responses = result.get(timeout=12)
        except queue.Empty:
            responses = {}
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    process.kill()
            thread.join(timeout=2)
    limits = responses.get(2, {})
    account = obj(responses.get(3, {}).get("account"))
    legacy = obj(limits.get("rateLimits"))
    catalogs = sorted(obj(limits.get("rateLimitsByLimitId")).items())
    if legacy:
        catalogs.append((legacy.get("limitId") or "codex", legacy))
    windows = {}
    for key, bucket in catalogs:
        for role in ("primary", "secondary"):
            row = obj(obj(bucket).get(role))
            duration = integer(row.get("windowDurationMins"))
            title = PERIODS.get(duration) or (f"{duration}-minute limit" if isinstance(duration, int) else role.title() + " limit")
            if key != "codex":
                title = f"{bucket.get('limitName') or key} · {title}"
            reading = window(title, row.get("usedPercent"), row.get("resetsAt"), duration)
            if reading:
                windows.setdefault(title, reading)
    return list(windows.values()), account.get("planType") or legacy.get("planType")


def antigravity_identity(log):
    line = next((item for item in reversed(log.splitlines()) if "] applyAuthResult:" in item), "")
    found = re.search(r"\] applyAuthResult: email=([A-Za-z0-9._+%-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}), authMethod=consumer, quotaProject=\s*$", line)
    return account_identity_key(found[1]) if found else None


def antigravity(executable, environment):
    if not executable:
        return [], None
    identity = None
    with tempfile.TemporaryDirectory(prefix="antigravity-quota-") as root:
        log = Path(root) / "quota.log"
        try:
            output = command(executable, ("-p", "/usage", "--log-file", str(log)), environment)
        except subprocess.CalledProcessError:
            output = command(executable, ("-p", "/usage"), environment)
        try:
            if log.stat().st_size <= 250_000:
                identity = antigravity_identity(log.read_text(encoding="utf-8", errors="replace"))
        except OSError:
            pass
    values = []
    labels = {"Five Hour Limit Remaining": ("Five-hour limit", 300), "Weekly Limit Remaining": ("Weekly limit", 10080)}
    for line in output.splitlines():
        fields = [item.strip() for item in line.split("\t")]
        if len(fields) >= 3 and fields[1] in labels and fields[2].endswith("%"):
            name, minutes = labels[fields[1]]
            remaining = number(fields[2][:-1])
            if remaining is not None and 0 <= remaining <= 100:
                values.append(window(f"{fields[0]} · {name}", 100 - remaining, fields[3] if len(fields) > 3 else None, minutes))
    windows = present(values)
    return windows, identity if windows else None


def cursor_cookie(env):
    """Find a current Cursor sign-in without accessing protected browser or platform key storage."""
    provided = cookie_header(env.get("CURSOR_USAGE_COOKIE"), "WorkosCursorSessionToken")
    if provided:
        return "WorkosCursorSessionToken=" + cookie_value(provided, "WorkosCursorSessionToken"), None

    def from_token(token):
        if not isinstance(token, str) or len(token) > 24_000:
            return None
        token = token.strip()
        if not re.fullmatch(r"[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+", token):
            return None
        payload = token.split(".")[1]
        try:
            data = obj(json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4))))
        except (ValueError, UnicodeError, binascii.Error):
            return None
        subject = secret(data.get("sub"))
        expiration = number(data.get("exp"))
        if not subject or len(subject) > 512 or expiration is not None and expiration <= time.time():
            return None
        return "WorkosCursorSessionToken=" + parse.quote(subject, safe="") + "%3A%3A" + token

    home = Path(env.get("USERPROFILE" if os.name == "nt" else "HOME") or Path.home())
    dirs = (Path(env.get("CURSOR_CONFIG_DIR") or home / ".cursor"),
            Path(env.get("XDG_CONFIG_HOME") or home / ".config") / "cursor")
    for folder in dirs:
        path = folder / "auth.json"
        try:
            with path.open("rb") as stream:
                raw = stream.read(128 * 1024 + 1)
            resolved = obj(json.loads(raw)) if len(raw) <= 128 * 1024 else {}
        except (OSError, ValueError, UnicodeError):
            continue
        if cookie := from_token(resolved.get("accessToken") or resolved.get("access_token")):
            return cookie, None
    database = cursor_ide_directory(env) / "state.vscdb"
    if database.is_file():
        try:
            with closing(sqlite3.connect(database.resolve().as_uri() + "?mode=ro", uri=True, timeout=.3)) as connection:
                row = connection.execute("SELECT substr(value, 1, 24001) FROM ItemTable WHERE key = ? LIMIT 1",
                                         ("cursorAuth/accessToken",)).fetchone()
            if row:
                token = row[0]
                if isinstance(token, bytes):
                    token = token.decode("utf-8", "replace")
                if cookie := from_token(token):
                    return cookie, None
                if isinstance(token, str) and token.startswith("cursor-safe-storage:"):
                    return None, "Cursor protects the locally stored sign-in. Save an authorized session cookie to check quota."
        except (OSError, ValueError, sqlite3.Error):
            pass
    return None, "Sign in to Cursor or provide an authorized Cursor session cookie."


def cursor(env, cookie=None):
    if cookie is None:
        cookie, _ = cursor_cookie(env)
    if not cookie:
        return [], None
    headers = {"Cookie": cookie, "Origin": "https://cursor.com",
               "Referer": "https://cursor.com/dashboard"}
    summary = get_json("https://cursor.com/api/usage-summary", headers)
    if summary.get("isUnlimited") is True:
        return [], summary.get("membershipType")
    usage = obj(summary.get("individualUsage"))
    bucket = obj(usage.get("plan")) or obj(usage.get("overall"))
    if bucket.get("enabled") is False:
        bucket = obj(usage.get("overall"))
    reset = summary.get("billingCycleEnd")
    values = []
    def metered(name, pool, prefer_reported):
        limit = number(pool.get("limit"))
        used = number(first(pool, "used", "includedSpend"))
        remaining = number(pool.get("remaining"))
        if used is None and remaining is not None and limit is not None:
            used = limit - remaining
        reported = number(pool.get("totalPercentUsed"))
        measured = ratio(used, limit)
        percent = next((value for value in ((reported, measured) if prefer_reported else (measured, reported))
                        if value is not None), None)
        if remaining is None and used is not None and limit is not None:
            remaining = max(0, limit - used)
        if measured is not None and percent is not None and abs(percent - measured) > 1:
            remaining = None
        unit = quota_unit(pool.get("unit"))
        return window(name, percent, reset, remaining_amount=remaining if unit else None, limit_amount=limit, unit=unit)

    if bucket.get("enabled") is not False:
        for name, value in (("Cursor Models", bucket.get("autoPercentUsed")),
                            ("Other Models", bucket.get("apiPercentUsed"))):
            values.append(window(name, value, reset))
        values.append(metered("Plan", bucket, True))
    demand = obj(usage.get("onDemand"))
    if demand.get("enabled"):
        values.append(metered("On-demand limit", demand, False))
    return present(values), summary.get("membershipType")


def cursor_usage_report(rows, start, end):
    seen, grouped = set(), {}
    for row in rows:
        row = obj(row)
        if row.get("product") != "cursor" or row.get("chargeCategory") != "usage":
            continue
        identity, stamp = row.get("billingItemId"), timestamp(row.get("eventTime"))
        if not isinstance(identity, str) or not identity or not stamp or identity in seen:
            continue
        when = dt.datetime.fromisoformat(stamp.replace("Z", "+00:00"))
        if not start <= when <= end:
            continue
        meter = {key.casefold().replace(" ", "-"): count for key, value in obj(row.get("usage")).items()
                 if (count := integer(value)) is not None}
        extra = obj(row.get("displayExtras"))
        output = meter.get("completion-text-tokens")
        prompt = meter.get("prompt-text-tokens")
        hit = meter.get("cached-prompt-text-tokens")
        write = meter.get("cache-write-text-tokens")
        inputs = [value for value in (prompt, hit, write) if value is not None]
        counted_input = integer(sum(inputs)) if inputs else None
        total = integer(row.get("totalTokens", extra.get("totalTokens")))
        if total is None and counted_input is not None and output is not None:
            total = integer(counted_input + output)
        counts = {"total": total, "input": counted_input, "output": output, "cachedInput": hit, "cacheWrite": write}
        if not any(value is not None for value in counts.values()):
            continue
        seen.add(identity)
        model = cursor_model(extra.get("model"))
        raw_source = row.get("surface") or extra.get("surface") or row.get("clientType") or extra.get("clientType")
        source = {"desktop": "ide", "ide": "ide", "cli": "cli", "cloud_agent": "cloud", "cloud-agent": "cloud"}.get(
            raw_source.casefold() if isinstance(raw_source, str) else None)
        day = (when.replace(hour=0, minute=0, second=0, microsecond=0) - REFERENCE).total_seconds()
        grouped.setdefault((day, model, source), []).append(counts)
    return cursor_bucket_report(grouped, (start - REFERENCE).total_seconds(), (end - REFERENCE).total_seconds())


def cursor_model(value):
    model = value.strip() if isinstance(value, str) else None
    if model:
        for prefix in ("auto-balance:", "auto-intelligence:"):
            model = model.removeprefix(prefix)
        if model and model.casefold() not in {"auto", "default", "unknown"}:
            return model
    return None


def cursor_bucket_report(grouped, start, end):
    buckets = []
    for key in sorted(grouped, key=lambda item: (-item[0], item[1] or "", item[2] or "")):
        day, model, source = key
        events = grouped[key]
        tokens = {}
        for name in events[0]:
            values = [event[name] for event in events]
            if None not in values and sum(values) <= MAX_COUNT:
                tokens[name] = sum(values)
        values = {"day": day, "tokens": tokens, "events": len(events)}
        if model:
            values["model"] = model
        if source:
            values["source"] = source
        buckets.append(values)
    return {"buckets": buckets, "startAt": start, "fetchedAt": end}


def cursor_csv_report(path):
    required = {"date", "model", "input (w/ cache write)", "input (w/o cache write)", "cache read", "output tokens", "total tokens"}
    problem = "No token events were found in a supported Cursor usage CSV."
    grouped = {}
    try:
        with path.open(encoding="utf-8-sig", newline="") as stream:
            rows = csv.DictReader(stream, strict=True)
            if not required.issubset(name.strip().casefold() for name in rows.fieldnames or ()):
                raise ValueError(problem)
            for columns in rows:
                fields = {name.strip().casefold(): value.strip() for name, value in columns.items()
                          if isinstance(name, str) and isinstance(value, str)}
                if fields.get("product", "cursor").casefold() not in {"", "cursor"}:
                    continue
                stamp = timestamp(fields.get("date"))
                cached, write, fresh, output, total = (integer(fields.get(name)) for name in (
                    "cache read", "input (w/ cache write)", "input (w/o cache write)", "output tokens", "total tokens"))
                if not stamp or not total or None in (cached, write, fresh, output) or fresh + write + cached + output != total:
                    continue
                when = dt.datetime.fromisoformat(stamp.replace("Z", "+00:00"))
                day = (when.replace(hour=0, minute=0, second=0, microsecond=0) - REFERENCE).total_seconds()
                source = "cloud" if fields.get("cloud agent id", "").startswith("bc-") else None
                key = day, cursor_model(fields.get("model")), source
                grouped.setdefault(key, []).append({"total": total, "input": fresh + write + cached,
                                                    "output": output, "cachedInput": cached, "cacheWrite": write})
    except (csv.Error, UnicodeError) as error:
        raise ValueError(problem) from error
    if not grouped:
        raise ValueError(problem)
    report = cursor_bucket_report(grouped, min(key[0] for key in grouped),
                                  (dt.datetime.now(dt.timezone.utc) - REFERENCE).total_seconds())
    return {**report, "importedFromCSV": True}


def cursor_usage_credentials(env):
    if env.get("TOKEN_USAGE_PROFILE_AUTHENTICATION") == "apiKey":
        return None, None, CURSOR_API_KEY_MESSAGE
    cookie, message = cursor_cookie(env)
    fingerprint = sha256(b"cursor-account-usage\0" + cookie.encode("utf-8")).hexdigest() if cookie else None
    return cookie, fingerprint, message


def cursor_dashboard(cookie):
    headers = {"Cookie": cookie, "Origin": "https://cursor.com", "Referer": "https://cursor.com/dashboard/usage"}
    end = dt.datetime.now(dt.timezone.utc)
    start = end.replace(hour=0, minute=0, second=0, microsecond=0) - dt.timedelta(days=29)
    query = {"scope": "user", "startTime": start.isoformat(), "endTime": end.isoformat(), "pageSize": "500"}
    items, cursors = [], set()
    deadline = time.monotonic() + 25
    try:
        for _ in range(64):
            if time.monotonic() >= deadline:
                break
            url = "https://cursor.com/api/dashboard/v2/query-billing-items?" + parse.urlencode(query)
            result = get_json(url, headers)
            pagination = obj(result.get("pagination"))
            page, more = result.get("data"), pagination.get("hasMore")
            if not isinstance(page, list) or not isinstance(more, bool):
                break
            items.extend(page)
            if not more:
                return cursor_usage_report(items, start, end), None
            next_page = pagination.get("nextCursor")
            if not isinstance(next_page, str) or not 0 < len(next_page) <= 4096 or next_page in cursors:
                break
            cursors.add(next_page)
            query["cursor"] = next_page
    except error.HTTPError as issue:
        if issue.code in (401, 403):
            return None, CURSOR_AUTH_MESSAGE
        return None, "Cursor dashboard token usage is temporarily unavailable."
    except (OSError, ValueError):
        return None, "Cursor dashboard token usage is temporarily unavailable."
    return None, ("Cursor dashboard returned an incomplete usage history." if items else
                  "Cursor dashboard token usage is temporarily unavailable.")


CLAUDE_GATEWAY_MESSAGE = "Claude Code uses an API key or gateway. Subscription quota requires an Anthropic account sign-in."


def claude(env, store):
    home = Path(env.get("USERPROFILE" if os.name == "nt" else "HOME") or Path.home())
    default = home / ".claude"
    configured = env.get("CLAUDE_CONFIG_DIR", "")
    folder = (home / configured[2:] if configured.startswith(("~/", "~\\")) else home / configured) if configured else default
    fallback = []
    if folder.resolve() == default.resolve():
        snapshot = optional_object(store / "Captures" / "Claude" / "statusline.json")
        now = (dt.datetime.now(dt.timezone.utc) - REFERENCE).total_seconds()
        fallback = [reading for reading in claude_windows(obj(snapshot.get("rate_limits")))
                    if reading.get("resetsAt", 0) > now]
    explicit = secret(env.get("CLAUDE_CODE_OAUTH_TOKEN"))
    oauth = obj(optional_object(folder / ".credentials.json").get("claudeAiOauth"))
    expires = measured_reset(oauth.get("expiresAt"))
    signed = secret(oauth.get("accessToken")) if expires is None or expires > (dt.datetime.now(dt.timezone.utc) - REFERENCE).total_seconds() else None
    token = explicit if explicit and explicit.startswith("sk-ant-oat") else signed
    if token:
        try:
            result = get_json("https://api.anthropic.com/api/oauth/usage", {
                **bearer(token), "anthropic-beta": "oauth-2025-04-20",
            })
            values = claude_windows(result)
            if values:
                return values, oauth.get("subscriptionType"), None
        except (ValueError, OSError):
            if not fallback:
                raise
    settings = obj(optional_object(folder / "settings.json").get("env"))
    route = parse.urlsplit(env.get("ANTHROPIC_BASE_URL", settings.get("ANTHROPIC_BASE_URL", "")))
    gateway = (any(secret(env.get(k, settings.get(k))) for k in ("ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY"))
               or bool(route.netloc and (route.scheme != "https" or route.hostname != "api.anthropic.com" or route.port not in (None, 443))))
    return fallback, None, CLAUDE_GATEWAY_MESSAGE if not fallback and gateway else None


def claude_windows(result):
    names = {"five_hour": "Five-hour limit", "seven_day": "Weekly limit", "seven_day_opus": "Opus · Weekly limit",
             "seven_day_sonnet": "Sonnet · Weekly limit", "seven_day_fable": "Fable · Weekly limit"}
    values = []
    for key, label in names.items():
        row = obj(result.get(key))
        values.append(window(label, first(row, "utilization", "used_percentage"), row.get("resets_at"),
                             300 if key == "five_hour" else 10080))
    return present(values)


def opencode(env):
    root = Path(env.get("XDG_DATA_HOME", Path.home() / ".local" / "share"))
    auth = optional_object(root / "opencode" / "auth.json")
    key = secret(env.get("OPENCODE_GO_API_KEY") or obj(auth.get("opencode-go")).get("key") or env.get("OPENCODE_API_KEY"))
    cookie = cookie_header(env.get("OPENCODE_GO_COOKIE"), "__Host-console_session")
    mode = env.get("TOKEN_USAGE_PLAN_AUTHENTICATION")
    if mode == "account":
        key = None
    if mode == "apiKey":
        cookie = None
    workspace = secret(env.get("OPENCODE_GO_WORKSPACE_ID"))
    origin = "https://opencode.ai"
    result = {}
    if cookie and workspace and re.fullmatch(r"[A-Za-z0-9_.-]+", workspace):
        try:
            result = get_json(origin + "/console/api/go/status",
                              {"Cookie": cookie, "x-org-id": workspace, "Origin": origin, "Referer": origin + "/console/"})
        except (OSError, ValueError):
            if not key:
                raise
    if not result and key:
        try:
            result = get_json(origin + "/inference/go/v1/usage", bearer(key))
        except error.HTTPError:
            result = get_json(origin + "/zen/go/v1/usage", bearer(key))
    access = obj(result.get("access"))
    usage = obj(result.get("usage")) or obj(access.get("meters")) or obj(result.get("meters"))
    values = []
    for modern, legacy, mins in (("rolling", "fiveHour", 300), ("weekly", "week", 10080), ("monthly", "month", 43200)):
        row = obj(first(usage, modern, legacy))
        used = number(row.get("percent"))
        if used is None:
            used = ratio(row.get("usedMicroCents"), row.get("limitMicroCents"))
        values.append(window(PERIODS[mins], used, row.get("resetsAt"), mins))
    return present(values), access.get("plan") or result.get("plan")


def kimi(env):
    mode = env.get("TOKEN_USAGE_PLAN_AUTHENTICATION", "automatic")
    if mode == "automatic" and env.get("TOKEN_USAGE_PROFILE_AUTHENTICATION") == "apiKey":
        return [], None, "Kimi Open Platform is billed separately. Select Kimi Code API key in subscription settings to check membership quota."
    default_base = "https://api.kimi.com/coding/v1"
    allowed_bases = (default_base, "https://api.kimi.ai/coding/v1")
    override = env.get("KIMI_CODE_BASE_URL")
    api_base = (override or default_base).strip().rstrip("/")
    key = None
    if mode != "account" and api_base in allowed_bases:
        key = next((value for name in ("KIMI_CODE_API_KEY", "KIMI_API_KEY")
                    if (value := secret(env.get(name))) and value.startswith("sk-kimi-")), None)
    if mode != "apiKey":
        account = kimi_account_credential(env, override, allowed_bases)
        if account:
            try:
                reading = parse_kimi(get_json(account[0] + "/usages", bearer(account[1])))
                if reading[0] or not key:
                    return reading
            except (OSError, ValueError):
                if not key:
                    raise
    if key:
        return parse_kimi(get_json(api_base + "/usages", bearer(key)))
    if mode == "apiKey":
        return [], None, "Kimi Code quota requires a Kimi Code Console API key. Open Platform keys are billed separately."
    return [], None, "Kimi Code account quota requires a current run of kimi login. View shared credits in Kimi Membership."


def kimi_account_credential(env, override, allowed_bases):
    default_base = allowed_bases[0]
    allowed_auth = ("https://auth.kimi.com", "https://auth.kimi.ai")
    for folder, variable in ((".kimi-code", "KIMI_CODE_HOME"), (".kimi", "KIMI_SHARE_DIR")):
        if folder == ".kimi" and variable not in env:
            variable = "KIMI_HOME"
        root = (Path(env[variable]).expanduser() if env.get(variable) else Path.home() / folder)
        config = read_kimi_config(root / "config.toml")
        base = (override or config.get("base_url") or default_base).strip().rstrip("/")
        oauth_host = (env.get("KIMI_CODE_OAUTH_HOST") or env.get("KIMI_OAUTH_HOST") or
                      (config.get("oauth_host") if override is None else None) or allowed_auth[0]).strip().rstrip("/")
        if base not in allowed_bases or oauth_host not in allowed_auth:
            continue
        slot = "kimi-code"
        if base != default_base or oauth_host != allowed_auth[0]:
            scope = json.dumps({"oauthHost": oauth_host, "baseUrl": base}, separators=(",", ":"))
            slot = "kimi-code-env-" + sha256(scope.encode()).hexdigest()[:16]
        token = optional_object(root / "credentials" / (slot + ".json"))
        expiry = measured_reset(token.get("expires_at"))
        key = secret(token.get("access_token"))
        if key and expiry is not None and expiry > (dt.datetime.now(dt.timezone.utc) - REFERENCE).total_seconds() + 5:
            return base, key
    return None


def read_kimi_config(file):
    values = {}
    section = ""
    try:
        if file.stat().st_size > 1_000_000:
            return values
        for line in file.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if line.startswith("["):
                section = line.split("]", 1)[0].replace("'", '"')
                continue
            field = {'[providers."managed:kimi-code"': "base_url",
                     '[providers."managed:kimi-code".oauth': "oauth_host"}.get(section)
            if field:
                match = re.match(rf'^{field}\s*=\s*([\'\"])(.*?)\1', line)
                if match:
                    values[field] = match[2]
    except (OSError, UnicodeError):
        pass
    return values


def parse_kimi(result):
    data = obj(result.get("data")) or result
    quota = obj(data.get("quota")) or data
    usage = obj(quota.get("usages")) or obj(data.get("usages"))
    readings = []

    def totals(name, detail, minutes):
        limit, used = number(detail.get("limit")), number(detail.get("used"))
        remaining = number(detail.get("remaining"))
        if limit is None or limit <= 0:
            return None
        if used is None and remaining is not None:
            used = limit - remaining
        if remaining is None and used is not None:
            remaining = max(0, limit - used)
        unit = quota_unit(first(detail, "limitUnit", "usageUnit", "unit"))
        counts = unit is not None or limit > 100
        return window(name, ratio(used, limit), first(detail, "resetTime", "resetAt"), minutes,
                      remaining_amount=remaining if counts else None, limit_amount=limit, unit=unit)

    for row in quota.get("limits") or data.get("limits") or []:
        duration = obj(row.get("window"))
        unit = str(duration.get("timeUnit", "")).upper().removeprefix("TIME_UNIT_")
        minutes = (integer(duration.get("duration")) or 0) * {"MINUTE": 1, "HOUR": 60, "DAY": 1440, "WEEK": 10080}.get(unit, 0)
        if not 0 < minutes <= 43200:
            continue
        detail = obj(row.get("detail"))
        name = PERIODS.get(minutes, f"{minutes}-minute limit")
        readings.extend(present([totals(name, detail, minutes)]))
    if not any(row["name"] == "Weekly limit" for row in readings):
        aggregate = obj(quota.get("usage")) or obj(data.get("usage"))
        readings.extend(present([totals("Weekly limit", aggregate, 10080)]))
    for aliases, minutes, name in ((("limit5h", "limit_5h"), 300, "Five-hour limit"),
                                    (("limit7d", "limit_7d"), 10080, "Weekly limit"),
                                    (("monthTotal", "limit_month_total"), 43200, "Monthly membership credits")):
        if any(row["name"] == name for row in readings):
            continue
        row = obj(first(usage, *aliases))
        used = number(first(row, "usedRatio", "used_ratio"))
        if used is not None:
            readings.extend(present([window(name, used * 100, first(row, "resetAt", "reset_time", "resetTime"), minutes)]))
    if not readings:
        message = "Kimi Code returned no membership quota. Open Kimi Membership to view available credits."
    elif not any(row["name"] == "Monthly membership credits" for row in readings):
        message = "Kimi Code did not return shared monthly credits. View them in Kimi Membership."
    else:
        message = None
    return readings, quota.get("planName") or data.get("planName") or ("Kimi Membership" if readings else None), message


def zcode(env):
    mode = env.get("TOKEN_USAGE_PLAN_AUTHENTICATION")
    region = env.get("ZAI_CODING_PLAN_REGION")
    key, host = None, "open.bigmodel.cn" if region == "cn" else "api.z.ai"
    if mode != "account":
        key = secret(env.get("ZAI_CODING_PLAN_API_KEY") or env.get("ZAI_API_KEY"))
        if not key:
            key = secret(env.get("BIGMODEL_API_KEY"))
            if key:
                host = "open.bigmodel.cn"
    if not key and mode != "apiKey":
        root = Path(env["ZCODE_HOME"]).expanduser() if env.get("ZCODE_HOME") else Path.home() / ".zcode"
        config = optional_object(root / "cli" / "config.json")
        model = config.get("model")
        if isinstance(model, list) and model:
            model = model[0]
        if isinstance(model, str):
            options = obj(obj(obj(config.get("provider")).get(model.split("/", 1)[0])).get("options"))
            endpoint = parse.urlsplit(options.get("baseURL", ""))
            if (endpoint.scheme == "https" and endpoint.hostname in ("api.z.ai", "open.bigmodel.cn", "dev.bigmodel.cn")
                    and endpoint.port in (None, 443) and endpoint.username is None and endpoint.password is None
                    and (region is None or (region == "cn") == (endpoint.hostname != "api.z.ai"))):
                key = secret(options.get("apiKey"))
                host = endpoint.hostname
    if not key:
        return [], None
    result = obj(get_json(f"https://{host}/api/monitor/usage/quota/limit", {"Authorization": key}).get("data"))
    values = []
    for row in result.get("limits", []):
        if row.get("type") not in ("TOKENS_LIMIT", "TIME_LIMIT"):
            continue
        count, unit = row.get("number"), row.get("unit")
        multiplier = {1: 1440, 3: 60, 5: 1, 6: 10080}.get(unit)
        minutes = count * multiplier if type(count) is int and multiplier else None
        name = PERIODS.get(minutes, "Token limit")
        if row.get("type") == "TIME_LIMIT":
            if unit == 5 and count == 1:
                minutes = 43200
            name = "MCP · " + (PERIODS.get(minutes, "Usage limit"))
        limit, current, remaining = map(number, (row.get("usage"), row.get("currentValue"), row.get("remaining")))
        if current is None and remaining is not None and limit is not None:
            current = limit - remaining
        if remaining is None and current is not None and limit is not None:
            remaining = max(0, limit - current)
        used = ratio(current, limit)
        if used is None:
            used = row.get("percentage")
        unit_name = quota_unit(first(row, "usageUnit", "metricUnit", "unitName"))
        values.append(window(name, used, row.get("nextResetTime"), minutes, remaining, limit, unit_name))
    return present(values), first(result, "planName", "plan")


def minimax(env):
    cn = env.get("MINIMAX_REGION", "").lower() == "cn"
    key_host = "www.minimaxi.com" if cn else "www.minimax.io"
    console = "platform.minimaxi.com" if cn else "platform.minimax.io"
    key, cookie = secret(env.get("MINIMAX_API_KEY")), cookie_header(env.get("MINIMAX_COOKIE"), "_token")
    mode = env.get("TOKEN_USAGE_PLAN_AUTHENTICATION")
    if mode == "account":
        key = None
    if mode == "apiKey":
        cookie = None
    result = {}
    if key:
        try:
            result = get_json(f"https://{key_host}/v1/token_plan/remains", {**bearer(key), "Content-Type": "application/json"})
        except (OSError, ValueError):
            if not cookie:
                raise
    if not result and cookie:
        group = secret(env.get("MINIMAX_GROUP_ID") or cookie_value(cookie, "minimax_group_id_v2"))
        headers = {"Cookie": cookie, "Referer": f"https://{console}/console/usage"}
        if group:
            headers["X-Group-Id"] = group
        host = key_host if cn else console
        result = get_json(f"https://{host}/v1/api/openplatform/coding_plan/remains", headers)
    data = obj(result.get("data")) or result
    models = data.get("model_remains") or []
    selection = env.get("MINIMAX_MODEL", "general").casefold()
    row = next((model for model in models if str(model.get("model_name", "")).casefold() == selection), None)
    if row is None and len(models) == 1 and not env.get("MINIMAX_MODEL"):
        row = models[0]
    if row is None:
        return [], None
    values = []
    for interval, minutes, reset in (("interval", 300, "end_time"), ("weekly", 10080, "weekly_end_time")):
        if integer(row.get(f"current_{interval}_status")) == 3:
            continue
        measured = number(first(row, f"current_{interval}_remaining_count", f"current_{interval}_usage_count"))
        limit = number(row.get(f"current_{interval}_total_count"))
        remaining = number(row.get(f"current_{interval}_remaining_percent"))
        if remaining is None or not 0 <= remaining <= 100:
            remaining = ratio(measured, limit) if measured is not None and limit is not None and 0 <= measured <= limit else None
        end = row.get(reset)
        if interval == "weekly" and end is None:
            ms = number(row.get("weekly_remains_time"))
            if ms is not None and ms >= 0:
                end = dt.datetime.now(dt.timezone.utc).timestamp() + ms / 1000
        values.append(window(PERIODS[minutes], 100 - remaining if remaining is not None else None, end, minutes,
                             measured, limit, "requests"))
    return present(values), data.get("plan_name") or row.get("plan_name")


def grok(executable, environment):
    if not executable:
        return [], None
    result = obj(json.loads(command(executable, ("usage", "--json"), environment)))
    value = obj(result.get("config")) or result
    period = obj(value.get("currentPeriod"))
    name = "Weekly limit" if period.get("type") == "USAGE_PERIOD_TYPE_WEEKLY" else "Credit limit"
    percent = number(value.get("creditUsagePercent"))
    if percent is None:
        percent = ratio(obj(value.get("used")).get("val"), obj(value.get("monthlyLimit")).get("val"))
    return present([window(name, percent, period.get("end") or value.get("billingPeriodEnd"))]), value.get("planName")


_NATIVE_PLAN_ENV = {
    "cursor": ("CURSOR_USAGE_COOKIE",),
    "claude": ("CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CONFIG_DIR", "TOKEN_USAGE_DATA_DIR", "ANTHROPIC_BASE_URL",
               "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"),
    "kimi": ("KIMI_CODE_BASE_URL", "KIMI_CODE_API_KEY", "KIMI_API_KEY", "KIMI_CODE_HOME", "KIMI_SHARE_DIR",
             "KIMI_HOME", "KIMI_CODE_OAUTH_HOST", "KIMI_OAUTH_HOST"),
    "zcode": ("ZAI_CODING_PLAN_REGION", "ZAI_CODING_PLAN_API_KEY", "ZAI_API_KEY", "BIGMODEL_API_KEY", "ZCODE_HOME"),
    "opencode": ("XDG_DATA_HOME", "OPENCODE_AUTH_CONTENT", "OPENCODE_GO_API_KEY", "OPENCODE_API_KEY",
                 "OPENCODE_GO_COOKIE", "OPENCODE_GO_WORKSPACE_ID"),
    "minimax": ("MINIMAX_REGION", "MINIMAX_MODEL", "MINIMAX_API_KEY", "MINIMAX_COOKIE", "MINIMAX_GROUP_ID"),
}


def native_plan(binary, provider, env):
    platform_keys = ("SystemRoot", "WINDIR", "TEMP", "TMPDIR", "TMP", "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY",
                     "http_proxy", "https_proxy", "no_proxy")
    child_env = {key: os.environ[key] for key in platform_keys if key in os.environ}
    for key in (*_NATIVE_PLAN_ENV[provider], "TOKEN_USAGE_PLAN_AUTHENTICATION", "TOKEN_USAGE_PROFILE_AUTHENTICATION"):
        if key in env:
            child_env[key] = env[key]
    home = env.get("USERPROFILE" if os.name == "nt" else "HOME") or str(Path.home())
    completed = subprocess.run([binary, "__plan-quota", provider, "fetch", home], env=child_env, stdin=subprocess.DEVNULL,
                               capture_output=True, timeout=40, check=True)
    result = json.loads(completed.stdout)
    return result["windows"], result.get("planName"), result.get("message")


def probe(provider, title, store, env=None, *, cursor_credentials=None):
    env = os.environ if env is None else env
    executable = find_executable(provider, env)
    lookup = {
        "codex": lambda: codex(executable, env),
        "cursor": lambda: cursor(env), "opencode": lambda: opencode(env),
        "zcode": lambda: zcode(env), "minimax": lambda: minimax(env),
        "grok": lambda: grok(executable, env), "devin": lambda: ([], None),
    }
    message = None
    identity = None
    try:
        method = env.get("TOKEN_USAGE_PROFILE_AUTHENTICATION")
        if (method == "apiKey" and provider in ("codex", "claude", "grok", "cursor")
                or provider == "antigravity" and method in ("geminiKey", "gcloud")):
            windows, plan = [], None
            message = "Account subscription quota is unavailable for this API or cloud credential."
        elif provider in ("grok", "antigravity") and (binary := rust_executable()) is not None:
            windows, plan = [], None
            if executable:
                allowed = {"HOME", "PATH", "CFFIXED_USER_HOME", "USERPROFILE", "SystemRoot", "WINDIR", "APPDATA",
                           "LOCALAPPDATA", "TMPDIR", "TMP", "TEMP", "XDG_CONFIG_HOME", "XDG_DATA_HOME",
                           "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "no_proxy"}
                allowed.update(("GROK_HOME", "XAI_API_KEY") if provider == "grok" else
                               ("ANTIGRAVITY_CLI_DIR", "AGY_ACCOUNT", "AGY_ADC_AUTH", "GOOGLE_APPLICATION_CREDENTIALS",
                                "GOOGLE_GENAI_USE_VERTEXAI", "GEMINI_API_KEY", "GOOGLE_API_KEY"))
                process_env = {key: env[key] for key in allowed if key in env}
                cli = subprocess.run([binary, "__plan-quota", provider, "cli", executable], env=process_env,
                                     stdin=subprocess.DEVNULL, capture_output=True, check=True, timeout=40)
                reading = json.loads(cli.stdout)
                windows, plan, identity = reading["windows"], reading.get("planName"), reading.get("hostIdentityKey")
        elif provider in _NATIVE_PLAN_ENV and (binary := rust_executable()) is not None:
            if provider == "cursor":
                cookie, _, message = cursor_credentials or cursor_usage_credentials(env)
                windows, plan = [], None
                if cookie:
                    windows, plan, message = native_plan(binary, provider, {**env, "CURSOR_USAGE_COOKIE": cookie})
            elif provider == "claude":
                windows, plan, message = native_plan(binary, provider, {**env, "TOKEN_USAGE_DATA_DIR": str(store)})
            else:
                windows, plan, message = native_plan(binary, provider, env)
        elif provider == "kimi":
            windows, plan, message = kimi(env)
        elif provider == "claude":
            windows, plan, message = claude(env, store)
        elif provider == "antigravity":
            windows, identity = antigravity(executable, env)
            plan = None
        elif provider == "cursor":
            cookie, _, message = cursor_credentials or cursor_usage_credentials(env)
            windows, plan = cursor(env, cookie) if cookie else ([], None)
        else:
            windows, plan = lookup[provider]()
    except (OSError, ValueError, TypeError, subprocess.SubprocessError):
        windows, plan = [], None
        message = "The provider did not return account quota. Check your sign-in or API key."
    result = {"provider": provider, "executablePath": executable, "windows": windows,
              "checkedAt": (dt.datetime.now(dt.timezone.utc) - REFERENCE).total_seconds()}
    if isinstance(plan, str) and plan:
        result["planName"] = plan
    if identity:
        result["hostIdentityKey"] = identity
    if message:
        result["message"] = message
    elif not windows:
        result["message"] = f"{title} did not expose quota for this sign-in on this platform."
    return result


PRICE_SOURCES = [
    {"id": "openai", "name": "OpenAI", "url": "https://developers.openai.com/api/docs/pricing"},
    {"id": "anthropic", "name": "Anthropic", "url": "https://platform.claude.com/docs/en/about-claude/pricing.md"},
    {"id": "xai", "name": "xAI", "url": "https://docs.x.ai/developers/pricing"},
    {"id": "google", "name": "Google Gemini", "url": "https://aistudio.google.com/docs/pricing.md"},
    {"id": "cursor", "name": "Grok Build", "url": "https://docs.grok.com/build/agents-window/models-and-pricing"},
    {"id": "zai", "name": "GLM · Z.ai", "url": "https://docs.z.ai/guides/overview/pricing"},
    {"id": "minimax", "name": "MiniMax", "url": "https://platform.minimax.io/docs/pricing/overview.md"},
    {"id": "moonshot", "name": "Kimi · Moonshot AI", "url": "https://platform.kimi.ai/docs/pricing/chat"},
    {"id": "deepseek", "name": "DeepSeek", "url": "https://api-docs.deepseek.com/quick_start/pricing/"},
    {"id": "mimo", "name": "Xiaomi MiMo", "url": "https://mimo.mi.com/docs/en-US/price/pay-as-you-go"},
    {"id": "muse", "name": "Muse · Meta", "url": "https://dev.meta.ai/docs/pricing-rate-limits"},
]


def pricing_sources(catalog):
    cached = {entry["id"]: entry for entry in catalog.get("sources", []) if "id" in entry}
    return [{**cached.get(source["id"], {}), **source} for source in PRICE_SOURCES]


class PriceTables(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.tables = []
        self.table = self.row = self.cell = None

    def handle_starttag(self, tag, attrs):
        if tag == "table":
            self.table = []
        elif tag == "tr" and self.table is not None:
            self.row = []
        elif tag in ("td", "th") and self.row is not None:
            self.cell = []

    def handle_endtag(self, tag):
        if tag in ("td", "th") and self.cell is not None:
            self.row.append(" ".join(self.cell))
            self.cell = None
        elif tag == "tr" and self.row is not None:
            self.table.append(self.row)
            self.row = None
        elif tag == "table" and self.table is not None:
            self.tables.append(self.table)
            self.table = None

    def handle_data(self, data):
        if self.cell is not None:
            self.cell.append(data.strip())


def model_id(value):
    clean = re.sub(r"\([^)]*(deprecated|retired|limited availability)[^)]*\).*$", "", value.lower().strip(" *`"))
    key = re.sub(r"[^a-z0-9.-]+", "-", clean).strip("-")
    return key.replace(".", "-") if key.startswith("claude-") else key


def markdown_tables(text):
    tables, table = [], []
    for line in text.splitlines():
        if line.lstrip().startswith("|"):
            columns = [field.strip() for field in line.strip().strip("|").split("|")]
            if not all(re.fullmatch(r"\s*:?-+:?\s*", key) for key in columns):
                table.append(columns)
        elif table:
            tables.append(table)
            table = []
    if table:
        tables.append(table)
    return tables


def specialized_rates(text, vendor, tables):
    """Read the vendor's standard text rates when the page uses tiers or hydrated tables."""
    def money(value):
        if type(value) in (int, float) and value >= 0:
            return [value]
        if not isinstance(value, str):
            return []
        if value.strip().casefold() == "free":
            return [0]
        return [float(number) for number in re.findall(r"\$\s*(\d+(?:\.\d+)?)", value)]

    rates = {}

    def add(name, inp, out, read=None, write=None, long=None, minimum=0):
        if not name or inp is None or out is None:
            return
        name = model_id(name)
        record = dict(vendor=vendor, model=name, input=inp, output=out, minimumInput=minimum)
        for field, value in (("cacheRead", read), ("cacheWrite", write), ("longCacheWrite", long)):
            if value is not None:
                record[field] = value
        rates.setdefault((name, minimum), record)

    def first_price(value):
        return next(iter(money(value)), None)

    if vendor == "anthropic":
        for table in markdown_tables(text):
            for row in table:
                if len(row) == 6 and row[0].startswith("Claude "):
                    name = row[0].split(" (", 1)[0]
                    match = re.search(r"for prompts over ([0-9,]+) tokens", row[0])
                    minimum = int(match[1].replace(",", "")) + 1 if match else 0
                    add(name, first_price(row[1]), first_price(row[5]), first_price(row[4]),
                        first_price(row[2]), first_price(row[3]), minimum)
    elif vendor == "moonshot":
        for name, cells in re.findall(r"\x60(kimi-[a-z0-9.\-]+)\x60\}?\)?,((?:\x60\$[0-9.]+\s*/\s*MTok\x60,?){3,5})", text):
            add(name, *money(cells))
    elif vendor == "xai":
        for table in tables:
            if not table or not any(cell in ("Short context", "Context") for cell in table[0]):
                continue
            for row in table:
                if len(row) < 5 or not row[0].startswith("grok-"):
                    continue
                name = row[0].split()[0]
                add(name, first_price(row[2]), first_price(row[4]), first_price(row[3]))
                boundary = re.search(r"(\d+)\s*k\s+tokens", row[0], re.I)
                if len(row) >= 8 and boundary:
                    add(name, first_price(row[5]), first_price(row[7]), first_price(row[6]),
                        minimum=int(boundary[1]) * 1000)
    elif vendor == "minimax":
        section = re.search(r"^## LLM\s*$(.*?)(?=^## |\Z)", text, re.M | re.S)
        if section:
            for line in section[1].split("[tab] Priority", 1)[0].splitlines():
                row = line.strip("> |").split("|")
                label = re.match(r"\s*\*\*(MiniMax-[\w.\-]+)\*\*", row[0])
                if len(row) != 4 or not label:
                    continue
                boundary = re.search(r">\s*(\d+)k\s+input", row[0], re.I)
                if ">" in row[0] and not boundary:
                    continue
                amounts = [money(cell) for cell in row[1:]]
                if all(amounts):
                    add(label[1], *(amount[-1] for amount in amounts),
                        minimum=(int(boundary[1]) * 1000 + 1) if boundary else 0)
    elif vendor == "openai":
        # The official Markdown lists the Standard long-context rates alongside the short rates.
        standard = re.search(r"^### Standard pricing data[ \t]*$\n(.*?)(?=^### |\Z)", text, re.M | re.S)
        boundary = re.search(r"Long context:\s*(>=|≥|>)\s*(\d+)K\s+input tokens", text, re.I)
        if standard and boundary:
            minimum = int(boundary[2]) * 1000 + (boundary[1] == ">")
            fields = ["input", "output", "cached input", "30m write", "12h write"]
            base_headings = ["model", *fields[:3]]
            tiered_headings = ["model", *(f"{context} context {field}"
                                          for context in ("short", "long") for field in fields)]
            for header, *rows in markdown_tables(standard[1]):
                headings = [cell.lower() for cell in header]
                if headings not in (base_headings, tiered_headings):
                    continue
                for row in rows:
                    if len(row) != len(headings) or not row[0]:
                        continue
                    name = row[0].split()[0]
                    add(name, *(first_price(cell) for cell in row[1:6]))
                    if headings == tiered_headings:
                        add(name, *(first_price(cell) for cell in row[6:]), minimum=minimum)
            if rates:
                specialized = re.search(r"^Specialized models[ \t]*$\n(.*)", text, re.M | re.S)
                grouped_tables = markdown_tables(specialized[1]) if specialized else []
                headings = ["category", "model", *fields]
                table = next((table for table in grouped_tables if [cell.lower() for cell in table[0]] == headings), [])
                for row in table[1:]:
                    if len(row) == len(headings) and row[1]:
                        threshold = minimum if row[1].endswith(" (long context)") else 0
                        add(row[1].split()[0], *(first_price(cell) for cell in row[2:]), minimum=threshold)
                return list(rates.values())

        def astro(value):
            if not isinstance(value, list) or len(value) != 2 or type(value[0]) is not int:
                return value
            tag, data = value
            if tag == 1 and isinstance(data, list):
                return [astro(item) for item in data]
            if tag == 0 and isinstance(data, dict):
                return {key: astro(item) for key, item in data.items()}
            return data

        def openai_rows(rows, cache_write_table):
            for row in rows:
                if not isinstance(row, list) or len(row) < 4:
                    continue
                label = row[0].get("label") if isinstance(row[0], dict) else row[0]
                if not isinstance(label, str) or not label.strip():
                    continue
                boundary = re.search(r"\(\s*(?:≥|>=)\s*(\d+)K", label, re.I)
                output, cache = (2, 3) if cache_write_table else (len(row) - 1, 2)
                add(label.split()[0], first_price(row[1]), first_price(row[output]), first_price(row[cache]),
                    first_price(row[4 if cache_write_table else 3]) if len(row) >= 5 else None,
                    first_price(row[5]) if cache_write_table and len(row) >= 6 else None,
                    minimum=int(boundary[1]) * 1000 if boundary else 0)

        for attr in re.findall(r'\sprops="([^"]+)"', text):
            if "collapsedLatestRowCount" not in attr and "longContextPrices" not in attr:
                continue
            try:
                props = {key: astro(value) for key, value in json.loads(unescape(attr)).items()}
            except (ValueError, AttributeError):
                continue
            if props.get("tier") == "standard":
                openai_rows(props.get("rows", []), False)
            elif "30m write" in props.get("headings", []):
                for group in props.get("groups", []):
                    if isinstance(group, dict):
                        openai_rows(group.get("rows", []), True)
        if not rates and tables and tables[0] and "output" in " ".join(tables[0][0]).lower():
            openai_rows(tables[0][1:], "output" in tables[0][0][2].lower() if len(tables[0][0]) >= 4 else False)
    elif vendor == "google":
        now = dt.datetime.now(dt.timezone.utc)
        def effective(cell):
            amounts = money(cell)
            if not amounts or re.match(r"\s*\$[0-9.]+\s+(?:per|/)\s+(image|video|audio|second|minute)\b", cell):
                return None
            start = re.search(r"starting ([A-Z][a-z]+ \d{1,2}, 20\d{2})", cell)
            if start and len(amounts) > 1:
                date = dt.datetime.strptime(start[1], "%B %d, %Y")
                # Pacific midnight, including hosts without an IANA time zone database.
                spring = dt.datetime(date.year, 3, 8)
                spring += dt.timedelta(days=(6 - spring.weekday()) % 7)
                fall = dt.datetime(date.year, 11, 1)
                fall += dt.timedelta(days=(6 - fall.weekday()) % 7)
                utc = date.replace(tzinfo=dt.timezone.utc) + dt.timedelta(hours=7 if spring < date <= fall else 8)
                return amounts[1] if now >= utc else amounts[0]
            return amounts[0]
        for section in unescape(text).split("\n## "):
            name = re.search(r'id="((?:gemini|gemma)-[^"]+)"', section.partition("\n")[0])
            standard = re.search(r'{%\s*tab title="Standard"\s*%}(.*?){%\s*/tab\s*%}', section, re.S)
            table = re.search(r"{%\s*table\s*%}(.*?){%\s*/table\s*%}", standard[1] if standard else section, re.S)
            if not name or not table or "per 1M tokens in USD" not in table[1]:
                continue
            cells = {}
            for row in re.split(r"\n[ \t]*---", table[1]):
                fields = re.split(r"(?m)^[ \t]*\* ", row)[1:]
                if len(fields) >= 3:
                    cells[fields[0].strip().lower()] = fields[-1].strip()
            raw = [next((v for k, v in cells.items() if k.startswith(key)), "")
                   for key in ("input price", "output price", "context caching price")]
            add(name[1], *(effective(cell) for cell in raw))
            if all("> 200k" in cell and len(money(cell)) >= 2 for cell in raw[:2]):
                read = money(raw[2])[1] if "> 200k" in raw[2] and len(money(raw[2])) >= 2 else effective(raw[2])
                add(name[1], money(raw[0])[1], money(raw[1])[1], read, minimum=200001)
    return list(rates.values())


def extra_token_rates(page, vendor, tables):
    def rate(name, read, inp, out, minimum=0, write=None):
        return {"vendor": vendor, "model": model_id(name), "input": inp, "output": out, "minimumInput": minimum,
                **({"cacheRead": read} if read is not None else {}),
                **({"cacheWrite": write} if write is not None else {})}

    def usd(value):
        match = re.search(r"\$([0-9]+(?:\.[0-9]+)?)", value)
        return float(match[1]) if match else 0.0 if value.casefold() == "free" else None

    if vendor == "zai":
        markdown = (line.strip("> ").strip("|").split("|") for line in page.splitlines()
                    if line.strip("> ").startswith("|"))
        for row in [*(row for table in tables for row in table), *markdown]:
            if len(row) != 5:
                continue
            name, input_value, cached, _, output_value = (cell.strip() for cell in row)
            inp, read, out = map(usd, (input_value, cached, output_value))
            if name.upper().startswith("GLM-") and inp is not None and out is not None:
                yield rate(name, inp if cached in ("-", "\\") else read, inp, out)
    elif vendor == "deepseek":
        rows = next((table for table in tables if table and table[0][0].upper() == "MODEL"), None)
        if rows is None:
            return
        names = [cell.split()[0] for cell in rows[0][1:]]
        versions = next((row[1:] for row in rows if row[0].upper() == "MODEL VERSION"), [])
        if not names:
            return
        def prices(marker):
            index = len(names) + 1
            table = [[usd(cell) for cell in row[-len(names):]] for row in rows
                     if len(row) >= index and row[-index].upper() == marker]
            return table if len(table) == 3 and all(None not in tier for tier in table) else []
        peak, off_peak = prices("PEAK"), prices("OFF-PEAK")
        if not peak:
            return
        note = re.search(r"peak hours are\s+([^<.]+?)\s+UTC,\s*Monday through Friday", re.sub(r"<[^>]+>", " ", page), re.I)
        windows = []
        if note:
            for first_hour, first_minute, last_hour, last_minute in re.findall(r"(\d{2}):(\d{2})\s*[-–—]\s*(\d{2}):(\d{2})", note[1]):
                start, end = int(first_hour) * 60 + int(first_minute), int(last_hour) * 60 + int(last_minute)
                if 0 <= start < end <= 1440 and int(first_minute) < 60 and int(last_minute) < 60:
                    windows.append({"start": start, "end": end})
        for index, name in enumerate(names):
            aliases = [name, *versions[index:index + 1]]
            if name == "deepseek-flash" and "deepseek-v4-flash-vision-exp" in page:
                aliases += ["deepseek-v4-flash", "deepseek-v4-flash-vision-exp"]
            for model in aliases:
                if model.lower().startswith("deepseek-"):
                    entry = rate(model, *(tier[index] for tier in peak))
                    if off_peak and windows:
                        read, inp, out = (tier[index] for tier in off_peak)
                        entry["offPeak"] = {"input": inp, "output": out, "cacheRead": read, "peakUTC": windows}
                    yield entry
    elif vendor == "mimo":
        for table in tables:
            realtime = False
            for row in table:
                if len(row) == 5:
                    realtime = "real-time" in row[0].lower()
                if realtime and len(row) >= 4:
                    read, inp, out = map(usd, row[-3:])
                    if None not in (read, inp, out):
                        for name in re.findall(r"\bmimo-v[0-9][a-z0-9.\-]+", row[-4], re.I):
                            yield rate(name, read, inp, out, write=0)
    elif vendor == "muse":
        for names_text, table in re.findall(r"<h3\b[^>]*>.*?</h3>(.*?)(<table\b[^>]*>.*?</table>)", page, re.I | re.S):
            names = re.findall(r"\bmuse-(?:wonder|spark|ember)-[0-9.]+(?:-contributor)?", re.sub(r"<[^>]+>", " ", names_text))
            parsed = PriceTables()
            parsed.feed(table)
            rows = parsed.tables[0] if parsed.tables else []
            if len(rows) != 4 or any(len(row) != 3 for row in rows) or [row[0] for row in rows[1:]] != ["Cached input", "Input", "Output"]:
                continue
            threshold = re.search(r"over\s+([0-9]+)K input tokens", rows[0][2], re.I)
            for raw in names:
                name = raw.rstrip(".")
                for column in (1, 2) if threshold else (1 if name.endswith("-contributor") else 2,):
                    read, inp, out = (usd(row[column]) for row in rows[1:])
                    if inp is not None and out is not None:
                        yield rate(name, read, inp, out, int(threshold[1]) * 1000 + 1 if column == 2 and threshold else 0)


def parse_price_tables(text, vendor):
    binary = rust_executable()
    if binary:
        result = subprocess.run([binary, "__parse-prices", vendor], input=text.encode("utf-8"),
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=60)
        if result.returncode == 0:
            rates = json.loads(result.stdout)
            if isinstance(rates, list):
                return rates
    html = PriceTables()
    html.feed(text)
    if vendor in ("deepseek", "zai", "mimo", "muse"):
        rates = {}
        for price in extra_token_rates(text, vendor, html.tables):
            rates.setdefault((price["model"], price["minimumInput"]), price)
        return list(rates.values())
    if vendor in ("openai", "anthropic", "xai", "google", "moonshot", "minimax"):
        standard = specialized_rates(text, vendor, html.tables)
        if standard or vendor == "minimax" or (vendor == "openai" and not html.tables):
            return standard
    rates = {}
    for table in [*html.tables, *markdown_tables(text)]:
        if not table:
            continue
        header = [cell.lower() for cell in table[0]]
        model = next((index for index, item in enumerate(header) if "model" in item or item == "name"), None)
        inp = next((index for index, item in enumerate(header) if re.search(r"(^|\s)input", item) and "cach" not in item), None)
        output = next((index for index, item in enumerate(header) if "output" in item), None)
        if None in (model, inp, output):
            continue
        cached = next((index for index, item in enumerate(header)
                       if "cach" in item and ("read" in item or "hit" in item or "cached input" in item)), None)
        write = next((index for index, item in enumerate(header) if "cach" in item and "write" in item), None)
        for values in table[1:]:
            if len(values) <= max(model, inp, output):
                continue
            name = model_id(values[model])
            if not re.search(r"[a-z]", name) or name in ("name", "model", "total"):
                continue

            def monetary(column):
                if column is not None and column < len(values):
                    match = re.fullmatch(r"\s*\$?\s*([0-9]+(?:\.[0-9]+)?)\s*(?:per (?:1m|mtok|[Mm]illion)(?: tokens)?)?\s*",
                                         values[column].replace("**", ""), flags=re.I)
                    if match:
                        return float(match.group(1))
                    if values[column].strip().casefold() == "free":
                        return 0.0
                return None

            base_in, base_out = monetary(inp), monetary(output)
            if base_in is None or base_out is None:
                continue
            data = {"vendor": vendor, "model": name, "input": base_in, "output": base_out, "minimumInput": 0}
            for field, column in (("cacheRead", cached), ("cacheWrite", write)):
                value = monetary(column)
                if value is not None:
                    data[field] = value
            rates[name] = data
    return list(rates.values())


def refresh_prices(store, reference):
    binary = rust_executable()
    if binary:
        result = subprocess.run([binary, "__refresh-prices"], env={**os.environ, "TOKEN_USAGE_DATA_DIR": str(store.root)},
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True, timeout=110)
        return json.loads(result.stdout)
    now = (dt.datetime.now(dt.timezone.utc) - reference).total_seconds()

    def fetch(source):
        result = dict(source)
        url = source["url"]
        urls = (url + ".md", url) if source["id"] in ("openai", "zai") else (url,)
        for url in urls:
            try:
                accept = "text/markdown" if source["id"] == "mimo" else "text/html,*/*;q=0.8"
                req = request.Request(url, headers={"User-Agent": "Mozilla/5.0", "Accept": accept,
                                                    "Accept-Language": "en-US,en;q=0.9"})
                with request.urlopen(req, timeout=14) as response:
                    if not response.url.startswith("https://"):
                        raise ValueError("Untrusted scheme")
                    text = response.read(6_000_000).decode("utf-8", errors="replace")
                rates = parse_price_tables(text, source["id"])
                if rates:
                    return {**source, "rates": rates, "fetchedAt": now}
                result["message"] = "The official page did not expose recognized model rate tables."
            except (OSError, ValueError):
                result["message"] = "Could not retrieve the official pricing page."
        return result

    with ThreadPoolExecutor(max_workers=len(PRICE_SOURCES)) as pool:
        entries = list(pool.map(fetch, PRICE_SOURCES))

    def edit(data):
        merged = {source["id"]: source for source in data.get("sources", [])}
        for entry in entries:
            prior = merged.get(entry["id"], {})
            if (entry["id"] == "openai" and "rates" in entry
                    and not any(rate.get("minimumInput", 0) > 0 for rate in entry["rates"])
                    and any(rate.get("minimumInput", 0) > 0 for rate in prior.get("rates", []))):
                # Keep the last full catalog if a fallback only supplies the short-context rates.
                entry = {**prior, "message": "Could not refresh the official long-context rates."}
            if (entry["id"] == "deepseek" and "rates" in entry
                    and not any(rate.get("offPeak") for rate in entry["rates"])
                    and any(rate.get("offPeak") for rate in prior.get("rates", []))):
                entry = {**prior, "message": "Could not refresh the official off-peak tariff."}
            if "rates" not in entry:
                entry["rates"] = prior.get("rates", [])
                if "fetchedAt" in prior:
                    entry["fetchedAt"] = prior["fetchedAt"]
            merged[entry["id"]] = entry
        data["lastAttemptAt"] = now
        data["sources"] = list(merged.values())

    return store.mutate("prices.json", {}, edit)


@lru_cache(maxsize=512)
def price_candidates(provider, name, vendor):
    model = model_id(name.rsplit("/", 1)[-1])
    base = re.sub(r"-(?:20\d{2}-\d{2}-\d{2}|20\d{6}|latest)$", "", model)
    for prefix, vendor_id in (("claude-", "anthropic"), ("gpt-", "openai"), ("grok-", "xai"),
                              ("gemini-", "google"), ("glm-", "zai"), ("kimi-", "moonshot"), ("moonshot-", "moonshot"),
                              ("minimax-", "minimax"), ("composer-", "cursor"), ("deepseek-", "deepseek"),
                              ("mimo-", "mimo"), ("muse-", "muse")):
        if model.startswith(prefix):
            vendor = vendor_id
            break
    vendors = ("cursor", vendor) if provider == "cursor" else (vendor,)
    return tuple(dict.fromkeys((source, candidate) for source in vendors for candidate in (model, base)))


# State Council notices for 2026 and 2027. All weekends remain off-peak.
_CHINA_HOLIDAYS = (
    (20260101, 20260103), (20260215, 20260223), (20260404, 20260406),
    (20260501, 20260505), (20260619, 20260621), (20260925, 20260927), (20261001, 20261007),
    (20270101, 20270103), (20270205, 20270213), (20270403, 20270405),
    (20270501, 20270505), (20270609, 20270609), (20270915, 20270915), (20271001, 20271007),
)


def _off_peak_at(stamp, windows):
    try:
        if isinstance(stamp, str):
            stamp = dt.datetime.fromisoformat(stamp.replace("Z", "+00:00"))
        elif type(stamp) in (int, float):
            stamp = REFERENCE + dt.timedelta(seconds=stamp)
        if not isinstance(stamp, dt.datetime) or stamp.tzinfo is None or stamp.timestamp() < 1786896000:
            return False
        utc = stamp.astimezone(dt.timezone.utc)
        minutes = utc.hour * 60 + utc.minute
        if utc.weekday() >= 5 or not any(start <= minutes < end for start, end in windows):
            return True
        china = utc + dt.timedelta(hours=8)
        date = china.year * 10_000 + china.month * 100 + china.day
        return any(first <= date <= last for first, last in _CHINA_HOLIDAYS)
    except (ValueError, OverflowError, OSError):
        return False


class PriceIndex:
    """Compile rates once per report, retaining source precedence and input tiers."""
    def __init__(self, catalog):
        self.tiers = {}
        seen = set()
        for source in catalog.get("sources", []):
            vendor = source.get("id")
            if vendor in seen:
                continue
            seen.add(vendor)
            for rate in source.get("rates", []):
                try:
                    inp, out = (Decimal(str(rate[field])) for field in ("input", "output"))
                    read = Decimal(str(rate.get("cacheRead", inp)))
                    write = Decimal(str(rate.get("cacheWrite", inp)))
                    long_write = Decimal(str(rate.get("longCacheWrite", write)))
                    amounts = inp, out, read, write, long_write, "cacheRead" in rate
                except (InvalidOperation, TypeError, ValueError, KeyError):
                    amounts = None
                discount = None
                if vendor == "deepseek" and isinstance(rate.get("offPeak"), dict):
                    off_peak = rate["offPeak"]
                    try:
                        windows = tuple((window["start"], window["end"]) for window in off_peak["peakUTC"])
                        if windows and all(type(start) is int and type(end) is int and 0 <= start < end <= 1440
                                           for start, end in windows):
                            discount = windows, tuple(Decimal(str(off_peak[field])) for field in ("input", "output", "cacheRead"))
                    except (InvalidOperation, TypeError, ValueError, KeyError):
                        pass
                key = vendor, rate.get("model")
                self.tiers.setdefault(key, []).append((rate.get("minimumInput", 0), amounts, discount))
        for tiers in self.tiers.values():
            tiers.sort(key=lambda tier: tier[0], reverse=True)

    def price(self, row):
        value = row.get("reportedCostUSD")
        if type(value) in (int, float) and math.isfinite(value) and value >= 0:
            return Decimal(str(value))
        counts = row.get("tokens", {})
        name = row.get("model")
        if not name or counts.get("input") is None or counts.get("output") is None:
            return None
        for candidate in price_candidates(row["provider"], name, row.get("modelVendor")):
            for minimum, amounts, discount in self.tiers.get(candidate, ()):
                if counts["input"] < minimum:
                    continue
                if amounts is None:
                    return None
                inp, out, read, write, long_write, has_read = amounts
                if discount and _off_peak_at(row.get("_desktopDate") or row.get("timestamp"), discount[0]):
                    full_input = inp
                    inp, out, read = discount[1]
                    has_read = True
                    if write == full_input:
                        write = inp
                    if long_write == full_input:
                        long_write = inp
                cached = counts.get("cachedInput", 0)
                creation = counts.get("cacheWrite", 0)
                bulk = row.get("cacheWriteLong", 0)
                if (cached and not has_read) or ("cachedInput" not in counts and read != inp):
                    return None
                if "cacheWrite" not in counts and write != inp:
                    return None
                regular = counts["input"] - cached - creation
                return (regular * inp + cached * read + (creation - bulk) * write
                        + bulk * long_write + counts["output"] * out) / 1_000_000
        return None


def price(row, catalog):
    return PriceIndex(catalog).price(row)
