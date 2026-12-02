"""Local readers for coding agents' published session and telemetry formats.

Format attribution and version information are in SOURCE_FORMATS.md.
"""
import json
import math
import re
import sqlite3
from pathlib import Path

import lmstudio_reader
import token_usage_agent as agent

PI_SOURCES = {"pi", "dots", "omp", "omo", "prime-agent", "deepai", "minimax-code", "openclaw"}
CLAUDE_FORKS = {"codebuddy", "workbuddy", "workbuddy-ai"}
CODEX_FORKS = {"acode", "every-code"}
TOOLS = PI_SOURCES | CLAUDE_FORKS | CODEX_FORKS | {"gemini", "kiro", "droid", "command-code", "reasonix", "muse", "craft", "cline", "lmstudio"}
ROOTS = {
    "acode": (".acode", "TOKENTRACKER_ACODE_HOME"), "every-code": (".code", "CODE_HOME"),
    "gemini": (".gemini", "GEMINI_HOME"), "kiro": (".kiro", "KIRO_HOME"),
    "openclaw": (".openclaw", "OPENCLAW_STATE_DIR"), "pi": (".pi/agent", "PI_CODING_AGENT_DIR"),
    "dots": (".pi/agent", "PI_CODING_AGENT_DIR"), "omp": (".omp/agent", "TOKENTRACKER_OMP_AGENT_DIR"),
    "omo": (".omo/agent", "TOKENTRACKER_OMO_AGENT_DIR"), "prime-agent": (".prime/agent", "TOKENTRACKER_PRIME_AGENT_DIR"),
    "deepai": (".deepai-code/userdata", "TOKENTRACKER_DEEPAI_CODE_USERDATA"),
    "minimax-code": (".minimax", "TOKENTRACKER_MINIMAX_HOME"),
    "codebuddy": (".codebuddy", "CODEBUDDY_CONFIG_DIR"), "workbuddy": (".workbuddy", "WORKBUDDY_HOME"),
    "workbuddy-ai": (".workbuddy-ai", "WORKBUDDY_AI_HOME"), "droid": (".factory/sessions", "DROID_SESSIONS_DIR"),
    "command-code": (".commandcode", "TOKENTRACKER_COMMANDCODE_HOME"), "reasonix": (".reasonix", "TOKENTRACKER_REASONIX_HOME"),
    "muse": (".local/share/muse", "TOKENTRACKER_MUSE_HOME"), "craft": (".craft-agent", "CRAFT_CONFIG_DIR"),
    "cline": (".cline/data/sessions", "TOKENTRACKER_CLINE_SESSIONS_DIR"), "lmstudio": (".lmstudio", "TOKENTRACKER_LMSTUDIO_HOME"),
}
PATTERNS = {
    "acode": ("sessions/**/rollout-*.jsonl*", "archived_sessions/rollout-*.jsonl*"),
    "every-code": ("sessions/**/rollout-*.jsonl*",), "gemini": ("tmp/*/chats/session-*.json", "tmp/*/chats/session-*.jsonl"),
    "kiro": ("sessions/**/session*.json", "sessions/**/messages.jsonl", "sessions/**/session*.jsonl"),
    "openclaw": ("agents/*/sessions/*.jsonl",), "pi": ("sessions/**/*.jsonl",), "dots": ("sessions/**/*.jsonl",),
    "omp": ("sessions/**/*.jsonl",), "omo": ("sessions/**/*.jsonl",), "prime-agent": ("sessions/**/*.jsonl",),
    "deepai": ("deepai/pi/*/sessions/**/*.jsonl",), "minimax-code": ("v2/sessions/*/*/*/*/messages.jsonl",),
    "codebuddy": ("projects/**/*.jsonl",), "workbuddy": ("projects/**/*.jsonl",), "workbuddy-ai": ("projects/**/*.jsonl",),
    "droid": ("**/*.settings.json", "**/settings.json"), "command-code": ("projects/*/*.jsonl",),
    "reasonix": ("**/*.jsonl.telemetry.json",), "muse": ("sessions/**/session.jsonl",),
    "craft": ("workspaces/*/sessions/*/session.jsonl", "workspaces/*/sessions/*/session.json"),
    "cline": ("*/*.messages.json",), "lmstudio": ("server-logs/**/*.log",),
}
EXES = {"acode": ("acode", "astudio"), "every-code": ("code",), "gemini": ("gemini",), "kiro": ("kiro-cli", "q"),
        "openclaw": ("openclaw",), "omp": ("omp",), "omo": ("omo",), "pi": ("pi",), "prime-agent": ("prime-agent",),
        "codebuddy": ("codebuddy",), "workbuddy": ("workbuddy",), "workbuddy-ai": ("workbuddy-ai",),
        "droid": ("droid",), "command-code": ("command-code",), "reasonix": ("reasonix",), "muse": ("muse",),
        "craft": ("craft-agent",), "cline": ("cline",), "minimax-code": ("mimicc",), "deepai": ("deepai-code",),
        "lmstudio": ("lms",)}


