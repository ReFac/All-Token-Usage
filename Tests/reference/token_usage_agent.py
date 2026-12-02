#!/usr/bin/env python3
"""Read local CLI usage and emit normalized records for the macOS SSH collector."""

import argparse
import contextlib
import contextvars
import datetime
import hashlib
from itertools import islice
import json
import math
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit
from urllib.request import url2pathname

MAX_COUNT = (1 << 63) - 1
SCAN_ENVIRONMENT = contextvars.ContextVar("scan_environment", default=None)
SCANNED_TRANSCRIPTS = contextvars.ContextVar("scanned_transcripts", default=None)


def scan_env():
    scope = SCAN_ENVIRONMENT.get()
    return os.environ if scope is None else scope


def scan_home():
    scope = scan_env()
    key = "USERPROFILE" if os.name == "nt" else "HOME"
    return Path(scope[key]) if scope.get(key) else Path.home()


def directory(default, variable=None):
    value = scan_env().get(variable, "") if variable else ""
    if value.startswith("~/") or value.startswith("~\\"):
        return scan_home() / value[2:]
    return Path(value).expanduser() if value else scan_home() / default


def obj(value):
    return value if isinstance(value, dict) else {}


def integer(value):
    if isinstance(value, str) and value.isascii() and value.isdecimal() and len(value) <= 19:
        value = int(value)
    return value if type(value) is int and 0 <= value <= MAX_COUNT else None


def token_sum(*values):
    known = [value for value in values if value is not None]
    total = sum(known)
    return total if known and total <= MAX_COUNT else None


def timestamp(value):
    if isinstance(value, str):
        try:
            parsed = datetime.datetime.fromisoformat(value.replace("Z", "+00:00"))
            if parsed.tzinfo is not None:
                return parsed.astimezone(datetime.timezone.utc).isoformat().replace("+00:00", "Z")
        except ValueError:
            return None
    if type(value) in (int, float):
        if type(value) is float and not math.isfinite(value):
            return None
        seconds = value / 1000 if abs(value) > 100_000_000_000 else value
        try:
            return datetime.datetime.fromtimestamp(seconds, datetime.timezone.utc).isoformat().replace("+00:00", "Z")
        except (OSError, OverflowError, ValueError):
            return None
    return None


def record(provider, conversation, event, counts, *, model=None, time=None, title=None, project=None, vendor=None,
           cache_write_long=None, parent_conversation=None, parent_title=None, agent_id=None):
    if not isinstance(conversation, str) or not conversation or not isinstance(event, str) or not event:
        return None
    tokens = {key: integer(value) for key, value in counts.items()}
    if not any(value for value in tokens.values()):
        return None
    for key in ("input", "output", "total"):
        if key in counts and counts[key] is not None and tokens[key] is None:
            return None
    if tokens.get("input") is not None and sum((tokens.get("cachedInput") or 0, tokens.get("cacheWrite") or 0)) > tokens["input"]:
        return None
    if tokens.get("output") is not None and (tokens.get("reasoning") or 0) > tokens["output"]:
        return None
    result = {
        "provider": provider, "conversationID": conversation, "eventID": event,
        "tokens": {key: value for key, value in tokens.items() if value is not None},
    }
    for key, value in (("model", model), ("timestamp", timestamp(time)), ("title", title),
                       ("project", project), ("modelVendor", vendor), ("parentConversationID", parent_conversation),
                       ("parentTitle", parent_title), ("agentID", agent_id)):
        if isinstance(value, str) and value:
            result[key] = value
    if integer(cache_write_long) is not None:
        result["cacheWriteLong"] = cache_write_long
    return result


@contextlib.contextmanager
def line_stream(path):
    if path.suffix not in (".zst", ".zstd"):
        with path.open("rb") as stream:
            yield stream
        return
    try:
        from compression import zstd
    except ImportError:
        # Python 3.14 has a standard-library Zstandard reader. On earlier versions use the CLI if installed.
        with subprocess.Popen(["zstd", "-d", "-c", "--", str(path)], stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL) as decoder:
            yield decoder.stdout
            if decoder.wait() != 0:
                raise OSError("Could not decode Zstandard rollout")
    else:
        with zstd.open(path, "rb") as stream:
            yield stream


def json_lines(path):
    with line_stream(path) as stream:
        for index, line in enumerate(stream, 1):
            try:
                item = json.loads(line)
            except (UnicodeError, ValueError):
                continue
            if isinstance(item, dict):
                yield index, item


def json_object(path):
    with path.open("rb") as stream:
        return obj(json.load(stream))


def optional_object(path):
    try:
        return json_object(path)
    except (OSError, UnicodeError, ValueError):
        return {}


def database(path):
    connection = sqlite3.connect(path.absolute().as_uri() + "?mode=ro", uri=True, timeout=0.5)
    connection.execute("PRAGMA query_only = ON")
    return contextlib.closing(connection)


def tables(db):
    return {name for (name,) in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}


def opencode_usage(session, event, model, vendor, time, title, project, counts, legacy, *, parent=None, parent_title=None):
    cache = obj(counts.get("cache"))
    read = integer(cache.get("read"))
    write = integer(cache.get("write"))
    inp = token_sum(integer(counts.get("input")), read, write)
    output = integer(counts.get("output"))
    reasoning = integer(counts.get("reasoning"))
    total = integer(counts.get("total")) if legacy else None
    if total is None or total != token_sum(inp, output):
        output = token_sum(output, reasoning)
    if not isinstance(parent, str) or not parent or parent == session:
        parent = parent_title = None
    return record("opencode", session, event, {
        "input": inp, "output": output, "total": total if total is not None else token_sum(inp, output),
        "cachedInput": read, "cacheWrite": write, "reasoning": reasoning,
    }, model=model, time=time, title=title, project=project, vendor=vendor,
        parent_conversation=parent, parent_title=parent_title)


def opencode_db(path):
    reading = rust_rollout("opencode", path)
    if reading is not None:
        yield from reading["records"]
        return
    with database(path) as db:
        names = tables(db)
        recognized = False
        for messages, sessions in (("session_message", "session_v2"), ("message", "session")):
            if messages not in names or sessions not in names:
                continue
            recognized = True
            legacy = messages == "message"
            fields = ("$.modelID", "$.providerID") if legacy else ("$.model.id", "$.model.providerID")
            condition = "json_extract(m.data, '$.role')='assistant'" if legacy else "m.type='assistant'"
            columns = {column[1] for column in db.execute(f"PRAGMA table_info({sessions})")}
            fork_filter = (
                "AND (s.fork_session_id IS NULL OR m.time_created >= s.time_created)"
                if "fork_session_id" in columns else ""
            )
            lineage_fields, parent_join = "NULL, NULL", ""
            if "parent_id" in columns:
                lineage_fields = "s.parent_id, parent.title"
                parent_join = f"LEFT JOIN {sessions} AS parent ON parent.id=s.parent_id"
            query = f"""
              SELECT m.session_id, m.id, json_extract(m.data, ?), json_extract(m.data, ?),
                     m.time_created, s.title, s.directory, json_extract(m.data, '$.tokens'), {lineage_fields}
              FROM {messages} AS m JOIN {sessions} AS s ON s.id=m.session_id
              {parent_join}
              WHERE {condition} AND json_type(m.data, '$.tokens')='object' {fork_filter}
            """
            for *metadata, raw, parent, parent_title in db.execute(query, fields):
                yield opencode_usage(*metadata, obj(json.loads(raw)), legacy, parent=parent, parent_title=parent_title)
        if not recognized:
            raise ValueError("Unrecognized OpenCode database schema")


def opencode_sources():
    home = directory(".local/share", "XDG_DATA_HOME") / "opencode"
    db_override = scan_env().get("OPENCODE_DB")
    if db_override and db_override != ":memory:":
        override = Path(db_override)
        path = override if override.is_absolute() else home / override
        if path.is_file():
            yield path, opencode_db
    elif db_override != ":memory:":
        for path in sorted(home.glob("opencode*.db")):
            if path.is_file() and (path.stem == "opencode" or path.stem.startswith("opencode-")):
                yield path, opencode_db

    storage = home / "storage"
    metadata = {}
    for path in sorted((storage / "session").glob("*/*.json")):
        session = optional_object(path)
        if isinstance(session.get("id"), str):
            metadata[session["id"]] = session

    def old_message(path):
        reading = rust_rollout("opencode-message", path)
        if reading is not None:
            for row in reading["records"]:
                session_id = row["conversationID"]
                session = metadata.get(session_id, {})
                for field, key in (("title", "title"), ("project", "directory")):
                    if isinstance(session.get(key), str) and session[key]:
                        row[field] = session[key]
                parent = session.get("parentID")
                if isinstance(parent, str) and parent and parent != session_id:
                    row["parentConversationID"] = parent
                    title = metadata.get(parent, {}).get("title")
                    if isinstance(title, str) and title:
                        row["parentTitle"] = title
                yield row
            return
        message = json_object(path)
        if message.get("role") != "assistant" or not isinstance(message.get("tokens"), dict):
            return
        session_id = message.get("sessionID") or path.parent.name
        session = metadata.get(session_id, {})
        parent = session.get("parentID")
        parent_title = metadata.get(parent, {}).get("title") if isinstance(parent, str) else None
        time = obj(message.get("time"))
        yield opencode_usage(
            session_id, message.get("id") or path.stem,
            message.get("modelID"), message.get("providerID"), time.get("completed") or time.get("created"),
            session.get("title"), session.get("directory") or obj(message.get("path")).get("cwd"),
            message["tokens"], True, parent=parent, parent_title=parent_title,
        )

    for path in sorted((storage / "message").glob("*/*.json")):
        if path.is_file():
            yield path, old_message


