#[path = "cursor_hooks.rs"]
mod cursor_hooks;
#[path = "cursor_ide.rs"]
mod cursor_ide;
pub use cursor_hooks::{
    command as cursor_command, local_setting as cursor_setting, record_stdin as record_cursor_hook,
};
pub use cursor_ide::inventory as cursor_inventory;
#[path = "antigravity.rs"]
mod antigravity;
#[path = "session_metadata.rs"]
mod session_metadata;
pub use session_metadata::{CodexHistory, codex_history};
#[path = "log_discovery.rs"]
mod discovery;
#[path = "grok_cursor.rs"]
mod grok_cursor;
pub use antigravity::{Summary, summaries as antigravity_summaries};
#[path = "scan_logs.rs"]
mod scan;
use crate::store::{Tokens, wire_date};
use crate::transcript::{Usage, count, lines, stamp, string, timestamp, token_sum, valid};
pub use discovery::InstallationDiscovery;
pub(crate) use scan::collect as collect_files;
pub use scan::scan_logs;
use serde_json::Value;
use std::collections::HashMap;
use std::fs::File;
use std::io::{self, BufRead, BufReader};
use std::path::Path;

pub fn read(provider: &str, path: &Path) -> io::Result<Vec<Usage>> {
    match provider {
        "cursor-hook-file" => cursor_hooks::captured(path),
        "cursor-hook-log" => cursor_hooks::log(path),
        "opencode-message" => session_metadata::opencode_message(path),
        "antigravity" | "antigravity-native" => {
            antigravity::read(path, provider.ends_with("-native"))
        }
        "grok-ledger"
        | "grok-ledger-native"
        | "grok-updates"
        | "grok-updates-native"
        | "grok-capture"
        | "grok-capture-native" => grok_cursor::grok(path, provider),
        "cursor" | "cursor-native" => grok_cursor::cursor(path, provider.ends_with("-native")),
        "acode" => codex_fork("acode", path),
        "every-code" => codex_fork("every-code", path),
        "codebuddy" => claude_fork("codebuddy", path),
        "workbuddy" => claude_fork("workbuddy", path),
        "workbuddy-ai" => claude_fork("workbuddy-ai", path),
        "pi" => pi("pi", path),
        "dots" => pi("dots", path),
        "omp" => pi("omp", path),
        "omo" => pi("omo", path),
        "prime-agent" => pi("prime-agent", path),
        "deepai" => pi("deepai", path),
        "minimax-code" => pi("minimax-code", path),
        "openclaw" => pi("openclaw", path),
        "command-code" => command(path),
        "gemini" => gemini(path),
        "droid" => droid(path),
        "kiro" => kiro(path),
        "craft" => craft(path),
        "reasonix" => reasonix(path),
        "muse" => muse(path),
        "cline" => cline(path),
        "dsh" => dsh(path),
        "lmstudio" => crate::lmstudio::read(path),
        _ => Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Unknown transcript format.",
        )),
    }
}

fn basename(path: &Path) -> &str {
    path.file_stem()
        .and_then(|name| name.to_str())
        .unwrap_or("")
}

fn folder(path: &Path) -> &str {
    path.parent()
        .and_then(Path::file_name)
        .and_then(|name| name.to_str())
        .unwrap_or("")
}

fn object(path: &Path) -> io::Result<Value> {
    serde_json::from_reader(BufReader::new(File::open(path)?)).map_err(io::Error::other)
}

fn updated_at(path: &Path) -> Option<String> {
    let changed: crate::store::Stamp = path.metadata().ok()?.modified().ok()?.into();
    Some(wire_date(changed, false, false))
}

fn cost(field: &Value) -> Option<f64> {
    field
        .as_f64()
        .filter(|cost| cost.is_finite() && *cost >= 0.0)
}

pub(crate) fn push(rows: &mut Vec<Usage>, row: Usage) {
    if !row.thread.is_empty()
        && !row.event.is_empty()
        && row.tokens.positive()
        && valid(&row.tokens)
    {
        rows.push(row);
    }
}

fn codex_fork(provider: &'static str, path: &Path) -> io::Result<Vec<Usage>> {
    let mut rows = crate::codex::read(path)?.records;
    for row in &mut rows {
        row.provider = provider;
    }
    Ok(rows)
}