def source_root(name, home, env, override=None):
    default, variable = ROOTS[name]
    value = override or env.get(variable) or (env.get("CLINE_DATA_DIR") and str(Path(env["CLINE_DATA_DIR"]) / "sessions") if name == "cline" else None)
    if name == "lmstudio" and not value:
        value = env.get("LM_STUDIO_HOME")
    root = Path(value) if value else Path(home) / default
    if value and str(value).startswith("~/"):
        root = Path(home) / str(value)[2:]
    if name == "muse" and not value and env.get("XDG_DATA_HOME"):
        root = Path(env["XDG_DATA_HOME"]) / "muse"
    return root


def paths_for(name, home, env, override=None):
    root = source_root(name, home, env, override)
    if root.is_file():
        return [root]
    if not root.is_dir():
        return []
    paths = {p for pattern in PATTERNS[name] for p in root.glob(pattern) if p.is_file()}
    if name == "lmstudio" and override and not (root / "server-logs").is_dir():
        paths = {p for p in root.rglob("*.log") if p.is_file()}
    if name == "craft":
        for ws in agent.optional_object(root / "config.json").get("workspaces", ()):
            path = ws.get("rootPath") if isinstance(ws, dict) else None
            if isinstance(path, str) and Path(path).is_absolute():
                paths.update(p for p in (Path(path) / "sessions").glob("*/session.jsonl") if p.is_file())
    if name == "cline":
        paths = {p for p in paths if not p.name.endswith(".checkpoints.json")}
    if name == "command-code":
        paths = {p for p in paths if not p.name.endswith(".checkpoints.jsonl") and ".prompts." not in p.name}
    return sorted(paths)


def detect(name, home, env, override=None):
    if name not in TOOLS:
        return False
    if name != "dots" and paths_for(name, home, env, override):
        return True
    # Dots shares pi's storage; a pi installation alone is not evidence of Dots usage.
    if name == "dots":
        return any(any(agent.obj(row.get("message")).get("provider") == "dots" for _, row in agent.json_lines(path))
                   for path in paths_for(name, home, env, override))
    root = source_root(name, home, env, override)
    markers = {"openclaw": "openclaw.json", "gemini": "settings.json", "kiro": "settings", "craft": "config.json",
               "acode": "config.toml", "codebuddy": "settings.json", "workbuddy": "settings.json", "workbuddy-ai": "settings.json",
               "every-code": "config.toml"}
    return name in markers and (root / markers[name]).exists()


def normalized(name, session, event, counts, model=None, stamp=None, project=None, vendor=None, parent=None):
    return agent.record(name, session, event, counts, model=model, time=stamp, project=project, vendor=vendor,
                        parent_conversation=parent if parent != session else None)


def sum_tokens(*values):
    return agent.token_sum(*(agent.integer(value) for value in values))


def add_reported_cost(row, value):
    if row and type(value) in (int, float):
        try:
            if value >= 0 and math.isfinite(value):
                row["reportedCostUSD"] = value
        except OverflowError:
            pass
    return row


def read_pi(name, path, sessions=None):
    session, project, parent = path.stem, None, None
    if name == "minimax-code":
        session = path.parent.name
    for line, entry in agent.json_lines(path):
        if entry.get("type") == "session":
            session = entry.get("id") or session
            project = entry.get("cwd")
            inherited = entry.get("parentSession")
            if sessions and isinstance(inherited, str):
                inherited = sessions.get(inherited.replace("\\", "/").rsplit("/", 1)[-1])
            else:
                inherited = None
            parent = entry.get("parentSessionId") or inherited or parent
        elif entry.get("type") in ("session_info", "session_meta"):
            project = entry.get("cwd") or project
        msg = agent.obj(entry.get("message"))
        if msg.get("role") != "assistant":
            continue
        u = agent.obj(msg.get("usage"))
        if not u:
            continue
        vendor = msg.get("provider")
        if name in ("pi", "dots") and (vendor == "dots") != (name == "dots"):
            continue
        session_id = entry.get("sessionId") or session
        stamp = msg.get("timestamp") or entry.get("timestamp")
        event = entry.get("message_id") or entry.get("id") or msg.get("id")
        if not event and name == "openclaw":
            event = msg.get("responseId") or msg.get("requestId")
        if not event:
            continue
        rd, wr = u.get("cacheRead"), u.get("cacheWrite")
        inp = sum_tokens(u.get("input"), rd, wr)
        row = normalized(name, session_id, event,
                         {"input": inp, "output": u.get("output"), "total": u.get("totalTokens"),
                          "cachedInput": rd, "cacheWrite": wr, "reasoning": u.get("reasoning", u.get("reasoningTokens"))},
                         msg.get("model"), stamp, project, vendor, parent)
        if row:
            yield add_reported_cost(row, agent.obj(u.get("cost")).get("total"))