def kimi_usage(session, event, usage, *, stream, legacy=False, **metadata):
    read = integer(usage.get("input_cache_read" if legacy else "inputCacheRead"))
    write = integer(usage.get("input_cache_creation" if legacy else "inputCacheCreation"))
    inp = token_sum(integer(usage.get("input_other" if legacy else "inputOther")), read, write)
    output = integer(usage.get("output"))
    return record("kimi", session, event, {
        "input": inp, "output": output, "total": token_sum(inp, output),
        "cachedInput": read, "cacheWrite": write,
    }, agent_id=stream if stream not in ("main", "root") else None,
        parent_title=metadata.get("title") if stream not in ("main", "root") else None, **metadata)


def kimi_current(path):
    reading = rust_rollout("kimi", path)
    if reading is not None:
        yield from reading["records"]
        return
    agent = path.parent
    session = agent.parent.parent
    state = optional_object(session / "state.json")
    created = timestamp(state.get("createdAt"))
    history = []
    for index, line in json_lines(path):
        if line.get("type") == "forked":
            history.clear()
            continue
        if line.get("type") != "usage.record" or not isinstance(line.get("usage"), dict):
            continue
        time = timestamp(line.get("time"))
        if state.get("forkedFrom") and created and time and time < created:
            continue
        history.append(kimi_usage(
            session.name, f"{agent.name}:{index}", line["usage"], model=line.get("model"),
            stream=agent.name,
            time=time, title=state.get("title"), project=state.get("cwd"), vendor=line.get("providerID"),
        ))
    yield from history


def kimi_legacy(path):
    reading = rust_rollout("kimi", path)
    if reading is not None:
        yield from reading["records"]
        return
    agent = path.parent
    is_subagent = agent.parent.name == "subagents"
    session = agent.parent.parent if is_subagent else agent
    state = optional_object(session / "state.json")
    for index, line in json_lines(path):
        message = obj(line.get("message")) or line
        if message.get("type") != "StatusUpdate":
            continue
        payload = obj(message.get("payload"))
        usage = payload.get("token_usage")
        if not isinstance(usage, dict):
            continue
        stream = agent.name if is_subagent else "main"
        yield kimi_usage(
            session.name, f"legacy:{stream}:{payload.get('message_id') or index}", usage, legacy=True,
            stream=stream,
            model=payload.get("model"), time=line.get("timestamp", line.get("time")),
            title=state.get("title"), project=state.get("cwd"), vendor=payload.get("provider"),
        )


def kimi_sources():
    override = scan_env().get("TOKEN_USAGE_KIMI_SOURCE_PATH")
    if override:
        root = Path(override).resolve()
        if root.is_file():
            paths = (root,) if root.name == "wire.jsonl" else ()
        elif root.is_dir():
            candidates = (root / "sessions", root / ".kimi-code" / "sessions", root / ".kimi" / "sessions")
            selected = [path for path in candidates if path.is_dir()] or [root]
            paths = sorted({file.resolve() for path in selected for file in path.rglob("wire.jsonl") if file.is_file()})
        else:
            paths = ()
        yield from ((path, kimi_current if path.parent.parent.name == "agents" else kimi_legacy) for path in paths)
        return
    current = directory(".kimi-code", "KIMI_CODE_HOME") / "sessions"
    legacy = directory(".kimi", "KIMI_SHARE_DIR") / "sessions"
    for path in sorted(current.glob("*/*/agents/*/wire.jsonl")):
        if path.is_file():
            yield path, kimi_current
    for pattern in ("*/*/wire.jsonl", "*/*/subagents/*/wire.jsonl"):
        for path in sorted(legacy.glob(pattern)):
            if path.is_file():
                yield path, kimi_legacy


CODEX_COUNTS = {
    "input": "input_tokens", "output": "output_tokens", "total": "total_tokens",
    "cachedInput": "cached_input_tokens", "cacheWrite": "cache_write_input_tokens",
    "reasoning": "reasoning_output_tokens",
}


def codex_counts(value):
    fields = obj(value)
    return {key: integer(fields.get(remote)) for key, remote in CODEX_COUNTS.items()}


def codex_difference(current, previous):
    if previous is None:
        return current
    result = {}
    for key, after in current.items():
        before = previous[key]
        result[key] = after - before if after is not None and before is not None else None
    if any(value is not None and value < 0 for value in result.values()):
        return {}
    return result


# Standard Codex envelopes place the event kind before the body. Unknown headers
# still use the full decoder, including older or differently ordered rollouts.
_CODEX_UNMETERED = re.compile(
    rb'^\{"timestamp":"[0-9TZ:+.\-]+",(?:"ordinal":[0-9]+,)?"type":'
    rb'(?:"(?:response_item|compacted|world_state|inter_agent_communication_metadata)"|'
    rb'"event_msg","payload":\{"type":"(?:item_completed|agent_message|user_message|'
    rb'agent_reasoning|exec_command_end|patch_apply_end)")'
)


def codex_messages(path):
    with line_stream(path) as stream:
        while prefix := stream.readline(256):
            if _CODEX_UNMETERED.match(prefix):
                while prefix and not prefix.endswith(b"\n"):
                    prefix = stream.readline(128 * 1024)
                continue
            line = prefix if prefix.endswith(b"\n") else prefix + stream.readline()
            try:
                value = json.loads(line)
            except (UnicodeError, ValueError):
                continue
            if isinstance(value, dict):
                yield value


def rust_executable():
    name = "token-usage.exe" if os.name == "nt" else "token-usage"
    directory = Path(__file__).resolve().parent
    frontend = scan_env().get("TOKEN_USAGE_FRONTEND") or os.environ.get("TOKEN_USAGE_FRONTEND")
    if frontend:
        executable = Path(frontend)
    elif getattr(sys, "frozen", False):
        executable = Path(sys.executable).with_name(name)
    else:
        executable = (directory.parent if directory.name == ".token-usage-runtime" else directory) / name
    return executable if executable.is_file() else None


def rust_transcripts(provider, paths):
    executable = rust_executable()
    if executable is None:
        return None
    try:
        result = subprocess.run([executable, "__read-transcripts", provider],
                                input=json.dumps([str(path) for path in paths]).encode("utf-8"),
                                capture_output=True, timeout=60, check=True)
        readings = json.loads(result.stdout)
        if isinstance(readings, list) and len(readings) == len(paths):
            return [item if isinstance(item, dict) and isinstance(item.get("records"), list) else None
                    for item in readings]
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    return None


def rust_rollout(provider, path):
    batch = SCANNED_TRANSCRIPTS.get()
    if batch is not None and (provider, path) in batch:
        return batch[provider, path]
    reading = rust_transcripts(provider, [path])
    return reading[0] if reading is not None else None


def capture_transcript_sources(files):
    from itertools import groupby
    formats = {opencode_db: "opencode", cursor_file: "cursor", cursor_hook_log: "cursor-hook-log", grok_ledger: "grok-ledger", grok_updates: "grok-updates",
               grok_capture: "grok-capture"}
    def format_for(item):
        alias = {"old_message": "opencode-message", "precise_callback": "cursor-hook-file"}.get(item[1].__name__)
        return alias or formats.get(item[1])

    for kind, group in groupby(files, format_for):
        if kind is None:
            yield from group
        else:
            yield from transcript_sources(kind, group)


def transcript_sources(provider, files):
    files = iter(files)
    while group := list(islice(files, 32)):
        paths = [path for path, _ in group]
        readings = rust_transcripts(provider, paths) or [None] * len(paths)
        scope = SCANNED_TRANSCRIPTS.set({(provider, path): reading for path, reading in zip(paths, readings)})
        try:
            yield from group
        finally:
            SCANNED_TRANSCRIPTS.reset(scope)


def codex_parent(parent, parents):
    seen = set()
    while parent in parents and parent not in seen:
        seen.add(parent)
        parent = parents[parent]
    return parent


def codex_file(path, titles, parents=None):
    parents = parents or {}
    reading = rust_rollout("codex", path)
    if reading is None:
        yield from codex_file_compatibility(path, titles, parents)
        return
    for entry in reading["records"]:
        yield name_codex_record(entry, titles, parents)


def name_codex_record(record, titles, parents):
    entry = record.copy()
    thread = entry["conversationID"]
    parent = codex_parent(parents.get(thread, entry.get("parentConversationID")), parents)
    if titles.get(thread):
        entry["title"] = titles[thread]
    if parent and parent != thread:
        entry["parentConversationID"] = parent
        if titles.get(parent):
            entry["parentTitle"] = titles[parent]
    return entry