fn claude_fork(provider: &'static str, path: &Path) -> io::Result<Vec<Usage>> {
    let mut rows = crate::claude::read(path)?.records;
    for row in &mut rows {
        row.provider = provider;
    }
    if provider == "codebuddy" {
        return Ok(rows);
    }
    lines(path, |index, entry| {
        let data = &entry["providerData"];
        let usage = &data["rawUsage"];
        let checked = [
            "cache_read_input_tokens",
            "prompt_cache_hit_tokens",
            "prompt_tokens_details",
        ];
        let hits = checked.iter().any(|key| usage.get(key).is_some()).then(|| {
            [
                count(&usage["cache_read_input_tokens"]).unwrap_or(0),
                count(&usage["prompt_cache_hit_tokens"]).unwrap_or(0),
                count(&usage["prompt_tokens_details"]["cached_tokens"]).unwrap_or(0),
            ]
            .into_iter()
            .max()
            .unwrap_or(0)
        });
        push(
            &mut rows,
            Usage {
                provider,
                thread: string(&entry, "sessionId").unwrap_or_else(|| basename(path).to_owned()),
                event: string(data, "messageId")
                    .or_else(|| string(&entry, "uuid"))
                    .unwrap_or_else(|| index.to_string()),
                model: string(data, "model").or_else(|| string(data, "requestModelId")),
                project: string(&entry, "cwd"),
                timestamp: timestamp(&entry["timestamp"]),
                tokens: Tokens {
                    input: count(&usage["prompt_tokens"]),
                    output: count(&usage["completion_tokens"]),
                    cached_input: hits,
                    cache_write: count(&usage["cache_creation_input_tokens"]),
                    reasoning: count(&usage["completion_tokens_details"]["reasoning_tokens"]),
                    ..Tokens::default()
                },
                ..Usage::default()
            },
        );
    })?;
    Ok(rows)
}

fn pi(provider: &'static str, path: &Path) -> io::Result<Vec<Usage>> {
    let default_id = if provider == "minimax-code" {
        folder(path)
    } else {
        basename(path)
    };
    let mut session = default_id.to_owned();
    let mut project = None;
    let mut parent = None;
    let mut parent_log = None;
    let mut rows = Vec::new();
    lines(path, |_, entry| {
        match entry["type"].as_str() {
            Some("session") => {
                if let Some(id) = string(&entry, "id") {
                    session = id;
                }
                project = string(&entry, "cwd");
                if let Some(id) = string(&entry, "parentSessionId") {
                    parent = Some(id);
                    parent_log = None;
                } else if let Some(log) = string(&entry, "parentSession") {
                    parent_log = log.rsplit(['\\', '/']).next().map(str::to_owned);
                }
            }
            Some("session_info" | "session_meta") => {
                if let Some(cwd) = string(&entry, "cwd") {
                    project = Some(cwd);
                }
            }
            _ => {}
        }
        let message = &entry["message"];
        if message["role"].as_str() != Some("assistant") {
            return;
        }
        let usage = &message["usage"];
        let vendor = string(message, "provider");
        if matches!(provider, "pi" | "dots")
            && (vendor.as_deref() == Some("dots")) != (provider == "dots")
        {
            return;
        }
        let event = string(&entry, "message_id")
            .or_else(|| string(&entry, "id"))
            .or_else(|| string(message, "id"));
        let event = event.or_else(|| {
            (provider == "openclaw")
                .then(|| string(message, "responseId").or_else(|| string(message, "requestId")))
                .flatten()
        });
        let Some(event) = event else { return };
        let thread = string(&entry, "sessionId").unwrap_or_else(|| session.clone());
        let cache = count(&usage["cacheRead"]);
        let write = count(&usage["cacheWrite"]);
        push(
            &mut rows,
            Usage {
                provider,
                parent: parent.as_ref().filter(|id| **id != thread).cloned(),
                parent_log: parent_log.clone(),
                thread,
                event,
                model: string(message, "model"),
                model_vendor: vendor,
                project: project.clone(),
                timestamp: timestamp(&message["timestamp"])
                    .or_else(|| timestamp(&entry["timestamp"])),
                reported_cost: cost(&usage["cost"]["total"]),
                tokens: Tokens {
                    input: token_sum(&[count(&usage["input"]), cache, write]),
                    output: count(&usage["output"]),
                    total: count(&usage["totalTokens"]),
                    cached_input: cache,
                    cache_write: write,
                    reasoning: count(usage.get("reasoning").unwrap_or(&usage["reasoningTokens"])),
                },
                ..Usage::default()
            },
        );
    })?;
    Ok(rows)
}