def read_fork(name, path):
    parser = agent.codex_file(path, {}) if name in CODEX_FORKS else agent.claude_file(path)
    for row in parser:
        row["provider"] = name
        yield row
    if name not in ("workbuddy", "workbuddy-ai"):
        return
    for index, entry in agent.json_lines(path):
        data = agent.obj(entry.get("providerData"))
        u = agent.obj(data.get("rawUsage"))
        if not u:
            continue
        rd = max(agent.integer(u.get("cache_read_input_tokens")) or 0, agent.integer(u.get("prompt_cache_hit_tokens")) or 0,
                 agent.integer(agent.obj(u.get("prompt_tokens_details")).get("cached_tokens")) or 0)
        writes = u.get("cache_creation_input_tokens")
        inclusive, output = agent.integer(u.get("prompt_tokens")), u.get("completion_tokens")
        hits = rd if any(k in u for k in ("cache_read_input_tokens", "prompt_cache_hit_tokens", "prompt_tokens_details")) else None
        row = normalized(name, entry.get("sessionId") or path.stem, data.get("messageId") or entry.get("uuid") or str(index),
                         {"input": inclusive, "output": output, "cachedInput": hits, "cacheWrite": writes,
                          "reasoning": agent.obj(u.get("completion_tokens_details")).get("reasoning_tokens")},
                         data.get("model") or data.get("requestModelId"), entry.get("timestamp"), entry.get("cwd"))
        if row:
            yield row


def read_gemini(path):
    if path.suffix == ".jsonl":
        stream = (entry for _, entry in agent.json_lines(path))
        header = {}
    else:
        header = agent.json_object(path)
        stream = header.get("messages") or []
    session, project = header.get("sessionId"), header.get("projectHash")
    messages = {}
    for item in stream:
        if not isinstance(item, dict):
            continue
        metadata = agent.obj(item.get("$set"))
        session = metadata.get("sessionId") or item.get("sessionId") or session
        project = metadata.get("projectHash") or item.get("projectHash") or project
        ident = item.get("id")
        if not isinstance(ident, str) or not ident:
            continue
        kind = item.get("type")
        if kind and kind not in ("gemini", "message_update"):
            continue
        old = messages.get(ident, {})
        u = agent.obj(item.get("tokens"))
        messages[ident] = {"tokens": u or old.get("tokens"), "model": item.get("model") or old.get("model"),
                           "timestamp": item.get("timestamp") or old.get("timestamp")}

    for ident, item in messages.items():
        u = agent.obj(item.get("tokens"))
        # Gemini reports per-message totals. Cached content is already part of the prompt;
        # tool-use prompts are input, and reasoning is part of our inclusive output.
        row = normalized("gemini", session or path.stem, ident,
                         {"input": sum_tokens(u.get("input"), u.get("tool")), "cachedInput": u.get("cached"),
                          "output": sum_tokens(u.get("output"), u.get("thoughts")), "reasoning": u.get("thoughts"),
                          "total": u.get("total")},
                         item.get("model"), item.get("timestamp"), project, "google")
        if row:
            yield row