def codex_file_compatibility(path, titles, parents):
    parents = parents or {}
    parent = None
    automatic_review = False
    thread = vendor = project = current_model = turn = previous = pending = last_modern = None
    models = {}
    entries = []

    for line in codex_messages(path):
        payload = obj(line.get("payload"))
        kind = line.get("type")
        stamp = line.get("timestamp")
        if kind == "session_meta" and thread is None:
            thread = payload.get("id")
            subagent = obj(obj(payload.get("source")).get("subagent"))
            if subagent or payload.get("thread_source") in ("subagent", "guardian_review"):
                parent = obj(subagent.get("thread_spawn")).get("parent_thread_id") or payload.get("parent_thread_id")
                automatic_review = subagent.get("other") == "guardian" or payload.get("thread_source") == "guardian_review"
            vendor = payload.get("model_provider")
            project = payload.get("cwd")
            current_model = payload.get("model")
        elif kind == "turn_context":
            turn = payload.get("turn_id") or turn
            current_model = payload.get("model") or current_model
            if isinstance(turn, str) and isinstance(current_model, str):
                models[turn] = current_model
        elif kind == "token_usage_record":
            identity = payload.get("thread_id") or thread
            response = payload.get("response_id")
            counts = codex_counts(payload.get("usage"))
            if not identity or (thread and identity != thread) or not isinstance(response, str) or not any(counts.values()):
                continue
            response_turn = payload.get("turn_id") or turn
            last_modern = (response_turn, counts, codex_counts(payload.get("thread_token_usage")))
            if pending and (pending[2] != response_turn or pending[5] != counts):
                entries.append(pending)
            pending = None
            entries.append((identity, "response:" + response, response_turn, current_model, stamp, counts))
        elif kind == "event_msg":
            event_type = payload.get("type")
            if event_type in ("task_started", "turn_started"):
                turn = payload.get("turn_id") or turn
            elif event_type == "token_count" and thread:
                info = obj(payload.get("info"))
                now = codex_counts(info.get("total_token_usage"))
                if not any(value is not None for value in now.values()) or now == previous:
                    continue
                if previous is None:
                    recent = codex_counts(info.get("last_token_usage"))
                    counts = recent if any(value is not None for value in recent.values()) else now
                else:
                    counts = codex_difference(now, previous)
                previous = now
                if not any(counts.values()):
                    continue
                if last_modern and (last_modern[2] == now or (last_modern[0] == turn and last_modern[1] == counts)):
                    last_modern = None
                    continue
                last_modern = None
                if pending:
                    entries.append(pending)
                counters = [str(now[key]) if now[key] is not None else "-" for key in
                            ("input", "output", "total", "cachedInput", "cacheWrite", "reasoning")]
                identity = "legacy:" + str(stamp or "") + ":" + ":".join(counters)
                pending = (thread, identity, turn, current_model, stamp, counts)
    if pending:
        entries.append(pending)
    parent = codex_parent(parents.get(thread, parent), parents)
    for thread, event, turn, model, time, counts in entries:
        row = record("codex", thread, event, counts, model=models.get(turn, model), time=time,
                     title=titles.get(thread), project=project, vendor=vendor)
        if row is not None:
            if parent and parent != thread:
                row["parentConversationID"] = parent
                if titles.get(parent):
                    row["parentTitle"] = titles[parent]
            if automatic_review:
                row["isAutomaticReview"] = True
            yield row


def codex_history(home):
    titles = {}
    index = home / "session_index.jsonl"
    versions = [(int(path.stem[6:]), path) for path in home.glob("state_*.sqlite") if path.stem[6:].isdigit()]
    if executable := rust_executable():
        request = {"titleFile": str(index), "database": str(max(versions)[1]) if versions else None}
        try:
            result = subprocess.run([executable, "__codex-history"], check=True, capture_output=True,
                                    timeout=60, input=json.dumps(request).encode())
            history = json.loads(result.stdout)
            if isinstance(history, dict) and all(isinstance(history.get(key), dict) for key in ("titles", "parents")):
                return history["titles"], history["parents"]
        except (OSError, ValueError, subprocess.SubprocessError):
            pass
    if index.is_file():
        for _, line in json_lines(index):
            if isinstance(line.get("id"), str) and isinstance(line.get("thread_name"), str):
                titles[line["id"]] = line["thread_name"]

    parents = {}
    if versions:
        with contextlib.suppress(sqlite3.Error), database(max(versions)[1]) as db:
            columns = {row[1] for row in db.execute("PRAGMA table_info(threads)")}
            if "title" in columns:
                expression = "coalesce(nullif(name,''),title)" if "name" in columns else "title"
                for identity, name in db.execute("SELECT id, substr(" + expression + ",1,180) FROM threads"):
                    if name:
                        titles.setdefault(identity, name)
            if "attached_thread_parent_id" in columns:
                parents.update((child, parent) for parent, child in db.execute(
                    "SELECT attached_thread_parent_id, id FROM threads WHERE attached_thread_parent_id IS NOT NULL")
                               if parent and child and parent != child)
            if "thread_spawn_edges" in tables(db):
                parents.update((child, parent) for parent, child in db.execute(
                    "SELECT parent_thread_id, child_thread_id FROM thread_spawn_edges") if parent and child and parent != child)
    return titles, parents


def codex_sources(recent=False):
    home = directory(".codex", "CODEX_HOME")
    titles, parents = ({}, {}) if recent else codex_history(home)

    def parse(path):
        return codex_file(path, titles, parents)

    for subdirectory in (("sessions",) if recent else ("sessions", "archived_sessions")):
        for path in sorted((home / subdirectory).rglob("rollout-*")):
            if path.is_file() and path.suffix in (".jsonl", ".zst"):
                yield path, parse


def claude_file(path):
    reading = rust_rollout("claude", path)
    if reading is not None:
        yield from reading["records"]
        return
    folder = path.parent
    agent_file = folder.name == "subagents" and path.stem.startswith("agent-")
    custom_titles, generated_titles, session_by_entry = {}, {}, {}
    summaries = []
    rows = {}
    for _, line in json_lines(path):
        session = line.get("sessionId")
        kind = line.get("type")
        if kind == "summary" and isinstance(line.get("summary"), str) and line["summary"]:
            summaries.append((session, line.get("leafUuid"), line["summary"]))
        if not isinstance(session, str):
            continue
        if isinstance(line.get("uuid"), str):
            session_by_entry[line["uuid"]] = session
        if kind == "custom-title" and isinstance(line.get("customTitle"), str) and line["customTitle"]:
            custom_titles[session] = line["customTitle"]
        elif kind == "ai-title" and isinstance(line.get("aiTitle"), str) and line["aiTitle"]:
            generated_titles[session] = line["aiTitle"]
        if kind != "assistant":
            continue
        message = obj(line.get("message"))
        if message.get("model") == "<synthetic>":
            continue
        usage = obj(message.get("usage"))
        inp = integer(usage.get("input_tokens"))
        read = integer(usage.get("cache_read_input_tokens"))
        write = integer(usage.get("cache_creation_input_tokens"))
        output = integer(usage.get("output_tokens"))
        total_input = token_sum(inp, read, write)
        details = obj(usage.get("output_tokens_details"))
        reasoning = integer(details.get("reasoning_tokens"))
        if reasoning is None:
            reasoning = integer(details.get("thinking_tokens"))
        row = record("claude", session, message.get("id"), {
            "input": total_input, "output": output, "cachedInput": read if read is not None or inp is None else 0,
            "cacheWrite": write if write is not None or inp is None else 0, "reasoning": reasoning,
        }, model=message.get("model"), time=line.get("timestamp"), project=line.get("cwd"), vendor="anthropic",
            cache_write_long=integer(obj(usage.get("cache_creation")).get("ephemeral_1h_input_tokens")))
        if row is None:
            continue
        agent_id = line.get("agentId") or (path.stem[6:] if agent_file else None)
        if agent_id:
            row["agentID"] = agent_id
        if agent_file and folder.parent.name != session:
            row["parentConversationID"] = folder.parent.name
        key = (session, row["eventID"])
        previous = rows.get(key)
        if previous is None or previous["tokens"].get("output", 0) <= (output or 0):
            rows[key] = row
    file_session = path.stem if any(key[0] == path.stem for key in rows) else None
    summary_titles = {}
    for session, leaf, summary in summaries:
        if not isinstance(session, str):
            session = (session_by_entry.get(leaf) if isinstance(leaf, str) else None) or file_session
        if session is not None:
            summary_titles[session] = summary
    for row in rows.values():
        session = row["conversationID"]
        title = custom_titles.get(session) or generated_titles.get(session) or summary_titles.get(session)
        if title:
            row["title"] = title
        yield row


def claude_sources():
    for path in sorted((directory(".claude", "CLAUDE_CONFIG_DIR") / "projects").rglob("*.jsonl")):
        if path.is_file():
            yield path, claude_file


def first(mapping, *keys):
    return next((mapping[key] for key in keys if mapping.get(key) is not None), None)


def stored_counts(data, input_includes_cache):
    raw_input = integer(first(data, "inputTokens", "input_tokens"))
    hit = integer(first(data, "cachedReadTokens", "cacheReadInputTokens", "cacheReadTokens", "cache_read_input_tokens"))
    write = integer(first(data, "cacheCreationTokens", "cacheCreationInputTokens", "cacheWriteTokens", "cache_creation_input_tokens"))
    return {
        "input": raw_input if input_includes_cache or raw_input is None else token_sum(raw_input, hit, write),
        "output": integer(first(data, "outputTokens", "output_tokens")),
        "total": integer(first(data, "totalTokens", "total_tokens")),
        "cachedInput": hit, "cacheWrite": write,
        "reasoning": integer(first(data, "reasoningTokens", "reasoning_tokens")),
    }


