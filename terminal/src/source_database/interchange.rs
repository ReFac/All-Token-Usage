use super::{first, identifier, metadata_time, usage};
use crate::transcript::{Usage, count, lines};
use serde_json::{Value, json};
use std::io;
use std::path::Path;

fn object(value: &Value) -> Value {
    if value.is_object() {
        return value.clone();
    }
    value
        .as_str()
        .and_then(|s| serde_json::from_str(s).ok())
        .unwrap_or(Value::Null)
}
fn document(path: &Path) -> io::Result<Value> {
    let bytes = std::fs::read(path)?;
    serde_json::from_slice(bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(&bytes))
        .map_err(io::Error::other)
}
pub(super) fn extension(name: &'static str, path: &Path) -> io::Result<Vec<Usage>> {
    let data = document(path)?;
    let list = data
        .as_array()
        .ok_or_else(|| io::Error::other("Unrecognized extension task log"))?;
    let mut rows = Vec::new();
    let session = path
        .parent()
        .and_then(Path::file_name)
        .and_then(|s| s.to_str());
    for msg in list {
        if !matches!(
            msg["say"].as_str(),
            Some("api_req_started" | "api_req_deleted")
        ) {
            continue;
        }
        let info = object(&msg["text"]);
        let stamp = &msg["ts"];
        if metadata_time(stamp).is_none() {
            continue;
        }
        let event = if let Some(text) = stamp.as_str() {
            format!("request:{text}")
        } else {
            format!("request:{stamp}")
        };
        rows.extend(usage(name,&json!({"session":session,"event":event,"stamp":stamp,"inp":info["tokensIn"],"out":info["tokensOut"],
            "cached":info["cacheReads"],"written":info["cacheWrites"],"reasoning":info["reasoningTokens"],"model":first(&info,&["modelId","model","apiModelId"])}),true));
    }
    Ok(rows)
}
pub(super) fn kiro_model(s: Option<String>) -> Option<String> {
    s.map(|s| s.trim().to_owned()).filter(|m| {
        !m.is_empty()
            && !["agent", "auto", "unknown"]
                .iter()
                .any(|v| m.eq_ignore_ascii_case(v))
    })
}
pub(super) fn kiro(path: &Path) -> io::Result<Vec<Usage>> {
    let mut rows = Vec::new();
    if path
        .extension()
        .is_some_and(|s| s.eq_ignore_ascii_case("jsonl"))
    {
        let meta = document(&path.with_file_name("session.json")).unwrap_or_default();
        let session = identifier(&meta["id"]).or_else(|| {
            path.parent()?
                .file_name()?
                .to_str()
                .map(|s| s.strip_prefix("sess_").unwrap_or(s).to_owned())
        });
        lines(path, |_, msg| {
            let p = &msg["payload"];
            if !matches!(p["type"].as_str(), Some("turn_end" | "usage_summary")) {
                return;
            }
            let u = object(&p["usage"]);
            let u = if u.as_object().is_some_and(|v| !v.is_empty()) {
                &u
            } else {
                p
            };
            let event = identifier(&p["executionId"]).or_else(|| identifier(&msg["id"]));
            rows.extend(usage("kiro",&json!({"session":session,"event":event,"model":p["modelId"].as_str().or(meta["modelId"].as_str()),
                "inp":first(u,&["inputTokenCount","input_tokens","inputTokens"]),"out":first(u,&["outputTokenCount","output_tokens","outputTokens"]),"stamp":msg["timestamp"]}),false));
        })?;
    } else {
        let data = document(path)?;
        let state = &data["session_state"];
        let model = first(
            &state["rts_model_state"]["model_info"],
            &["model_id", "model_name"],
        );
        let session = identifier(&data["session_id"])
            .or_else(|| path.file_stem()?.to_str().map(str::to_owned));
        if let Some(turns) = state["conversation_metadata"]["user_turn_metadatas"].as_array() {
            for t in turns {
                let event = identifier(&t["request_id"])
                    .or_else(|| {
                        Some(format!(
                            "{}:{}",
                            session.as_deref()?,
                            identifier(first(&t["loop_id"], &["rand", "seed"]))?
                        ))
                    })
                    .or_else(|| identifier(&t["message_ids"][0]));
                rows.extend(usage("kiro",&json!({"session":session,"event":event,"inp":t["input_token_count"],"out":t["output_token_count"],
                    "model":t["model_id"].as_str().or(model.as_str()),"stamp":first(t,&["request_start_timestamp_ms","start_timestamp","end_timestamp"])}),false));
            }
        }
    }
    for row in &mut rows {
        row.model = kiro_model(row.model.take());
    }
    Ok(rows)
}