fn command(path: &Path) -> io::Result<Vec<Usage>> {
    let mut session = basename(path).to_owned();
    let mut project = None;
    let mut rows = Vec::new();
    lines(path, |_, item| match item["type"].as_str() {
        Some("session") => {
            session = string(&item, "id").unwrap_or_else(|| session.clone());
            project = string(&item, "cwd");
        }
        Some("message") => {
            let Some(event) = string(&item, "id") else {
                return;
            };
            let usage = &item["usage"];
            push(
                &mut rows,
                Usage {
                    provider: "command-code",
                    thread: session.clone(),
                    event,
                    project: project.clone(),
                    model: string(&item, "model"),
                    timestamp: timestamp(&item["timestamp"]),
                    tokens: Tokens {
                        input: count(&usage["inputTokens"]),
                        output: count(&usage["outputTokens"]),
                        cached_input: count(&usage["cacheReadTokens"]),
                        cache_write: count(&usage["cacheWriteTokens"]),
                        ..Tokens::default()
                    },
                    ..Usage::default()
                },
            );
        }
        _ => {}
    })?;
    Ok(rows)
}

fn gemini(path: &Path) -> io::Result<Vec<Usage>> {
    #[derive(Default)]
    struct Message {
        usage: Value,
        model: Option<String>,
        timestamp: Option<String>,
    }
    let jsonl = path.extension().is_some_and(|ext| ext == "jsonl");
    let header = if jsonl { Value::Null } else { object(path)? };
    let mut session = string(&header, "sessionId");
    let mut project = string(&header, "projectHash");
    let mut messages = HashMap::<String, Message>::new();
    let mut consume = |mut item: Value| {
        let meta = &item["$set"];
        if let Some(id) = string(meta, "sessionId").or_else(|| string(&item, "sessionId")) {
            session = Some(id);
        }
        if let Some(path) = string(meta, "projectHash").or_else(|| string(&item, "projectHash")) {
            project = Some(path);
        }
        let Some(id) = string(&item, "id") else {
            return;
        };
        if item["type"]
            .as_str()
            .is_some_and(|kind| !matches!(kind, "" | "gemini" | "message_update"))
        {
            return;
        }
        let latest = messages.entry(id).or_default();
        if let Some(model) = string(&item, "model") {
            latest.model = Some(model);
        }
        if let Some(at) = timestamp(&item["timestamp"]) {
            latest.timestamp = Some(at);
        }
        if item["tokens"]
            .as_object()
            .is_some_and(|usage| !usage.is_empty())
        {
            latest.usage = item["tokens"].take();
        }
    };
    if jsonl {
        lines(path, |_, item| consume(item))?;
    } else if let Value::Object(mut header) = header
        && let Some(Value::Array(items)) = header.remove("messages")
    {
        for item in items {
            consume(item);
        }
    }
    let session = session.unwrap_or_else(|| basename(path).to_owned());
    let mut rows = Vec::new();
    for (event, item) in messages {
        let usage = item.usage;
        let reasoning = count(&usage["thoughts"]);
        push(
            &mut rows,
            Usage {
                provider: "gemini",
                thread: session.clone(),
                event,
                model: item.model,
                timestamp: item.timestamp,
                project: project.clone(),
                model_vendor: Some("google".into()),
                tokens: Tokens {
                    input: token_sum(&[count(&usage["input"]), count(&usage["tool"])]),
                    output: token_sum(&[count(&usage["output"]), reasoning]),
                    total: count(&usage["total"]),
                    cached_input: count(&usage["cached"]),
                    cache_write: None,
                    reasoning,
                },
                ..Usage::default()
            },
        );
    }
    rows.sort_unstable_by(|a, b| a.event.cmp(&b.event));
    Ok(rows)
}

fn droid(path: &Path) -> io::Result<Vec<Usage>> {
    let data = object(path)?;
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .and_then(|name| name.strip_suffix(".settings.json"));
    let usage = &data["tokenUsage"];
    let read = count(&usage["cacheReadTokens"]);
    let write = count(&usage["cacheCreationTokens"]);
    let reason = count(&usage["thinkingTokens"]);
    let mut rows = Vec::new();
    push(
        &mut rows,
        Usage {
            provider: "droid",
            thread: string(&data, "sessionId")
                .unwrap_or_else(|| name.unwrap_or_else(|| folder(path)).to_owned()),
            event: "session-meter".into(),
            model: string(&data, "model"),
            project: string(&data, "cwd"),
            model_vendor: string(&data, "providerLock"),
            timestamp: timestamp(&data["lastUpdatedAt"]).or_else(|| updated_at(path)),
            tokens: Tokens {
                input: token_sum(&[count(&usage["inputTokens"]), read, write]),
                output: token_sum(&[count(&usage["outputTokens"]), reason]),
                cached_input: read,
                cache_write: write,
                reasoning: reason,
                total: count(&usage["totalTokens"]),
            },
            ..Usage::default()
        },
    );
    Ok(rows)
}