def capture_paths(subdirectory):
    if sys.platform == "darwin":
        default = "Library/Application Support/CLI Token Usage/Captures"
    elif os.name == "nt":
        default = Path(scan_env().get("LOCALAPPDATA", scan_home())) / "CLI Token Usage" / "Captures"
    else:
        default = ".local/share/cli-token-usage/captures"
    root = directory(default, "TOKEN_USAGE_CAPTURE_DIR") / subdirectory
    for path in sorted(root.rglob("*")):
        if path.is_file() and path.suffix.lower() in (".jsonl", ".ndjson", ".json"):
            yield path


def capture_lines(path):
    if path.suffix.lower() == ".json":
        yield 1, json_object(path)
    else:
        yield from json_lines(path)


def explicit_model(value):
    ambiguous = {"unknown", "auto", "auto balance", "auto-balance", "auto-fast", "auto-fastest"}
    if isinstance(value, str) and value.strip().lower() not in ambiguous:
        return value.strip() or None
    return None


def cursor_file(path):
    reading = rust_rollout("cursor", path)
    if reading is not None:
        yield from reading["records"]
        return
    models = {}
    projects = {}
    using_subagent = set()
    row_number = 0
    for _, line in capture_lines(path):
        if isinstance(line.get("resourceLogs"), list):
            yield from cursor_telemetry(line["resourceLogs"])
            continue
        session = first(line, "sessionId", "session_id")
        if not isinstance(session, str):
            continue
        kind = line.get("type")
        if kind == "system" and line.get("subtype") == "init":
            models[session] = line.get("model")
            projects[session] = line.get("cwd")
        elif kind == "tool_call":
            if any("tasktoolcall" in key.lower() or "subagent" in key.lower() for key in obj(line.get("tool_call"))):
                using_subagent.add(session)
        elif kind == "result" and isinstance(line.get("usage"), dict):
            usage = line["usage"]
            model = None if session in using_subagent else explicit_model(
                line.get("model") or usage.get("model") or models.get(session)
            )
            using_subagent.discard(session)
            row = record(
                "cursor", session, first(line, "requestId", "request_id") or f"{path.name}-{row_number}",
                stored_counts(usage, False), model=model,
                time=first(line, "timestamp_ms", "timestamp") or path.stat().st_mtime,
                project=line.get("cwd") or projects.get(session),
            )
            if row:
                row_number += 1
                row["source"] = "cli"
                yield row


def cursor_telemetry(resources):
    def attributes(fields):
        if not isinstance(fields, list):
            return {}
        return {field["key"]: first(obj(field.get("value")), "stringValue", "intValue")
                for field in fields if isinstance(field, dict) and isinstance(field.get("key"), str)}

    for resource in resources:
        source = attributes(obj(obj(resource).get("resource")).get("attributes") or [])
        raw_surface = source.get("cursor.surface")
        surface = {"desktop": "ide", "cli": "cli"}.get(raw_surface) if isinstance(raw_surface, str) else None
        if source.get("service.name") != "cursor" or surface is None:
            continue
        for scope in resource.get("scopeLogs") or []:
            if obj(obj(scope).get("scope")).get("name") != "cursor.telemetry":
                continue
            for log in scope.get("logRecords") or []:
                if obj(obj(log).get("body")).get("stringValue") != "api_request":
                    continue
                fields = attributes(log.get("attributes") or [])
                event = fields.get("cursor.event.id")
                if not isinstance(event, str) or not event:
                    continue
                fresh, output, read, write = (integer(fields.get("cursor.api.request." + meter)) for meter in
                                               ("input_tokens", "output_tokens", "cache_read_tokens", "cache_creation_tokens"))
                if None in (fresh, output, read, write) or fresh + read + write > MAX_COUNT:
                    continue
                model = explicit_model(fields.get("cursor.model.name"))
                if model and model.lower() in ("thinking", "pro", "premium"):
                    model = None
                nanos = integer(log.get("timeUnixNano"))
                row = record("cursor", fields.get("cursor.conversation.id"), "otel:" + event,
                             {"input": fresh + read + write, "output": output, "cachedInput": read, "cacheWrite": write},
                             model=model, time=nanos / 1_000_000_000 if nanos else None,
                             project=fields.get("cursor.project.name"))
                if row:
                    row["source"] = surface
                    yield row


CURSOR_IDE_NOTE = "Cursor IDE conversation metadata is available. Token counts appear only when Cursor reports usage for the conversation."
CURSOR_HOOK_NOTE = "Reads Cursor desktop turn totals from local hooks. Subagent usage and unresolved routed models may be unavailable."
CURSOR_HOOK_PAYLOAD_LIMIT = 128 * 1024
CURSOR_HOOK_PREFIX = "cursor-hook:"


def cursor_hook_identifier(value):
    return value if isinstance(value, str) and re.fullmatch(r"[A-Za-z0-9./:_-]{1,160}", value) else None


def cursor_hook_row(fields, time):
    conversation = cursor_hook_identifier(fields.get("conversation_id"))
    generation = cursor_hook_identifier(fields.get("generation_id"))
    reported_input = integer(fields.get("input_tokens"))
    output = integer(fields.get("output_tokens"))
    if (fields.get("hook_event_name") != "stop" or not conversation or conversation.startswith("bc-")
            or not generation or not time or reported_input is None or output is None):
        return None
    model = cursor_hook_identifier(fields.get("model_id") or fields.get("model"))
    if model and (model.lower() in {"default", "unknown", "auto", "router", "dynamic", "best", "pro", "thinking"}
                  or model.lower().startswith("auto-")):
        model = None
    row = record("cursor", conversation, CURSOR_HOOK_PREFIX + generation, {
        "input": reported_input, "output": output, "cachedInput": integer(fields.get("cache_read_tokens")),
        "cacheWrite": integer(fields.get("cache_write_tokens")),
    }, model=model, time=time)
    if row:
        row["source"] = "ide"
    return row


def cursor_hook_log(path):
    reading = rust_rollout("cursor-hook-log", path)
    if reading is not None:
        yield from reading["records"]
        return
    time = None
    payload = None
    stop = False
    with path.open("rb") as stream:
        for line in stream:
            header = re.match(rb"^\[([0-9TZ:+.-]{10,40})\]", line)
            if header and (stamp := timestamp(header[1].decode("ascii"))):
                time, payload, stop = stamp, None, False
                continue
            message = line.rstrip(b"\r\n")
            if message == b"stop":
                stop = True
            elif message == b"INPUT:" and stop and time:
                payload, stop = bytearray(), False
            elif payload is not None:
                payload.extend(line)
                if len(payload) > CURSOR_HOOK_PAYLOAD_LIMIT:
                    payload = None
                elif line.rstrip(b"\r\n") == b"}":
                    try:
                        fields = obj(json.loads(payload))
                    except (ValueError, UnicodeError):
                        fields = {}
                    payload = None
                    if row := cursor_hook_row(fields, time):
                        yield row


def cursor_hook_write(path, value):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent, delete=False) as stream:
        staged = Path(stream.name)
        try:
            json.dump(value, stream, indent=2, ensure_ascii=False)
            stream.write("\n")
        except BaseException:
            stream.close()
            staged.unlink(missing_ok=True)
            raise
    try:
        os.replace(staged, path)
    finally:
        staged.unlink(missing_ok=True)


def native_cursor(*arguments, data=None):
    executable = rust_executable()
    if executable is None:
        return None
    completed = subprocess.run([executable, "__cursor", *arguments], input=data if data is not None else b"",
                               capture_output=True, timeout=60)
    if completed.returncode:
        raise ValueError(completed.stderr.decode("utf-8", "replace").strip() or "Cannot read Cursor settings.")
    return json.loads(completed.stdout)


def cursor_hook_record(data, storage, now=None):
    if len(data) > CURSOR_HOOK_PAYLOAD_LIMIT:
        return
    if rust_executable() is not None:
        native_cursor("record", str(storage), *([now] if now else []), data=data)
        return
    try:
        fields = obj(json.loads(data))
    except (ValueError, UnicodeError):
        return
    captured = now or datetime.datetime.now(datetime.timezone.utc).isoformat()
    row = cursor_hook_row(fields, captured)
    if not row:
        return
    conversation, generation = row["conversationID"], row["eventID"][len(CURSOR_HOOK_PREFIX):]
    identity = hashlib.sha256((conversation + "\0" + row["eventID"]).encode("utf-8")).hexdigest()
    kept = {"hook_event_name": "stop", "conversation_id": conversation, "generation_id": generation,
            "timestamp": row["timestamp"]}
    if row.get("model"):
        kept["model_id"] = row["model"]
    for key, target in (("input", "input_tokens"), ("output", "output_tokens"), ("cachedInput", "cache_read_tokens"),
                        ("cacheWrite", "cache_write_tokens")):
        if key in row["tokens"]:
            kept[target] = row["tokens"][key]
    destination = storage / (identity + ".json")
    if destination.is_file():
        previous = json_object(destination)
        if {**previous, "timestamp": kept["timestamp"]} == kept:
            return
    cursor_hook_write(destination, kept)