fn attributes(raw: &Value) -> serde_json::Map<String, Value> {
    if let Some(obj) = raw.as_object() {
        return obj.clone();
    }
    raw.as_array()
        .into_iter()
        .flatten()
        .filter_map(|v| {
            Some((
                v["key"].as_str()?.to_owned(),
                first(&v["value"], &["stringValue", "intValue", "doubleValue"]).clone(),
            ))
        })
        .collect()
}
fn parse_otel(data: &Value, parent: &serde_json::Map<String, Value>, rows: &mut Vec<Usage>) {
    if data.get("resourceSpans").is_some() || data.get("resourceLogs").is_some() {
        for env in ["resourceSpans", "resourceLogs"]
            .iter()
            .flat_map(|k| data[k].as_array().into_iter().flatten())
        {
            let resources = attributes(&env["resource"]["attributes"]);
            for scope in ["scopeSpans", "scopeLogs"]
                .iter()
                .flat_map(|k| env[k].as_array().into_iter().flatten())
            {
                for item in ["spans", "logRecords"]
                    .iter()
                    .flat_map(|k| scope[k].as_array().into_iter().flatten())
                {
                    parse_otel(item, &resources, rows);
                }
            }
        }
        return;
    }
    let mut attrs = parent.clone();
    attrs.extend(attributes(&data["attributes"]));
    let a = Value::Object(attrs);
    let cli = data["type"] == "span" || data.get("endTimeUnixNano").is_some();
    if a["gen_ai.operation.name"] != "chat"
        && !(cli
            && data["name"]
                .as_str()
                .is_some_and(|s| s.starts_with("chat ")))
    {
        return;
    }
    let session = first(
        &a,
        &[
            "gen_ai.conversation.id",
            "copilot_chat.session_id",
            "session.id",
        ],
    );
    let event = identifier(first(
        &a,
        &["gen_ai.response.id", "github.copilot.request.id"],
    ))
    .or_else(|| identifier(first(data, &["spanId", "id"])))
    .or_else(|| identifier(&data["spanContext"]["spanId"]));
    let end = first(data, &["endTime", "startTime", "hrTime", "hrTimeObserved"]);
    let stamp = match end.as_array() {
        Some(arr) if arr.len() == 2 => arr
            .first()
            .and_then(count)
            .zip(count(&arr[1]))
            .map(|(s, n)| json!(s as f64 + n as f64 / 1e9))
            .unwrap_or_default(),
        _ => end.clone(),
    };
    let stamp = if stamp.is_null() {
        count(first(
            data,
            &["endTimeUnixNano", "timeUnixNano", "startTimeUnixNano"],
        ))
        .map(|n| json!(n as f64 / 1e9))
        .unwrap_or_default()
    } else {
        stamp
    };
    let write = count(first(
        &a,
        &[
            "gen_ai.usage.cache_write.input_tokens",
            "gen_ai.usage.cache_creation.input_tokens",
            "gen_ai.usage.cache_write_input_tokens",
            "gen_ai.usage.cache_creation_input_tokens",
        ],
    ));
    let mut input = count(&a["gen_ai.usage.input_tokens"]);
    if !cli && let Some((n, w)) = input.zip(write) {
        input = n.checked_add(w);
    }
    if let Some(mut row) = usage(
        "copilot-chat",
        &json!({"session":session,"event":event,"stamp":stamp,"inp":input,"out":a["gen_ai.usage.output_tokens"],
        "cached":first(&a,&["gen_ai.usage.cache_read.input_tokens","gen_ai.usage.cache_read_input_tokens","gen_ai.usage.cached_input_tokens"]),"written":write,
        "reasoning":first(&a,&["gen_ai.usage.reasoning.output_tokens","gen_ai.usage.reasoning_tokens","gen_ai.usage.reasoning_output_tokens"]),
        "model":first(&a,&["gen_ai.response.model","gen_ai.request.model"])}),
        false,
    ) {
        row.source = Some(if cli {
            "copilot-cli-otel"
        } else {
            "copilot-chat-otel"
        });
        rows.push(row);
    }
}
pub(super) fn otel(path: &Path) -> io::Result<Vec<Usage>> {
    let mut rows = Vec::new();
    let env = serde_json::Map::new();
    if path
        .extension()
        .is_some_and(|s| s.eq_ignore_ascii_case("json"))
    {
        parse_otel(&document(path)?, &env, &mut rows);
    } else {
        lines(path, |_, data| parse_otel(&data, &env, &mut rows))?;
    }
    Ok(rows)
}