def read_kiro(path):
    if path.suffix == ".jsonl":
        yield from read_pi("kiro", path)
        return
    data = agent.json_object(path)
    state = agent.obj(data.get("session_state"))
    turns = agent.obj(state.get("conversation_metadata")).get("user_turn_metadatas") or []
    fallback_model = agent.obj(agent.obj(state.get("rts_model_state")).get("model_info")).get("model_id")
    for index, turn in enumerate(turns):
        if not isinstance(turn, dict):
            continue
        inp, hits, write = turn.get("input_tokens"), turn.get("cache_read_input_tokens", turn.get("cached_input_tokens")), turn.get("cache_creation_input_tokens")
        out, reasoning = turn.get("output_tokens"), turn.get("reasoning_output_tokens")
        row = normalized("kiro", data.get("session_id") or path.stem, turn.get("message_id") or str(index),
                         {"input": agent.token_sum(inp, hits, write), "output": agent.token_sum(out, reasoning),
                          "cachedInput": hits, "cacheWrite": write, "reasoning": reasoning},
                         turn.get("model_id") or fallback_model, turn.get("timestamp") or turn.get("created_at"))
        if row:
            yield row


def read_droid(path):
    data = agent.json_object(path)
    u = agent.obj(data.get("tokenUsage"))
    inp, hits, write = (u.get(k) for k in ("inputTokens", "cacheReadTokens", "cacheCreationTokens"))
    out, reason = u.get("outputTokens"), u.get("thinkingTokens")
    sess = data.get("sessionId") or (path.name[:-len(".settings.json")] if path.name.endswith(".settings.json") else path.parent.name)
    row = normalized("droid", sess, "session-meter", {"input": sum_tokens(inp, hits, write),
                     "output": sum_tokens(out, reason), "total": u.get("totalTokens"), "cachedInput": hits,
                     "cacheWrite": write, "reasoning": reason}, data.get("model"),
                     data.get("lastUpdatedAt") or path.stat().st_mtime, data.get("cwd"), data.get("providerLock"))
    if row:
        yield row


def read_craft(path):
    if path.suffix == ".json":
        header = agent.json_object(path)
    else:
        header = next((row for _, row in agent.json_lines(path)), {})
    u = agent.obj(header.get("tokenUsage"))
    session = header.get("id") or header.get("sdkSessionId") or path.parent.name
    hits, write = u.get("cacheReadTokens"), u.get("cacheCreationTokens")
    row = normalized("craft", session, "session-meter", {"input": sum_tokens(u.get("inputTokens"), hits, write),
                     "output": u.get("outputTokens"), "cachedInput": hits, "cacheWrite": write, "total": u.get("totalTokens")},
                     header.get("model") or header.get("modelId"), header.get("lastMessageAt") or header.get("lastUsedAt") or path.stat().st_mtime,
                     header.get("workingDirectory"))
    if row:
        yield add_reported_cost(row, u.get("costUsd", u.get("costUSD")))


def read_reasonix(path):
    u = agent.obj(agent.json_object(path).get("usage"))
    meta = agent.optional_object(Path(str(path)[:-len(".telemetry.json")] + ".meta"))
    hits = u.get("cacheHitTokens")
    if (prompt := agent.integer(u.get("promptTokens"))) is not None and (miss := agent.integer(u.get("cacheMissTokens"))) is not None and miss <= prompt:
        hits = prompt - miss
    row = normalized("reasonix", meta.get("sessionId") or path.name[:-len(".jsonl.telemetry.json")], "session-meter",
                     {"input": u.get("promptTokens"), "output": u.get("completionTokens"), "cachedInput": hits,
                      "cacheWrite": u.get("cacheWriteTokens"), "reasoning": u.get("reasoningTokens")},
                     meta.get("model"), meta.get("updated_at") or meta.get("created_at") or path.stat().st_mtime)
    if row:
        yield row


def muse_records(path):
    for _, entry in agent.json_lines(path):
        if entry.get("retained_frame") and isinstance(entry.get("children"), list):
            for child in entry["children"]:
                raw = agent.obj(child).get("record_json")
                if isinstance(raw, str):
                    try:
                        yield agent.obj(json.loads(raw))
                    except ValueError:
                        continue
        else:
            yield entry


def read_muse(path):
    runs = {}
    model = None
    session = path.parent.name
    parent = None
    segments = path.parts
    if "sessions" in segments:
        root_index = len(segments) - 1 - segments[::-1].index("sessions")
        relative = segments[root_index + 1:]
        if len(relative) > 2 and "subagent" in relative[1:-1]:
            parent = relative[0]
            if session == "subagent":
                session = path.parent.parent.name + ":subagent"
    for rec in muse_records(path):
        payload = agent.obj(rec.get("payload"))
        if rec.get("payload_type") == "run.model.configured":
            cfg = agent.obj(payload.get("record"))
            model = cfg.get("model_id") or model
            runs[agent.obj(cfg.get("run_stream")).get("id")] = model
            continue
        if rec.get("payload_type") != "runtime.session":
            continue
        event = agent.obj(payload.get("event"))
        u = agent.obj(event.get("record"))
        q = agent.obj(u.get("quantity"))
        if event.get("kind") != "goal_usage_attribution" or u.get("usage_family") != "provider" or q.get("reported") is not True:
            continue
        inp, out = q.get("input_tokens"), q.get("output_tokens")
        micros = agent.integer(rec.get("recorded_at"))
        row = normalized("muse", session, u.get("usage_id"), {"input": inp, "output": out,
                         "cachedInput": q.get("cached_tokens"), "reasoning": q.get("reasoning_tokens")},
                         runs.get(payload.get("run_id")) or model, micros / 1_000_000 if micros else None,
                         parent=parent)
        if row:
            yield row