def cursor_hook_config(command, enabled=None):
    path = scan_home() / ".cursor" / "hooks.json"
    if rust_executable() is not None:
        return native_cursor("configure", str(path), command, *([] if enabled is None else ["enable" if enabled else "disable"]))
    if path.is_symlink() or (path.exists() and not path.is_file()):
        raise ValueError("Cursor hook settings must be a regular JSON file.")
    original = path.read_bytes() if path.exists() else None
    try:
        root = {"version": 1} if original is None else json.loads(original)
    except (ValueError, UnicodeError) as error:
        raise ValueError("Cursor hook settings must be a version 1 JSON file.") from error
    if (not isinstance(root, dict) or type(root.get("version")) is not int or root["version"] != 1
            or not isinstance(root.get("hooks", {}), dict)):
        raise ValueError("Cursor hook settings must be a version 1 JSON file.")
    hooks = root.get("hooks", {})
    entries = hooks.get("stop", [])
    if not isinstance(entries, list) or any(not isinstance(entry, dict) for entry in entries):
        raise ValueError("Cursor stop hooks must be a JSON array of hook objects.")
    configured = any(entry.get("command") == command for entry in entries)
    if enabled is None or enabled == configured:
        return configured
    if enabled:
        hooks["stop"] = [*entries, {"command": command}]
    else:
        remaining = [entry for entry in entries if entry.get("command") != command]
        if remaining:
            hooks["stop"] = remaining
        else:
            hooks.pop("stop", None)
    root["hooks"] = hooks
    if (path.read_bytes() if path.exists() else None) != original:
        raise ValueError("Cursor hook settings changed. Try again.")
    cursor_hook_write(path, root)
    return enabled


def cursor_ide_directory(environment, system=None, home=None):
    system = sys.platform if system is None else system
    default_home = environment.get("USERPROFILE" if system == "win32" else "HOME")
    home = Path(home or default_home or Path.home())
    if environment.get("CURSOR_USER_DATA_DIR"):
        root = Path(environment["CURSOR_USER_DATA_DIR"]).expanduser()
    elif system == "darwin":
        root = home / "Library" / "Application Support" / "Cursor"
    elif system == "win32":
        root = Path(environment.get("APPDATA") or home / "AppData" / "Roaming") / "Cursor"
    else:
        root = Path(environment.get("XDG_CONFIG_HOME") or home / ".config") / "Cursor"
    return root / "User" / "globalStorage"


def cursor_hook_storage(environment):
    home = Path(environment.get("USERPROFILE" if os.name == "nt" else "HOME") or Path.home())
    if environment.get("TOKEN_USAGE_DATA_DIR"):
        base = Path(environment["TOKEN_USAGE_DATA_DIR"]).expanduser()
    elif sys.platform == "darwin":
        base = home / "Library" / "Application Support" / "CLI Token Usage"
    elif os.name == "nt":
        base = Path(environment.get("LOCALAPPDATA", home)) / "CLI Token Usage"
    else:
        base = Path(environment.get("XDG_DATA_HOME", home / ".local" / "share")) / "cli-token-usage"
    return base / "CursorHooks"


def scan_cursor_ide(environment=None):
    root = cursor_ide_directory(scan_env() if environment is None else environment)
    if rust_executable() is not None:
        reading = native_cursor("inventory", str(root))
        inventory = reading["inventory"]
        status = {"files": reading["files"], "failures": reading["failures"]}
        if inventory:
            status["note"] = CURSOR_IDE_NOTE
        return inventory, status
    result = {}
    statuses = {"files": 0, "failures": 0}

    def read(name, query):
        path = root / name
        if not path.is_file():
            return None
        statuses["files"] += 1
        try:
            with database(path) as db:
                return list(db.execute(query))
        except (OSError, sqlite3.Error):
            statuses["failures"] += 1
            return None

    def save(identity, title, project, active, parent=None):
        row = {"provider": "cursor", "conversationID": identity, "source": "ide"}
        for key, value in (("title", title), ("project", project), ("timestamp", active), ("parentConversationID", parent)):
            if isinstance(value, str) and value:
                row[key] = value
        result[identity] = row

    index = read("conversation-search.db", """
        SELECT id,title,updated_at FROM conversations WHERE source='local' AND id IS NOT NULL
    """)
    for identity, title, updated in index or ():
        if isinstance(identity, str) and identity and not identity.startswith("bc-"):
            save(identity, title, None, timestamp(updated))

    state = read("state.vscdb", """
        SELECT substr(key,14),json_extract(CAST(value AS TEXT),'$.name'),
            json_extract(CAST(value AS TEXT),'$.createdAt'),json_extract(CAST(value AS TEXT),'$.lastUpdatedAt'),
            COALESCE(json_extract(CAST(value AS TEXT),'$.workspaceIdentifier.uri.fsPath'),
                     json_extract(CAST(value AS TEXT),'$.workspaceIdentifier.configPath.fsPath')),
            json_extract(CAST(value AS TEXT),'$.isDraft'),json_type(CAST(value AS TEXT),'$.subagentInfo'),
            json_extract(CAST(value AS TEXT),'$.isBestOfNSubcomposer'),
            json_extract(CAST(value AS TEXT),'$.subagentInfo.parentComposerId'),
            json_extract(CAST(value AS TEXT),'$.subagentInfo.rootParentConversationId')
        FROM cursorDiskKV WHERE key >= 'composerData:' AND key < 'composerData;'
            AND json_valid(CAST(value AS TEXT))
    """)
    composers = {}
    known = set(result)
    children = {}
    for identity, title, created, updated, project, draft, subagent, best_of_n, direct, ancestor in state or ():
        if not isinstance(identity, str) or not identity or identity.startswith("bc-"):
            continue
        parents = [p for p in (direct, ancestor) if isinstance(p, str) and p and p != identity and not p.startswith("bc-")]
        composers[identity] = title, project, created, updated, parents
        if not draft and not best_of_n:
            if index is None and subagent != "object":
                known.add(identity)
            for parent in parents:
                children.setdefault(parent, []).append(identity)
    pending = list(known)
    while pending:
        for child in children.get(pending.pop(), ()):
            if child not in known:
                known.add(child)
                pending.append(child)
    for identity in known:
        if identity not in composers:
            continue
        title, project, created, updated, parents = composers[identity]
        saved = result.get(identity, {})
        updates = [stamp for stamp in (saved.get("timestamp"), timestamp(updated)) if stamp]
        active = max(updates, key=lambda stamp: datetime.datetime.fromisoformat(stamp.replace("Z", "+00:00")),
                     default=None) or timestamp(created)
        save(identity, saved.get("title") or title, project, active, next((p for p in parents if p in known), None))
    if result:
        statuses["note"] = CURSOR_IDE_NOTE
    return [result[key] for key in sorted(result)], statuses


def cursor_sources():
    for path in sorted((scan_home() / ".cursor" / "projects").rglob("*.txt")):
        if path.parent.name == "agent-tools" and path.is_file():
            yield path, cursor_file
    for path in capture_paths("Cursor"):
        yield path, cursor_file
    root = cursor_ide_directory(scan_env()).parent.parent
    for path in sorted((root / "logs").rglob("cursor.hooks.workspaceId-*.log")):
        if path.is_file():
            yield path, cursor_hook_log
    captured = sorted(cursor_hook_storage(scan_env()).glob("*.json"))
    if captured:
        inventory, _ = scan_cursor_ide()
        known = {row["conversationID"] for row in inventory}

        def precise_callback(path):
            reading = rust_rollout("cursor-hook-file", path)
            if reading is not None:
                yield from (row for row in reading["records"] if row["conversationID"] in known)
                return
            fields = json_object(path)
            row = cursor_hook_row(fields, timestamp(fields.get("timestamp")))
            if row and row["conversationID"] in known:
                yield row

        for path in captured:
            yield path, precise_callback


def grok_result(usage, session, event, time, title=None, project=None, *, inclusive=True, fallback_model=None,
                model_breakdown=None):
    breakdown = obj(model_breakdown) or obj(usage.get("modelUsage"))
    rows = []
    for model_id, fields in sorted(breakdown.items()):
        row = record(
            "grok", session, f"{event}:model:{model_id}", stored_counts(obj(fields), inclusive),
            model=explicit_model(model_id), time=time, title=title, project=project,
        )
        if row:
            rows.append(row)

    counts = stored_counts(usage, inclusive)
    if not rows:
        yield record("grok", session, f"{event}:total", counts, model=explicit_model(fallback_model),
                     time=time, title=title, project=project)
        return
    yield from rows

    def resolved(data):
        if data.get("total") is not None:
            return data["total"]
        if data.get("input") is not None and data.get("output") is not None:
            return token_sum(data["input"], data["output"])
        return None

    count_total = resolved(counts)
    model_totals = [resolved(row["tokens"]) for row in rows]
    if count_total is None or any(value is None for value in model_totals) or count_total <= sum(model_totals):
        return
    remainder = {"total": count_total - sum(model_totals)}
    for key in ("input", "output", "cachedInput", "cacheWrite", "reasoning"):
        values = [row["tokens"].get(key) for row in rows]
        if counts.get(key) is not None and all(value is not None for value in values):
            if counts[key] >= sum(values):
                remainder[key] = counts[key] - sum(values)
    row = record("grok", session, f"{event}:unassigned", remainder, time=time, title=title, project=project)
    yield row or record("grok", session, f"{event}:unassigned", {"total": remainder["total"]},
                        time=time, title=title, project=project)


def grok_metadata(path):
    summary = optional_object(path.parent / "summary.json")
    title = summary.get("session_summary")
    project = obj(summary.get("info")).get("cwd") or summary.get("cwd")
    if not project:
        try:
            project = (path.parent.parent / ".cwd").read_text(encoding="utf-8").strip()
        except (OSError, UnicodeError):
            pass
    return title, project, timestamp(summary.get("forked_at"))