fn kiro(path: &Path) -> io::Result<Vec<Usage>> {
    if path.extension().is_some_and(|ext| ext == "jsonl") {
        return pi("kiro", path);
    }
    let data = object(path)?;
    let session = string(&data, "session_id").unwrap_or_else(|| basename(path).to_owned());
    let state = &data["session_state"];
    let fallback = &state["rts_model_state"]["model_info"];
    let mut rows = Vec::new();
    if let Some(turns) = state["conversation_metadata"]["user_turn_metadatas"].as_array() {
        for (index, turn) in turns.iter().enumerate() {
            let cache = count(
                turn.get("cache_read_input_tokens")
                    .unwrap_or(&turn["cached_input_tokens"]),
            );
            let write = count(&turn["cache_creation_input_tokens"]);
            let reason = count(&turn["reasoning_output_tokens"]);
            push(
                &mut rows,
                Usage {
                    provider: "kiro",
                    thread: session.clone(),
                    event: string(turn, "message_id").unwrap_or_else(|| index.to_string()),
                    model: string(turn, "model_id").or_else(|| string(fallback, "model_id")),
                    timestamp: timestamp(&turn["timestamp"])
                        .or_else(|| timestamp(&turn["created_at"])),
                    tokens: Tokens {
                        input: token_sum(&[count(&turn["input_tokens"]), cache, write]),
                        output: token_sum(&[count(&turn["output_tokens"]), reason]),
                        cached_input: cache,
                        cache_write: write,
                        reasoning: reason,
                        ..Tokens::default()
                    },
                    ..Usage::default()
                },
            );
        }
    }
    Ok(rows)
}

fn craft(path: &Path) -> io::Result<Vec<Usage>> {
    let mut header = Value::Null;
    if path.extension().is_some_and(|ext| ext == "json") {
        header = object(path)?;
    } else {
        for line in BufReader::new(File::open(path)?).split(b'\n') {
            if let Ok(value @ Value::Object(_)) = serde_json::from_slice(&line?) {
                header = value;
                break;
            }
        }
    }
    let used = &header["tokenUsage"];
    let cache = count(&used["cacheReadTokens"]);
    let write = count(&used["cacheCreationTokens"]);
    let mut rows = Vec::new();
    push(
        &mut rows,
        Usage {
            provider: "craft",
            thread: string(&header, "id")
                .or_else(|| string(&header, "sdkSessionId"))
                .unwrap_or_else(|| folder(path).to_owned()),
            event: "session-meter".into(),
            timestamp: timestamp(&header["lastMessageAt"])
                .or_else(|| timestamp(&header["lastUsedAt"]))
                .or_else(|| updated_at(path)),
            model: string(&header, "model").or_else(|| string(&header, "modelId")),
            project: string(&header, "workingDirectory"),
            reported_cost: cost(used.get("costUsd").unwrap_or(&used["costUSD"])),
            tokens: Tokens {
                input: token_sum(&[count(&used["inputTokens"]), cache, write]),
                output: count(&used["outputTokens"]),
                cached_input: cache,
                cache_write: write,
                total: count(&used["totalTokens"]),
                ..Tokens::default()
            },
            ..Usage::default()
        },
    );
    Ok(rows)
}

