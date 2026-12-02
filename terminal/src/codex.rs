use crate::store::Tokens;
use crate::transcript::{Rollout, Turn, Usage, count, string, timestamp, valid};
use regex::bytes::Regex;
use serde_json::Value;
use std::collections::HashMap;
use std::fs::File;
use std::io::{self, BufRead, BufReader};
use std::path::Path;
use std::sync::LazyLock;

struct Pending {
    thread: String,
    event: String,
    turn: Option<String>,
    model: Option<String>,
    stamp: Option<Value>,
    tokens: Tokens,
}

pub fn read(path: &Path) -> io::Result<Rollout> {
    let file = File::open(path)?;
    let capacity = 128 * 1024;
    if path
        .extension()
        .is_some_and(|extension| extension == "zst" || extension == "zstd")
    {
        return parse(BufReader::with_capacity(
            capacity,
            zstd::Decoder::new(file)?,
        ));
    }
    parse(BufReader::with_capacity(capacity, file))
}

fn parse(mut input: impl BufRead) -> io::Result<Rollout> {
    static UNMETERED: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(
        r#"^\{"timestamp":"[0-9TZ:+.\-]+",(?:"ordinal":[0-9]+,)?"type":(?:"(?:response_item|compacted|world_state|inter_agent_communication_metadata)"|"event_msg","payload":\{"type":"(?:item_completed|agent_message|user_message|agent_reasoning|exec_command_end|patch_apply_end)")"#
    ).unwrap()
    });
    let mut thread = None;
    let mut parent = None;
    let mut project = None;
    let mut vendor = None;
    let mut model = None;
    let mut turn = None;
    let mut models = HashMap::new();
    let mut automatic_review = false;
    let mut current_total: Option<Tokens> = None;
    let mut last_modern: Option<(Option<String>, Tokens, Tokens)> = None;
    let mut pending: Option<Pending> = None;
    let mut entries = Vec::new();
    let mut latest_turn = None;
    let mut line = Vec::new();

    loop {
        let available = input.fill_buf()?;
        if available.is_empty() {
            break;
        }
        if UNMETERED.is_match(&available[..available.len().min(256)]) {
            input.skip_until(b'\n')?;
            continue;
        }
        line.clear();
        input.read_until(b'\n', &mut line)?;
        let Ok(message) = serde_json::from_slice::<Value>(&line) else {
            continue;
        };
        let payload = &message["payload"];
        let stamp = message.get("timestamp").filter(|value| !value.is_null());
        match message["type"].as_str() {
            Some("session_meta") if thread.is_none() => {
                thread = string(payload, "id");
                let child = &payload["source"]["subagent"];
                let source = payload["thread_source"].as_str();
                if child.as_object().is_some_and(|object| !object.is_empty())
                    || matches!(source, Some("subagent" | "guardian_review"))
                {
                    parent = string(&child["thread_spawn"], "parent_thread_id")
                        .or_else(|| string(payload, "parent_thread_id"));
                    automatic_review = child["other"].as_str() == Some("guardian")
                        || source == Some("guardian_review");
                }
                project = string(payload, "cwd");
                vendor = string(payload, "model_provider");
                model = string(payload, "model");
            }
            Some("turn_context") => {
                turn = string(payload, "turn_id").or(turn);
                model = string(payload, "model").or(model);
                if let (Some(key), Some(value)) = (&turn, &model) {
                    models.insert(key.clone(), value.clone());
                }
            }
            Some("token_usage_record") => {
                let identity = string(payload, "thread_id").or_else(|| thread.clone());
                let counts = tokens(&payload["usage"]);
                let (Some(identity), Some(response)) = (identity, payload["response_id"].as_str())
                else {
                    continue;
                };
                if thread.as_ref().is_some_and(|id| *id != identity)
                    || !counts.positive()
                    || !valid(&counts)
                {
                    continue;
                }
                let current_turn = string(payload, "turn_id").or_else(|| turn.clone());
                last_modern = Some((
                    current_turn.clone(),
                    counts.clone(),
                    tokens(&payload["thread_token_usage"]),
                ));
                if let Some(older) = pending
                    .take()
                    .filter(|entry| entry.turn != current_turn || entry.tokens != counts)
                {
                    entries.push(older);
                }
                entries.push(Pending {
                    thread: identity,
                    event: format!("response:{response}"),
                    turn: current_turn,
                    model: model.clone(),
                    stamp: stamp.cloned(),
                    tokens: counts,
                });
                if let (Some((true, _)), Some(stamp)) = (&latest_turn, stamp) {
                    latest_turn = Some((true, stamp.clone()));
                }
            }
            Some("event_msg") => match payload["type"].as_str() {
                Some("task_started" | "turn_started") => {
                    turn = string(payload, "turn_id").or(turn);
                    if let Some(stamp) = stamp {
                        latest_turn = Some((true, stamp.clone()));
                    }
                }
                Some("task_complete" | "turn_completed" | "turn_aborted" | "turn_interrupted") => {
                    let matches = payload["turn_id"]
                        .as_str()
                        .zip(turn.as_deref())
                        .is_none_or(|(event, current)| event == current);
                    if matches && let Some(stamp) = stamp {
                        latest_turn = Some((false, stamp.clone()));
                    }
                }
                Some("token_count") if thread.is_some() => {
                    if let (Some((true, _)), Some(stamp)) = (&latest_turn, stamp) {
                        latest_turn = Some((true, stamp.clone()));
                    }
                    let info = &payload["info"];
                    let counts = tokens(&info["total_token_usage"]);
                    if !has_counts(&counts)
                        || current_total.as_ref() == Some(&counts)
                        || !valid(&counts)
                    {
                        continue;
                    }
                    let last = tokens(&info["last_token_usage"]);
                    let delta = match current_total.replace(counts.clone()) {
                        Some(previous) => difference(&counts, &previous),
                        None if has_counts(&last) => last,
                        None => counts.clone(),
                    };
                    if !delta.positive() || !valid(&delta) {
                        continue;
                    }
                    if last_modern
                        .take()
                        .is_some_and(|(id, response, model_total)| {
                            model_total == counts || (id == turn && response == delta)
                        })
                    {
                        continue;
                    }
                    if let Some(old) = pending.take() {
                        entries.push(old);
                    }
                    let amounts = fields(&counts)
                        .map(|value| value.map_or("-".into(), |value| value.to_string()))
                        .join(":");
                    let stamp_id = stamp.map_or_else(String::new, |value| {
                        value
                            .as_str()
                            .map_or_else(|| value.to_string(), str::to_owned)
                    });
                    pending = thread.clone().map(|thread| Pending {
                        thread,
                        event: format!("legacy:{stamp_id}:{amounts}"),
                        turn: turn.clone(),
                        model: model.clone(),
                        stamp: stamp.cloned(),
                        tokens: delta,
                    });
                }
                _ => {}
            },
            _ => {}
        }
    }

    entries.extend(pending);
    let records = entries
        .into_iter()
        .map(|row| Usage {
            provider: "codex",
            model: row
                .turn
                .as_ref()
                .and_then(|key| models.get(key))
                .cloned()
                .or(row.model),
            timestamp: row.stamp.as_ref().and_then(timestamp),
            event: row.event,
            tokens: row.tokens,
            parent: parent.as_ref().filter(|id| **id != row.thread).cloned(),
            thread: row.thread,
            project: project.clone(),
            model_vendor: vendor.clone(),
            is_automatic_review: automatic_review.then_some(true),
            ..Usage::default()
        })
        .collect();
    let turn = thread
        .zip(latest_turn)
        .and_then(|(thread, (running, stamp))| {
            Some(Turn {
                thread,
                parent,
                project,
                model,
                timestamp: timestamp(&stamp)?,
                running,
            })
        });
    Ok(Rollout { records, turn })
}