def grok_owns(time, forked_at):
    stamp = timestamp(time)
    if not stamp or not forked_at:
        return True
    return datetime.datetime.fromisoformat(stamp.replace("Z", "+00:00")) >= (
        datetime.datetime.fromisoformat(forked_at.replace("Z", "+00:00"))
    )


def grok_turns(report, session, title=None, project=None, forked_at=None):
    session = report.get("sessionId") or session
    turns = report.get("turns")
    if not isinstance(turns, list):
        return
    for turn in turns:
        turn = obj(turn)
        number = integer(turn.get("turnNumber"))
        time = turn.get("endedAt")
        if number and grok_owns(time, forked_at):
            yield from grok_result(turn, session, f"native-turn:{number}", time, title, project)


def grok_ledger(path):
    reading = rust_rollout("grok-ledger", path)
    if reading is not None:
        yield from reading["records"]
        return
    yield from grok_turns(json_object(path), path.parent.name, *grok_metadata(path))


def grok_updates(path):
    reading = rust_rollout("grok-updates", path)
    if reading is not None:
        yield from reading["records"]
        return
    title, project, forked_at = grok_metadata(path)
    session = path.parent.name
    turn = 0
    for _, line in json_lines(path):
        params = obj(line.get("params"))
        update = obj(params.get("update")) or line
        usage = update.get("usage")
        if update.get("sessionUpdate") != "turn_completed" or not isinstance(usage, dict):
            continue
        turn += 1
        if params.get("sessionId", session) != session:
            continue
        meta = obj(params.get("_meta"))
        event = update.get("prompt_id") or meta.get("eventId") or f"completed-{turn}"
        time = meta.get("agentTimestampMs", line.get("timestamp"))
        if grok_owns(time, forked_at):
            yield from grok_result(usage, session, f"native-update:{event}", time, title, project)


def grok_capture(path):
    reading = rust_rollout("grok-capture", path)
    if reading is not None:
        yield from reading["records"]
        return
    projects = {}
    row_number = 0
    for _, line in capture_lines(path):
        if isinstance(line.get("turns"), list) and isinstance(line.get("sessionId"), str):
            rows = [row for row in grok_turns(line, line["sessionId"]) if row]
            yield from rows
            row_number += len(rows)
            continue
        session = first(line, "sessionId", "session_id")
        if not isinstance(session, str):
            continue
        kind = line.get("type")
        if kind == "system" and line.get("subtype") == "init":
            projects[session] = line.get("cwd")
        elif kind in ("end", "result", "error", None) and isinstance(line.get("usage"), dict):
            event = first(line, "requestId", "request_id") or f"{path.name}-{row_number}"
            time = line.get("timestamp") or path.stat().st_mtime
            rows = [row for row in grok_result(
                line["usage"], session, f"headless:{event}", time, project=projects.get(session), inclusive=False,
                fallback_model=line.get("model"), model_breakdown=line.get("modelUsage"),
            ) if row]
            yield from rows
            row_number += len(rows)


def grok_sources():
    sessions = directory(".grok", "GROK_HOME") / "sessions"
    for pattern, parser in (("usage.json", grok_ledger), ("updates.jsonl", grok_updates)):
        for path in sorted(sessions.rglob(pattern)):
            if path.is_file():
                yield path, parser
    for path in capture_paths("Grok"):
        yield path, grok_capture


def zcode_vendor(vendor):
    if not isinstance(vendor, str):
        return None
    lower = vendor.lower()
    if lower in ("zai", "zhipu", "bigmodel") or lower.startswith(("zai-", "account:zai-", "account:bigmodel-")):
        return "zai"
    return vendor


def zcode_counts(inp, output, hit, write, reasoning, total):
    cache = token_sum(hit, write)
    inclusive = inp if inp is not None else cache
    if inp is not None and cache:
        with_cache = token_sum(inp, cache)
        matches_total = output is not None and total is not None and token_sum(with_cache, output) == total
        if inp < cache or matches_total:
            inclusive = with_cache
    return {
        "input": inclusive, "output": output, "cachedInput": hit, "cacheWrite": write,
        "reasoning": reasoning, "total": total,
    }


def zcode_db(path):
    reading = rust_rollout("zcode", path)
    if reading is not None:
        yield from reading["records"]
        return
    with database(path) as db:
        has_session = "session" in tables(db)
        metadata = "s.title, s.directory" if has_session else "NULL, NULL"
        join = "LEFT JOIN session AS s ON s.id = u.session_id" if has_session else ""
        for row in db.execute(f"""
            SELECT u.id, u.session_id, u.model_id, u.started_at, u.provider_id,
                   u.input_tokens, u.output_tokens, u.cache_read_input_tokens, u.cache_creation_input_tokens,
                   u.reasoning_tokens, coalesce(u.provider_total_tokens, u.computed_total_tokens), {metadata}
            FROM model_usage AS u {join}
            WHERE u.status != 'running'
            ORDER BY u.started_at, u.id
        """):
            event, session, model, time, vendor, *data = row
            yield record("zcode", session, event, zcode_counts(*data[:6]), model=model, time=time,
                         title=data[6], project=data[7], vendor=zcode_vendor(vendor))


def zcode_rollout(path):
    reading = rust_rollout("zcode", path)
    if reading is not None:
        yield from reading["records"]
        return
    for _, line in json_lines(path):
        if line.get("type") != "model_io" or not isinstance(line.get("requestId"), str):
            continue
        response = obj(line.get("response"))
        model = obj(line.get("model"))
        usage = obj(response.get("usage"))
        counts = zcode_counts(*(integer(usage.get(key)) for key in
                               ("inputTokens", "outputTokens", "cacheReadTokens", "cacheWriteTokens",
                                "reasoningTokens", "totalTokens")))
        yield record(
            "zcode", line.get("sessionId") or path.stem.removeprefix("model-io-"),
            f"{line['requestId']}:{integer(line.get('attempt')) or 0}", counts,
            model=model.get("modelId") or response.get("modelId"),
            time=line.get("startedAt") or line.get("completedAt"), vendor=zcode_vendor(model.get("providerId")),
        )


def zcode_sources():
    db = directory(".zcode/cli/db/db.sqlite", "ZCODE_SESSION_DB_PATH")
    if db.is_file():
        yield db, zcode_db
    for path in sorted((scan_home() / ".zcode" / "cli" / "rollout").rglob("model-io-*.jsonl")):
        if path.is_file():
            yield path, zcode_rollout


def varint(data, start):
    value = 0
    for shift in range(0, 64, 7):
        if start >= len(data):
            break
        byte = data[start]
        start += 1
        if shift == 63 and byte > 1:
            break
        value |= (byte & 127) << shift
        if byte < 128:
            return value, start
    raise ValueError("Invalid protobuf varint")


def proto(data):
    if not isinstance(data, bytes):
        return {}
    fields = {}
    start = 0
    try:
        while start < len(data):
            tag, start = varint(data, start)
            number, kind = tag >> 3, tag & 7
            if not number:
                return {}
            if kind == 0:
                value, start = varint(data, start)
            else:
                if kind == 2:
                    length, start = varint(data, start)
                elif kind in (1, 5):
                    length = 8 if kind == 1 else 4
                else:
                    return {}
                end = start + length
                if end > len(data):
                    return {}
                value = data[start:end] if kind == 2 else None
                start = end
            if value is not None:
                fields.setdefault(number, []).append(value)
    except ValueError:
        return {}
    return fields


def proto_value(data, key):
    return data.get(key, [None])[-1]


def proto_text(data, key):
    value = proto_value(data, key)
    if isinstance(value, bytes):
        try:
            return value.decode("utf-8") or None
        except UnicodeError:
            pass
    return None


def antigravity_generations(db, names):
    if "gen_metadata" not in names:
        return {}, {}
    pending = []
    enum_names = {}
    for (data,) in db.execute("SELECT data FROM gen_metadata WHERE data IS NOT NULL ORDER BY idx"):
        fields = proto(proto_value(proto(data), 1))
        name = proto_text(fields, 19)
        if name and (name.startswith("MODEL_PLACEHOLDER_") or name.strip("mM").isdecimal()):
            name = None
        metadata = {}
        for entry in fields.get(20, []):
            entry = proto(entry)
            metadata[proto_text(entry, 1)] = proto_text(entry, 2)
        enum = metadata.get("model_enum")
        enum = integer(enum.removeprefix("MODEL_PLACEHOLDER_").lstrip("mM")) if isinstance(enum, str) else None
        step = integer(metadata.get("last_step_index"))
        if name and enum is not None:
            enum_names.setdefault(enum, set()).add(name)
            if enum < 1000:
                enum_names.setdefault(enum + 1000, set()).add(name)
        if step is not None and (name or enum is not None):
            pending.append((step + 1, name, enum))
    step_names = {}
    for step, name, enum in pending:
        name = name or unique(enum_names.get(enum))
        if name:
            step_names.setdefault(step, set()).add(name)
    return enum_names, step_names


def unique(values):
    return next(iter(values)) if values and len(values) == 1 else None


def antigravity_vendor(model):
    if isinstance(model, str):
        for prefix, vendor in (("gemini-", "google"), ("claude-", "anthropic"), ("gpt-", "openai")):
            if model.lower().startswith(prefix):
                return vendor
    return None