fn muse(path: &Path) -> io::Result<Vec<Usage>> {
    let mut session = folder(path).to_owned();
    let mut parent = None;
    let segments: Vec<_> = path.iter().collect();
    if let Some(root) = segments.iter().rposition(|part| *part == "sessions") {
        let relative = &segments[root + 1..];
        if relative.len() > 2
            && relative[1..relative.len() - 1]
                .iter()
                .any(|part| *part == "subagent")
        {
            parent = relative[0].to_str().map(str::to_owned);
            if session == "subagent" {
                session = format!("{}:subagent", path.parent().map(folder).unwrap_or(""));
            }
        }
    }
    let mut rows = Vec::new();
    let mut model = None;
    let mut runs = HashMap::new();
    let mut consume = |entry: &Value| {
        let payload = &entry["payload"];
        if entry["payload_type"].as_str() == Some("run.model.configured") {
            let config = &payload["record"];
            model = string(config, "model_id").or_else(|| model.take());
            runs.insert(string(&config["run_stream"], "id"), model.clone());
            return;
        }
        let event = &payload["event"];
        let used = &event["record"];
        let quantity = &used["quantity"];
        if entry["payload_type"].as_str() != Some("runtime.session")
            || event["kind"].as_str() != Some("goal_usage_attribution")
            || used["usage_family"].as_str() != Some("provider")
            || quantity["reported"].as_bool() != Some(true)
        {
            return;
        }
        let Some(id) = string(used, "usage_id") else {
            return;
        };
        let micros = count(&entry["recorded_at"]).filter(|micros| *micros > 0);
        push(
            &mut rows,
            Usage {
                provider: "muse",
                thread: session.clone(),
                event: id,
                parent: parent.as_ref().filter(|id| **id != session).cloned(),
                model: runs
                    .get(&string(payload, "run_id"))
                    .cloned()
                    .flatten()
                    .or_else(|| model.clone()),
                timestamp: micros
                    .and_then(|micros| chrono::DateTime::from_timestamp_micros(micros as i64))
                    .map(|at| wire_date(at, false, false)),
                tokens: Tokens {
                    input: count(&quantity["input_tokens"]),
                    output: count(&quantity["output_tokens"]),
                    cached_input: count(&quantity["cached_tokens"]),
                    reasoning: count(&quantity["reasoning_tokens"]),
                    ..Tokens::default()
                },
                ..Usage::default()
            },
        );
    };
    lines(path, |_, entry| {
        if let Some(children) = entry["children"]
            .as_array()
            .filter(|_| entry["retained_frame"].as_bool() == Some(true))
        {
            for child in children {
                if let Some(inner) = child["record_json"]
                    .as_str()
                    .and_then(|raw| serde_json::from_str(raw).ok())
                {
                    consume(&inner);
                }
            }
        } else {
            consume(&entry);
        }
    })?;
    Ok(rows)
}

fn dsh(path: &Path) -> io::Result<Vec<Usage>> {
    let mut session = folder(path).to_owned();
    let mut parent = None;
    let mut project = None;
    let mut model = None;
    let mut seeded = false;
    let mut seed_length = None;
    let mut inherited_until = 0;
    let mut events = Vec::new();
    lines(path, |index, entry| {
        let data = &entry["data"];
        match entry["type"].as_str() {
            Some("session" | "session/start") => {
                session = string(&entry, "id")
                    .or_else(|| string(data, "id"))
                    .or_else(|| string(data, "sessionId"))
                    .unwrap_or_else(|| session.clone());
                parent =
                    string(&data["parentSession"], "id").or_else(|| string(data, "parentSession"));
                project = string(data, "cwd").or_else(|| string(&entry, "cwd"));
                seeded = entry["isSeeded"].as_bool() == Some(true)
                    || data["isSeeded"].as_bool() == Some(true);
                seed_length = count(entry.get("seedLength").unwrap_or(&data["seedLength"]));
            }
            Some("session/end-seed") if data["inherited"].as_bool() == Some(true) => {
                inherited_until = index
            }
            Some("request/header") => {
                model = string(&data["header"]["config"], "model").or_else(|| model.take())
            }
            Some("assistant/message" | "message/assistant") => {
                let used = data
                    .get("usage")
                    .and_then(Value::as_object)
                    .filter(|usage| !usage.is_empty())
                    .map(|_| &data["usage"])
                    .unwrap_or(&entry["usage"]);
                let time = [
                    &entry["time"],
                    &entry["timestamp"],
                    &data["time"],
                    &data["timestamp"],
                ]
                .into_iter()
                .find_map(timestamp);
                let Some(time) = time else { return };
                let message = &data["message"];
                let seq = count(&entry["seq"]);
                let event = string(message, "id").unwrap_or_else(|| {
                    seq.map_or_else(|| format!("line:{index}"), |seq| format!("seq:{seq}"))
                });
                let model = string(&message["source"], "model")
                    .or_else(|| string(data, "model"))
                    .or_else(|| model.clone());
                let cache = count(&used["cacheReadTokens"]);
                let write = count(&used["cacheWriteTokens"]);
                let reasoning = count(&used["reasoningTokens"]);
                let tokens = Tokens {
                    input: token_sum(&[count(&used["inputTokens"]), cache, write]),
                    output: token_sum(&[count(&used["outputTokens"]), reasoning]),
                    cached_input: cache,
                    cache_write: write,
                    reasoning,
                    ..Tokens::default()
                };
                events.push((index, seq, event, model, time, tokens));
            }
            _ => {}
        }
    })?;
    let mut rows = Vec::new();
    if seeded && inherited_until == 0 && seed_length.is_none() {
        return Ok(rows);
    }
    for (index, seq, event, model, time, tokens) in events {
        if index <= inherited_until
            || seed_length.is_some_and(|seed| seq.is_none_or(|seq| seq < seed))
        {
            continue;
        }
        push(
            &mut rows,
            Usage {
                provider: "dsh",
                thread: session.clone(),
                event,
                project: project.clone(),
                model,
                parent: parent.as_ref().filter(|id| **id != session).cloned(),
                timestamp: Some(time),
                tokens,
                ..Usage::default()
            },
        );
    }
    Ok(rows)
}