def read_cline(path):
    data = agent.json_object(path)
    session = data.get("sessionId") or path.parent.name
    meta = agent.optional_object(path.parent / (session + ".json"))
    imported = agent.timestamp(agent.obj(agent.obj(meta.get("metadata")).get("importedFrom")).get("importedAt"))
    for i, msg in enumerate(data.get("messages") or ()):
        if msg.get("role") != "assistant":
            continue
        u = agent.obj(msg.get("metrics"))
        stamp = agent.timestamp(msg.get("ts") or msg.get("timestamp"))
        if imported and stamp and stamp <= imported:
            continue
        info = agent.obj(msg.get("modelInfo"))
        provider = info.get("provider")
        model = info.get("id") or meta.get("model")
        row = normalized("cline", session, msg.get("id") or str(i), {"input": u.get("inputTokens"), "output": u.get("outputTokens"),
                         "cachedInput": u.get("cacheReadTokens"), "cacheWrite": u.get("cacheWriteTokens"), "reasoning": u.get("reasoningTokenCount")},
                         model, stamp, meta.get("cwd"), provider)
        if row:
            free = isinstance(model, str) and model.startswith(("cline-free/", "cline-pass/"))
            yield add_reported_cost(row, u.get("cost", 0 if free else None))


def read_command(path):
    session, project = path.stem, None
    for _, item in agent.json_lines(path):
        if item.get("type") == "session":
            session, project = item.get("id") or session, item.get("cwd")
            continue
        u = agent.obj(item.get("usage"))
        if item.get("type") != "message" or not u:
            continue
        row = normalized("command-code", session, item.get("id"), {"input": u.get("inputTokens"), "output": u.get("outputTokens"),
                         "cachedInput": u.get("cacheReadTokens"), "cacheWrite": u.get("cacheWriteTokens")}, item.get("model"), item.get("timestamp"), project)
        if row:
            yield row


def read_dsh(path):
    session, parent, project, model = path.parent.name, None, None, None
    seeded, seed_length, last_inherited = False, None, 0
    events = []
    for line, entry in agent.json_lines(path):
        data = agent.obj(entry.get("data"))
        kind = entry.get("type")
        if kind in ("session", "session/start"):
            session = entry.get("id") or data.get("id") or data.get("sessionId") or session
            source = data.get("parentSession")
            parent = source.get("id") if isinstance(source, dict) else source
            project = data.get("cwd") or entry.get("cwd")
            seeded = entry.get("isSeeded") or data.get("isSeeded")
            seed_length = agent.integer(entry.get("seedLength", data.get("seedLength")))
        elif kind == "session/end-seed" and data.get("inherited") is True:
            last_inherited = line
        elif kind == "request/header":
            model = agent.obj(agent.obj(data.get("header")).get("config")).get("model") or model
        elif kind in ("assistant/message", "message/assistant"):
            msg = agent.obj(data.get("message"))
            u = agent.obj(data.get("usage") or entry.get("usage"))
            stamp = entry.get("time") or entry.get("timestamp") or data.get("time") or data.get("timestamp")
            mid = msg.get("id")
            seq = agent.integer(entry.get("seq"))
            if u and stamp:
                events.append((line, seq, mid, agent.obj(msg.get("source")).get("model") or data.get("model") or model, stamp, u))
    if seeded and not last_inherited and seed_length is None:
        return
    for line, seq, mid, routed, stamp, u in events:
        if line <= last_inherited or seed_length is not None and (seq is None or seq < seed_length):
            continue
        rd, wr, output, reasoning = (u.get(k) for k in ("cacheReadTokens", "cacheWriteTokens", "outputTokens", "reasoningTokens"))
        row = normalized("dsh", session, mid or ("seq:" + str(seq) if seq is not None else "line:" + str(line)),
                         {"input": sum_tokens(u.get("inputTokens"), rd, wr), "output": sum_tokens(output, reasoning),
                          "cachedInput": rd, "cacheWrite": wr, "reasoning": reasoning}, routed, stamp, project, parent=parent)
        if row:
            yield row