def antigravity_workspace(uri):
    if isinstance(uri, str):
        try:
            parsed = urlsplit(uri)
            if parsed.scheme == "file" and parsed.path:
                path = parsed.path
                if parsed.netloc not in ("", "localhost"):
                    path = "//" + parsed.netloc + path
                return url2pathname(path)
        except ValueError:
            pass
    return None


def antigravity_summaries(roots):
    if executable := rust_executable():
        try:
            result = subprocess.run([executable, "__antigravity-summaries"], check=True, capture_output=True,
                                    timeout=60, input=json.dumps([str(root) for root in roots]).encode())
            summaries = json.loads(result.stdout)
            if isinstance(summaries, dict):
                return summaries
        except (OSError, ValueError, subprocess.SubprocessError):
            pass
    metadata = {}
    optional = ("title", "workspace_uris", "parent_conversation_id")
    for root in roots:
        path = root / "conversation_summaries.db"
        if not path.is_file():
            continue
        with contextlib.suppress(sqlite3.Error), database(path) as db:
            columns = {col[1] for col in db.execute("PRAGMA table_info(conversation_summaries)")}
            if "conversation_id" in columns:
                fields = ", ".join(col if col in columns else "NULL" for col in optional)
                for identity, title, uris, parent in db.execute(f"SELECT conversation_id, {fields} FROM conversation_summaries"):
                    if not identity:
                        continue
                    values = metadata.setdefault(identity, {})
                    if isinstance(title, str) and title.strip():
                        values.setdefault("title", title.strip())
                    if isinstance(uris, str) and "project" not in values:
                        with contextlib.suppress(ValueError):
                            refs = json.loads(uris)
                            if isinstance(refs, list):
                                project = next((path for ref in refs if (path := antigravity_workspace(ref))), None)
                                if project:
                                    values["project"] = project
                    if parent and parent != identity:
                        values.setdefault("parentConversationID", parent)
            if "conversation_parents" in tables(db):
                for identity, parent in db.execute("SELECT conversation_id, parent_id FROM conversation_parents"):
                    if identity and parent and parent != identity:
                        metadata.setdefault(identity, {}).setdefault("parentConversationID", parent)
    return metadata


def antigravity_labeled(rows, summaries):
    for row in rows:
        if row is None:
            continue
        for field, value in summaries.get(row["conversationID"], {}).items():
            row.setdefault(field, value)
        parent_title = summaries.get(row.get("parentConversationID"), {}).get("title")
        if parent_title:
            row["parentTitle"] = parent_title
        yield row


def antigravity_transcript(path):
    reading = rust_rollout("antigravity", path)
    if reading is not None:
        yield from reading["records"]
        return
    conversation = path.parents[2].name
    for _, line in json_lines(path):
        if line.get("type") != "PLANNER_RESPONSE":
            continue
        step = integer(line.get("step_index"))
        uncached = integer(line.get("input_tokens"))
        output = integer(line.get("output_tokens"))
        cache = integer(line.get("cache_read_tokens"))
        if step is None or uncached is None or output is None:
            continue
        inp = token_sum(uncached, cache)
        model = explicit_model(line.get("model"))
        if model and (model.startswith("MODEL_PLACEHOLDER_") or model.strip("mM").isdecimal()):
            model = None
        if model and model.startswith("gemini-"):
            base, _, suffix = model.rpartition("-")
            if suffix in ("minimal", "low", "medium", "high", "xhigh", "max"):
                model = base
        yield record("antigravity", conversation, str(step), {
            "input": inp, "output": output, "total": token_sum(inp, output), "cachedInput": cache,
            "reasoning": integer(first(line, "reasoning_tokens", "thinking_tokens")),
        }, model=model, time=line.get("created_at"), vendor=antigravity_vendor(model))


def antigravity_file(path):
    reading = rust_rollout("antigravity", path)
    if reading is not None:
        yield from reading["records"]
        return
    with database(path) as db:
        db.execute("BEGIN")
        meta = db.execute("SELECT cascade_id FROM trajectory_meta LIMIT 1").fetchone()
        conversation = meta[0] if meta and meta[0] else path.stem
        names = tables(db)
        enum_names, step_names = antigravity_generations(db, names)
        project = None
        if "trajectory_metadata_blob" in names:
            with contextlib.suppress(sqlite3.Error):
                entry = db.execute("SELECT data FROM trajectory_metadata_blob WHERE id='main' LIMIT 1").fetchone()
                if entry:
                    project = antigravity_workspace(proto_text(proto(proto_value(proto(entry[0]), 1)), 1))
        for step, blob in db.execute("SELECT idx, metadata FROM steps WHERE metadata IS NOT NULL ORDER BY idx"):
            metadata = proto(blob)
            usage = proto(proto_value(metadata, 9))
            uncached = integer(proto_value(usage, 2))
            output = integer(proto_value(usage, 3))
            cache = integer(proto_value(usage, 5))
            reasoning = integer(proto_value(usage, 9))
            if all(value is None for value in (uncached, output, cache, reasoning)):
                continue
            inp = token_sum(uncached, cache) or 0
            if output is None:
                output = token_sum(integer(proto_value(usage, 10)), reasoning) or 0
            exact = unique(step_names.get(step))
            by_enum = unique(enum_names.get(proto_value(usage, 1)))
            model = None if exact and by_enum and exact != by_enum else exact or by_enum
            time = None
            for field in (1, 6, 7, 8, 32):
                stamp = proto(proto_value(metadata, field))
                seconds = integer(proto_value(stamp, 1))
                nanos = integer(proto_value(stamp, 2)) or 0
                if seconds and seconds <= 253_402_300_799 and nanos < 1_000_000_000:
                    time = seconds + nanos / 1_000_000_000
                    break
            yield record("antigravity", conversation, str(step), {
                "input": inp, "output": output, "total": token_sum(inp, output),
                "cachedInput": cache or 0, "reasoning": reasoning or 0,
            }, model=model, time=time, project=project, vendor=antigravity_vendor(model))


def antigravity_sources():
    t3 = directory(".t3", "TOKENTRACKER_T3_HOME") / "userdata" / "providers" / "antigravity"
    profiles = (p for p in sorted(t3.glob("*/antigravity-acp")) if p.is_dir())
    standards = (
        directory(".gemini/antigravity-cli", "ANTIGRAVITY_CLI_DIR"),
        scan_home() / ".gemini" / "antigravity",
        scan_home() / ".gemini" / "antigravity-ide",
        scan_home() / ".gemini" / "antigravity-insiders",
    )
    roots = tuple(dict.fromkeys(root.resolve() for root in (*standards, *profiles) if root.is_dir()))
    summaries = antigravity_summaries(roots)

    def read_database(path):
        return antigravity_labeled(antigravity_file(path), summaries)

    def read_transcript(path):
        return antigravity_labeled(antigravity_transcript(path), summaries)

    databases = {path.resolve() for root in roots for path in (root / "conversations").rglob("*")
                 if path.suffix.lower() == ".db" and path.is_file()}
    for path in sorted(databases):
        yield path, read_database
    transcripts = set()
    for root in roots:
        for session in sorted((root / "brain").glob("*")):
            logs = session / ".system_generated" / "logs"
            for name in ("transcript.jsonl", "transcript_full.jsonl"):
                path = logs / name
                if path.is_file():
                    transcripts.add(path.resolve())
    for path in sorted(transcripts):
        yield path, read_transcript


SOURCES = {
    "codex": codex_sources,
    "claude": claude_sources,
    "opencode": opencode_sources,
    "kimi": kimi_sources,
    "grok": grok_sources,
    "cursor": cursor_sources,
    "zcode": zcode_sources,
    "antigravity": antigravity_sources,
    "devin": tuple,
    "minimax": tuple,
}


def native_source_reading(executable, provider, environment, override, include_managed):
    """Run primary file discovery and normalization as one worker request."""
    effective = scan_env() if environment is None else environment
    home = effective.get("USERPROFILE" if os.name == "nt" else "HOME") or str(Path.home())
    locations = {k: v for k, v in effective.items() if k.endswith(("_HOME", "_DIR", "_PATH", "_DB"))
                 or k in ("APPDATA", "LOCALAPPDATA", "PATHEXT", "PATH")}
    request = {"home": home, "environment": locations, "sources": [{"id": provider, "path": override}],
               "includeManaged": include_managed}
    if effective.get("TOKEN_USAGE_DATA_DIR"):
        request["dataDirectory"] = effective["TOKEN_USAGE_DATA_DIR"]
    result = subprocess.run([executable, "__scan-primary"], input=json.dumps(request).encode("utf-8"),
                            capture_output=True, check=True, timeout=100)
    return json.loads(result.stdout)[provider]