fn reasonix(path: &Path) -> io::Result<Vec<Usage>> {
    let data = object(path)?;
    let usage = &data["usage"];
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("");
    let meta = path.with_file_name(format!(
        "{}.meta",
        name.strip_suffix(".telemetry.json").unwrap_or(name)
    ));
    let meta = object(&meta).unwrap_or(Value::Null);
    let input = count(&usage["promptTokens"]);
    let cache = input
        .zip(count(&usage["cacheMissTokens"]))
        .and_then(|(input, miss)| input.checked_sub(miss))
        .or_else(|| count(&usage["cacheHitTokens"]));
    let mut rows = Vec::new();
    push(
        &mut rows,
        Usage {
            provider: "reasonix",
            thread: string(&meta, "sessionId").unwrap_or_else(|| {
                name.strip_suffix(".jsonl.telemetry.json")
                    .unwrap_or(name)
                    .to_owned()
            }),
            event: "session-meter".into(),
            model: string(&meta, "model"),
            timestamp: timestamp(&meta["updated_at"])
                .or_else(|| timestamp(&meta["created_at"]))
                .or_else(|| updated_at(path)),
            tokens: Tokens {
                input,
                cached_input: cache,
                output: count(&usage["completionTokens"]),
                cache_write: count(&usage["cacheWriteTokens"]),
                reasoning: count(&usage["reasoningTokens"]),
                ..Tokens::default()
            },
            ..Usage::default()
        },
    );
    Ok(rows)
}

fn cline(path: &Path) -> io::Result<Vec<Usage>> {
    let data = object(path)?;
    let session = string(&data, "sessionId").unwrap_or_else(|| folder(path).to_owned());
    // Session IDs are part of the file's metadata. Only resolve a sibling path.
    let meta = if session.is_empty() || session.contains(['/', '\\']) {
        Value::Null
    } else {
        object(&path.with_file_name(format!("{session}.json"))).unwrap_or(Value::Null)
    };
    let imported = stamp(&meta["metadata"]["importedFrom"]["importedAt"]);
    let mut rows = Vec::new();
    if let Some(messages) = data["messages"].as_array() {
        for (index, message) in messages.iter().enumerate() {
            if message["role"].as_str() != Some("assistant") {
                continue;
            }
            let time = stamp(&message["ts"]).or_else(|| stamp(&message["timestamp"]));
            if imported
                .zip(time)
                .is_some_and(|(imported, time)| time <= imported)
            {
                continue;
            }
            let used = &message["metrics"];
            let info = &message["modelInfo"];
            let model = string(info, "id").or_else(|| string(&meta, "model"));
            let free = model
                .as_deref()
                .is_some_and(|id| id.starts_with("cline-free/") || id.starts_with("cline-pass/"));
            push(
                &mut rows,
                Usage {
                    provider: "cline",
                    thread: session.clone(),
                    event: string(message, "id").unwrap_or_else(|| index.to_string()),
                    timestamp: time.map(|time| wire_date(time, false, false)),
                    project: string(&meta, "cwd"),
                    model_vendor: string(info, "provider"),
                    model,
                    reported_cost: cost(&used["cost"])
                        .or_else(|| (used.get("cost").is_none() && free).then_some(0.0)),
                    tokens: Tokens {
                        input: count(&used["inputTokens"]),
                        output: count(&used["outputTokens"]),
                        cached_input: count(&used["cacheReadTokens"]),
                        cache_write: count(&used["cacheWriteTokens"]),
                        reasoning: count(&used["reasoningTokenCount"]),
                        ..Tokens::default()
                    },
                    ..Usage::default()
                },
            );
        }
    }
    Ok(rows)
}