fn tokens(usage: &Value) -> Tokens {
    Tokens {
        input: count(&usage["input_tokens"]),
        output: count(&usage["output_tokens"]),
        total: count(&usage["total_tokens"]),
        cached_input: count(&usage["cached_input_tokens"]),
        cache_write: count(&usage["cache_write_input_tokens"]),
        reasoning: count(&usage["reasoning_output_tokens"]),
    }
}

fn fields(value: &Tokens) -> [Option<u64>; 6] {
    [
        value.input,
        value.output,
        value.total,
        value.cached_input,
        value.cache_write,
        value.reasoning,
    ]
}

fn has_counts(value: &Tokens) -> bool {
    fields(value).iter().any(Option::is_some)
}

fn difference(current: &Tokens, previous: &Tokens) -> Tokens {
    let before = fields(previous);
    let mut result = [None; 6];
    for (index, after) in fields(current).into_iter().enumerate() {
        if let (Some(before), Some(after)) = (before[index], after) {
            let Some(delta) = after.checked_sub(before) else {
                return Tokens::default();
            };
            result[index] = Some(delta);
        }
    }
    let [input, output, total, cached_input, cache_write, reasoning] = result;
    Tokens {
        input,
        output,
        total,
        cached_input,
        cache_write,
        reasoning,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reports_turn_lifecycle_and_deduplicates_matching_legacy_counters() {
        let prefix = concat!(
            "{\"type\":\"session_meta\",\"payload\":{\"id\":\"s\",\"cwd\":\"/tmp/sample\"}}\n",
            "{\"timestamp\":\"2026-12-01T10:00:00Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\",\"turn_id\":\"t\"}}\n",
            "{\"type\":\"token_usage_record\",\"payload\":{\"thread_id\":\"s\",\"turn_id\":\"t\",\"response_id\":\"r\",\"usage\":{\"output_tokens\":15},\"thread_token_usage\":{\"output_tokens\":15}}}\n",
            "{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"output_tokens\":15}}}}\n",
        );
        let result = parse(prefix.as_bytes()).unwrap();
        assert_eq!(result.records.len(), 1);
        assert_eq!(result.records[0].event, "response:r");
        assert!(result.turn.unwrap().running);
        let ended = format!(
            "{prefix}{}\n",
            r#"{"timestamp":"2026-12-01T10:00:20Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t"}}"#
        );
        assert!(!parse(ended.as_bytes()).unwrap().turn.unwrap().running);
    }
}