def scan(provider, status=None, environment=None, override=None, recent_since=None, recent_cache=None):
    import extended_scan
    if provider in extended_scan.TOOLS:
        env = environment if environment is not None else scan_env()
        home = Path(env.get("USERPROFILE" if os.name == "nt" else "HOME") or scan_home())
        item = extended_scan.batch({"home": str(home), "environment": env, "sources": [{"id": provider, "path": override}]})[provider]
        rows = item.pop("records")
        if status is not None:
            status[provider] = {**item, "events": len(rows)}
        elif item["failures"] and not rows:
            raise ValueError(item.get("note") or "The configured usage source could not be read")
        return rows
    if provider in SOURCES and recent_since is None and (executable := rust_executable()):
        reading = native_source_reading(executable, provider, environment, override,
                                        not os.environ.get("TOKEN_USAGE_SKIP_MANAGED"))
        records = reading.pop("records")
        reading.pop("turns", None)
        if status is not None:
            status[provider] = {**reading, "events": len(records)}
        elif reading["failures"] and not records:
            raise ValueError("The configured usage source could not be read")
        return records
    if override:
        variable = {"codex": "CODEX_HOME", "claude": "CLAUDE_CONFIG_DIR", "cursor": "CURSOR_USER_DATA_DIR", "grok": "GROK_HOME",
                    "antigravity": "ANTIGRAVITY_CLI_DIR", "opencode": "OPENCODE_DB", "kimi": "TOKEN_USAGE_KIMI_SOURCE_PATH", "zcode": "ZCODE_SESSION_DB_PATH"}.get(provider)
        if variable:
            environment = {**(environment or scan_env()), variable: override}
    if provider is None:
        return [event for name in dict.fromkeys([*SOURCES, *sorted(extended_scan.TOOLS)])
                for event in scan(name, status=status, environment=environment)]
    if environment is not None:
        scope = SCAN_ENVIRONMENT.set(environment)
        try:
            return scan(provider, status=status, recent_since=recent_since, recent_cache=recent_cache)
        finally:
            SCAN_ENVIRONMENT.reset(scope)
    result = {}
    selected = [provider] if provider else SOURCES
    for name in selected:
        failures = 0
        succeeded = 0
        sessions_by_parser = {}
        files = codex_sources(recent=True) if name == "codex" and recent_since is not None else SOURCES[name]()
        if recent_since is None and name in ("codex", "claude", "kimi", "zcode", "antigravity") and rust_executable():
            files = transcript_sources(name, files)
        elif recent_since is None and name in ("grok", "cursor", "opencode") and rust_executable():
            files = capture_transcript_sources(files)
        for path, parse in files:
            try:
                if recent_since is None:
                    rows = list(parse(path))
                else:
                    stamp = path.stat()
                    wal = Path(str(path) + "-wal") if path.suffix in (".db", ".sqlite", ".vscdb") else None
                    wal_stamp = wal.stat() if wal and wal.exists() else None
                    if max(stamp.st_mtime, wal_stamp.st_mtime if wal_stamp else 0) < recent_since.timestamp():
                        continue
                    key = name, path, parse.__name__
                    fingerprint = stamp.st_mtime_ns, stamp.st_size, wal_stamp.st_mtime_ns if wal_stamp else 0
                    found = (recent_cache or {}).get(key)
                    if found and found[0] == fingerprint:
                        rows = found[1]
                    else:
                        rows = [row for row in parse(path) if row and row.get("timestamp")
                                and datetime.datetime.fromisoformat(row["timestamp"].replace("Z", "+00:00")) >= recent_since]
                        if recent_cache is not None:
                            recent_cache[key] = fingerprint, rows
            except (OSError, UnicodeError, ValueError, sqlite3.Error):
                failures += 1
                continue
            succeeded += 1
            earlier_sources = {
                grok_updates: (grok_ledger,),
                grok_capture: (grok_ledger, grok_updates),
                zcode_rollout: (zcode_db,),
            }.get(parse, ())
            earlier_sessions = tuple(sessions_by_parser[source] for source in earlier_sources if source in sessions_by_parser)
            sessions = sessions_by_parser.setdefault(parse, set())
            for row in rows:
                if row and not any(row["conversationID"] in members for members in earlier_sessions):
                    sessions.add(row["conversationID"])
                    key = (row["provider"], row["conversationID"], row["eventID"])
                    old = result.get(key)
                    if old is None or (name == "claude" and (
                        row["tokens"].get("output", 0) > old["tokens"].get("output", 0)
                    )):
                        result[key] = row
                    elif name == "antigravity":
                        for field in ("model", "modelVendor", "timestamp", "title", "project"):
                            if field not in old and field in row:
                                old[field] = row[field]
                    elif name == "opencode" and "parentConversationID" in row:
                        if old.get("parentConversationID", row["parentConversationID"]) == row["parentConversationID"]:
                            old.setdefault("parentConversationID", row["parentConversationID"])
                            if "parentTitle" in row:
                                old.setdefault("parentTitle", row["parentTitle"])
        if recent_since is None and not os.environ.get("TOKEN_USAGE_SKIP_MANAGED") and name in ("codex", "claude", "antigravity", "grok", "cursor", "opencode", "kimi"):
            try:
                import portable_profiles
                from token_usage import Store, data_root
                store = Store(data_root())
                profile_rows = portable_profiles.history(store, Store(store.root / "Credentials"), name)
            except (ImportError, OSError, ValueError):
                profile_rows = []
            if profile_rows:
                succeeded = max(1, succeeded)
            for row in profile_rows:
                key = (row["provider"], row["conversationID"], row["eventID"])
                result.setdefault(key, row)
        if name == "cursor" and recent_since is None:
            desktop = [row for key, row in result.items() if key[0] == name and row.get("source") == "ide"]
            if desktop:
                inventory, _ = scan_cursor_ide()
                parents = {row["conversationID"]: row["parentConversationID"] for row in inventory if row.get("parentConversationID")}
                for row in desktop:
                    if (parent := parents.get(row["conversationID"])) and not row.get("parentConversationID"):
                        row["parentConversationID"] = parent
        if failures:
            if status is None:
                print(f"{name}: could not read {failures} usage source(s)", file=sys.stderr)
                if provider and not succeeded:
                    raise SystemExit(1)
        if status is not None:
            status[name] = {
                "provider": name,
                "files": failures + succeeded,
                "failures": failures,
                "events": sum(key[0] == name for key in result),
            }
            if name == "cursor" and any(key[0] == name and key[2].startswith(CURSOR_HOOK_PREFIX) for key in result):
                status[name]["note"] = CURSOR_HOOK_NOTE
    if provider == "codex" and recent_since is not None and result:
        titles, parents = codex_history(directory(".codex", "CODEX_HOME"))
        return [name_codex_record(row, titles, parents) for row in result.values()]
    return list(result.values())


def require_supported_mac():
    if sys.platform == "darwin":
        import platform
        release = platform.mac_ver()[0].split(".")[0]
        if platform.machine() != "arm64" or not release.isdigit() or int(release) < 26:
            raise SystemExit("The Mac edition requires Apple Silicon and macOS 26 or later.")


def main():
    require_supported_mac()
    if executable := rust_executable():
        raise SystemExit(subprocess.run([executable, "agent", *sys.argv[1:]], check=False).returncode)
    parser = argparse.ArgumentParser(prog="token-usage-agent")
    commands = parser.add_subparsers(dest="command", required=True)
    scan_command = commands.add_parser("scan", help="Emit available local usage records as a JSON array")
    import extended_scan
    tools = sorted(set(SOURCES) | extended_scan.TOOLS)
    scan_command.add_argument("--provider", choices=tools)
    batch = commands.add_parser("batch", help="Collect several tools in one SSH request")
    batch.add_argument("providers", nargs="+", choices=tools)
    commands.add_parser("live", help="Return recent local output events for SSH monitoring")
    inventory = commands.add_parser("inventory", help="Emit available Cursor IDE conversation metadata as a JSON array")
    inventory.add_argument("--provider", choices=("cursor",), default="cursor")
    metadata = commands.add_parser("metadata", help="Read this host's sources, polling and account quota summaries")
    metadata.add_argument("--refresh", action="store_true", help="Read eligible account quotas on this host")
    metadata.add_argument("--polling-provider", choices=("all", *tools, "glm-plan", "opencode-go"))
    metadata.add_argument("--usage-seconds", metavar="SECONDS|off")
    metadata.add_argument("--quota-seconds", metavar="SECONDS|off")
    metadata.add_argument("--force-quota", choices=("all", *tools, "glm-plan", "opencode-go"))
    args = parser.parse_args()
    if args.command == "batch":
        rows = {}
        try:
            from token_usage import Store, data_root
            preferences = Store(data_root()).settings().get("sourceOptions") or {}
        except OSError:
            preferences = {}
        for name in dict.fromkeys(args.providers):
            option = preferences.get(name, {})
            readings = {}
            try:
                events = [] if option.get("mode") == "removed" else scan(name, status=readings, override=option.get("path"))
                rows[name] = {"records": events, "failures": readings.get(name, {}).get("failures", 0)}
            except (OSError, ValueError):
                rows[name] = {"records": [], "failures": 1}
    elif args.command == "live":
        from token_usage import LiveOutputObserver, Store, data_root
        store = Store(data_root())
        events = LiveOutputObserver().read(store, store.settings(), origin="local", cached=())
        rows = [{key: value for key, value in row.items() if key != "_desktopDate"} for row in events]
    elif args.command == "inventory":
        rows, status = scan_cursor_ide()
        if status["failures"]:
            raise SystemExit(1)
    elif args.command == "metadata":
        from token_usage import Store, data_root, host_settings, set_host_polling
        store = Store(data_root())
        if args.polling_provider or args.usage_seconds is not None or args.quota_seconds is not None:
            try:
                set_host_polling(store, args.polling_provider, args.usage_seconds, args.quota_seconds)
            except ValueError as error:
                parser.error(str(error))
        rows = host_settings(store, refresh=args.refresh, force_quota=args.force_quota)
    else:
        rows = scan(args.provider)
    json.dump(rows, sys.stdout, ensure_ascii=True, separators=(",", ":"))
    sys.stdout.write("\n")


if __name__ == "__main__":
    main()