TOOLS.add("dsh")
ROOTS["dsh"] = (".dsh", "DSH_HOME")
PATTERNS["dsh"] = ("sessions/**/session*.jsonl", "sessions/**/session*.jsonl.zstd")
EXES["dsh"] = ("dsh",)
READERS = {"gemini": read_gemini, "kiro": read_kiro, "droid": read_droid, "craft": read_craft, "reasonix": read_reasonix,
           "muse": read_muse, "cline": read_cline, "command-code": read_command, "dsh": read_dsh, "lmstudio": lmstudio_reader.read}


def scan(name, home, environment, override=None):
    paths = paths_for(name, home, environment, override)
    output = {}
    failed = 0
    if name == "dsh":
        paths = latest_dsh_paths(paths)
    sessions = pi_session_aliases(paths) if name in PI_SOURCES and len(paths) > 1 else {}
    def batches():
        for at in range(0, len(paths), 32):
            files = paths[at:at + 32]
            yield from zip(files, agent.rust_transcripts(name, files) or [None] * len(files))

    for path, native in batches():
        try:
            if native is not None:
                entries = native["records"]
                for row in entries:
                    if (parent := sessions.get(row.pop("parentLog", None))) and parent != row["conversationID"]:
                        row["parentConversationID"] = parent
            elif name in CODEX_FORKS or name in CLAUDE_FORKS:
                entries = read_fork(name, path)
            elif name in PI_SOURCES:
                entries = read_pi(name, path, sessions)
            else:
                entries = READERS[name](path)
            for row in entries:
                if row:
                    key = row["eventID"] if name in ("lmstudio", "muse") else (row["conversationID"], row["eventID"])
                    prior = output.get(key)
                    if prior is None or prefers_row(name, row, prior):
                        output[key] = row
        except (OSError, ValueError, sqlite3.Error, TypeError, KeyError):
            failed += 1
    result = list(output.values())
    if name in PI_SOURCES:
        result = exclude_inherited_pi(result)
    return result, len(paths), failed, None


def prefers_row(name, row, prior):
    if name == "lmstudio":
        def quality(item):
            return (item["conversationID"] != item["eventID"], "parentConversationID" in item,
                    len(item["tokens"]), "model" in item, "timestamp" in item)
        return quality(row) > quality(prior)
    if name == "muse":
        return "parentConversationID" not in row and "parentConversationID" in prior
    if name in ("droid", "craft", "reasonix"):
        def size(item):
            tokens = item["tokens"]
            return max(tokens.get("total", 0), tokens.get("input", 0) + tokens.get("output", 0))
        return (size(row), row.get("timestamp", "")) >= (size(prior), prior.get("timestamp", ""))
    return True


def latest_dsh_paths(paths):
    selected = {}
    for path in paths:
        match = re.fullmatch(r"session(?:\.v(\d+))?\.jsonl(?:\.zstd)?", path.name)
        if not match:
            continue
        rank = (path.stat().st_mtime_ns, int(match[1] or 0), path.suffix == ".zstd")
        if path.parent not in selected or rank > selected[path.parent][0]:
            selected[path.parent] = (rank, path)
    return sorted(path for _, path in selected.values())


def pi_session_aliases(paths):
    aliases = {}
    for path in paths:
        try:
            with path.open("rb") as stream:
                item = agent.obj(json.loads(stream.readline(1_048_577)))
            session = item.get("id")
            if item.get("type") == "session" and isinstance(session, str) and session:
                aliases.setdefault(path.name, set()).add(session)
        except (OSError, ValueError):
            continue
    return {path: next(iter(ids)) for path, ids in aliases.items() if len(ids) == 1}


def exclude_inherited_pi(rows):
    parents = {row["conversationID"]: row["parentConversationID"] for row in rows if "parentConversationID" in row}
    events = {(row["conversationID"], row["eventID"]) for row in rows}
    result = []
    for row in rows:
        visit = row["conversationID"]
        seen = {visit}
        inherited = False
        while (parent := parents.get(visit)) and parent not in seen:
            if (parent, row["eventID"]) in events:
                inherited = True
                break
            seen.add(parent)
            visit = parent
        if not inherited:
            result.append(row)
    return result
