use crate::store::{Stamp, Tokens, wire_date};
use crate::transcript::{Usage, count, lines, stamp, string, token_sum, valid};
use serde_json::Value;
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{self, BufReader};
use std::path::Path;

fn object(path: &Path) -> io::Result<Value> {
    let result: Value =
        serde_json::from_reader(BufReader::new(File::open(path)?)).map_err(io::Error::other)?;
    if result.is_object() {
        Ok(result)
    } else {
        Err(io::Error::other("Expected a capture object."))
    }
}

fn capture(path: &Path, native: bool, mut visit: impl FnMut(&Value)) -> io::Result<()> {
    if path
        .extension()
        .is_some_and(|ext| ext.eq_ignore_ascii_case("json"))
    {
        visit(&object(path)?);
    } else {
        let mut found = false;
        lines(path, |_, value| {
            found = true;
            visit(&value);
        })?;
        if !found
            && native
            && path.extension().is_none()
            && path.metadata()?.len() <= 1_048_576
            && let Ok(value) = object(path)
        {
            visit(&value);
        }
    }
    Ok(())
}

fn modified(path: &Path) -> Option<Stamp> {
    path.metadata().ok()?.modified().ok().map(Stamp::from)
}
fn file_name(path: &Path) -> &str {
    path.file_name().and_then(|v| v.to_str()).unwrap_or("")
}
fn first<'a>(value: &'a Value, keys: &[&str]) -> &'a Value {
    keys.iter()
        .find_map(|key| value.get(key).filter(|v| !v.is_null()))
        .unwrap_or(&Value::Null)
}
fn text(value: &Value, keys: &[&str]) -> Option<String> {
    first(value, keys)
        .as_str()
        .filter(|v| !v.is_empty())
        .map(str::to_owned)
}
fn model(candidate: &str) -> Option<String> {
    let name = candidate.trim();
    (!matches!(
        name.to_ascii_lowercase().as_str(),
        "" | "unknown" | "auto" | "auto balance" | "auto-balance" | "auto-fast" | "auto-fastest"
    ))
    .then(|| name.to_owned())
}

fn counts(value: &Value, inclusive: bool, native: bool) -> Option<Tokens> {
    let meter = |keys: &[&str]| count(first(value, keys));
    let raw_input = meter(&["inputTokens", "input_tokens"]);
    let hit = meter(&[
        "cachedReadTokens",
        "cacheReadInputTokens",
        "cacheReadTokens",
        "cache_read_input_tokens",
    ]);
    let write = meter(&[
        "cacheCreationTokens",
        "cacheCreationInputTokens",
        "cacheWriteTokens",
        "cache_creation_input_tokens",
    ]);
    let input = if inclusive {
        raw_input
    } else {
        raw_input.and_then(|n| token_sum(&[Some(n), hit, write]))
    };
    let tokens = Tokens {
        input,
        output: meter(&["outputTokens", "output_tokens"]),
        total: meter(&["totalTokens", "total_tokens"]),
        cached_input: hit,
        cache_write: write,
        reasoning: meter(&["reasoningTokens", "reasoning_tokens"]),
    };
    if native
        && [
            "inputTokens",
            "input_tokens",
            "outputTokens",
            "output_tokens",
            "totalTokens",
            "total_tokens",
            "cachedReadTokens",
            "cacheReadInputTokens",
            "cacheReadTokens",
            "cache_read_input_tokens",
            "cacheCreationTokens",
            "cacheCreationInputTokens",
            "cacheWriteTokens",
            "cache_creation_input_tokens",
            "reasoningTokens",
            "reasoning_tokens",
        ]
        .iter()
        .any(|key| value[*key].as_i64().is_some_and(|n| n < 0))
    {
        return None;
    }
    (valid(&tokens)
        && (tokens.positive() || native && tokens.measures().iter().any(Option::is_some)))
    .then_some(tokens)
}

#[derive(Default)]
struct Session {
    id: String,
    project: Option<String>,
    title: Option<String>,
    forked: Option<Stamp>,
}
impl Session {
    fn at(path: &Path, native: bool) -> Self {
        let dir = path.parent().unwrap_or(path);
        let group = dir.parent().unwrap_or(dir);
        let summary = object(&dir.join("summary.json")).unwrap_or(Value::Null);
        let project = string(&summary["info"], "cwd")
            .or_else(|| string(&summary, "cwd"))
            .or_else(|| {
                fs::read_to_string(group.join(".cwd"))
                    .ok()
                    .map(|s| s.trim().to_owned())
                    .filter(|s| !s.is_empty())
            })
            .or_else(|| {
                native
                    .then(|| {
                        percent_encoding::percent_decode_str(file_name(group))
                            .decode_utf8()
                            .ok()
                            .map(|s| s.into_owned())
                    })
                    .flatten()
            });
        Self {
            id: file_name(dir).into(),
            project,
            title: string(&summary, "session_summary"),
            forked: stamp(&summary["forked_at"]),
        }
    }
    fn owns(&self, at: Option<Stamp>) -> bool {
        self.forked
            .zip(at)
            .is_none_or(|(fork, event)| event >= fork)
    }
}

struct GrokEvent<'a> {
    session: &'a Session,
    id: String,
    timestamp: Option<Stamp>,
    inclusive: bool,
    native: bool,
}

impl GrokEvent<'_> {
    fn record(&self, suffix: &str, name: Option<String>, tokens: Tokens) -> Usage {
        Usage {
            provider: "grok",
            thread: self.session.id.clone(),
            event: format!("{}:{suffix}", self.id),
            model: name,
            tokens,
            timestamp: self.timestamp.map(|t| wire_date(t, false, false)),
            title: self.session.title.clone(),
            project: self.session.project.clone(),
            ..Usage::default()
        }
    }
    fn rows(&self, usage: &Value, breakdown: &Value, fallback: Option<&str>) -> Vec<Usage> {
        let mut rows = Vec::new();
        let breakdown = breakdown
            .as_object()
            .or_else(|| usage["modelUsage"].as_object());
        if let Some(models) = breakdown {
            for (name, values) in models {
                if let Some(tokens) = counts(values, self.inclusive, self.native) {
                    rows.push(self.record(&format!("model:{name}"), model(name), tokens));
                }
            }
        }
        let Some(total) = counts(usage, self.inclusive, self.native) else {
            return rows;
        };
        if rows.is_empty() {
            return vec![self.record("total", fallback.and_then(model), total)];
        }
        let remainder = |measure: fn(&Tokens) -> Option<u64>| {
            let known = rows
                .iter()
                .try_fold(0u64, |sum, r| sum.checked_add(measure(&r.tokens)?))?;
            measure(&total)?.checked_sub(known)
        };
        let Some(unassigned) =
            remainder(|t| t.total.or_else(|| t.input?.checked_add(t.output?))).filter(|n| *n > 0)
        else {
            return rows;
        };
        let remaining = Tokens {
            total: Some(unassigned),
            input: remainder(|t| t.input),
            output: remainder(|t| t.output),
            cached_input: remainder(|t| t.cached_input),
            cache_write: remainder(|t| t.cache_write),
            reasoning: remainder(|t| t.reasoning),
        };
        let remaining = if valid(&remaining) {
            remaining
        } else {
            Tokens {
                total: Some(unassigned),
                ..Tokens::default()
            }
        };
        rows.push(self.record("unassigned", None, remaining));
        rows
    }
}

fn turns(report: &Value, mut session: Session, native: bool) -> Vec<Usage> {
    if let Some(id) = string(report, "sessionId") {
        session.id = id;
    }
    let mut rows = Vec::new();
    if let Some(turns) = report["turns"]
        .as_array()
        .filter(|_| !session.id.is_empty())
    {
        for turn in turns {
            let Some(number) = count(&turn["turnNumber"]).filter(|n| *n > 0) else {
                continue;
            };
            let at = stamp(&turn["endedAt"]);
            if session.owns(at) {
                let event = GrokEvent {
                    session: &session,
                    id: format!("native-turn:{number}"),
                    timestamp: at,
                    inclusive: true,
                    native,
                };
                rows.extend(event.rows(turn, &Value::Null, None));
            }
        }
    }
    rows
}

pub fn grok(path: &Path, format: &str) -> io::Result<Vec<Usage>> {
    let native = format.ends_with("-native");
    let mode = format.strip_suffix("-native").unwrap_or(format);
    let mut rows = Vec::new();
    if mode == "grok-ledger"
        || native
            && file_name(path) == "usage.json"
            && path.with_file_name("summary.json").is_file()
    {
        return Ok(turns(&object(path)?, Session::at(path, native), native));
    }
    if mode == "grok-updates" {
        let session = Session::at(path, native);
        let mut turn = 0u64;
        lines(path, |_, line| {
            let params = &line["params"];
            let update = params
                .get("update")
                .filter(|v| v.is_object())
                .unwrap_or(&line);
            if update["sessionUpdate"] != "turn_completed" || !update["usage"].is_object() {
                return;
            }
            turn += 1;
            let meta = &params["_meta"];
            let at = stamp(meta.get("agentTimestampMs").unwrap_or(&line["timestamp"]));
            if params["sessionId"]
                .as_str()
                .is_some_and(|id| id != session.id)
                || !session.owns(at)
            {
                return;
            }
            let id = string(update, "prompt_id")
                .or_else(|| string(meta, "eventId"))
                .unwrap_or_else(|| format!("completed-{turn}"));
            let event = GrokEvent {
                session: &session,
                id: format!("native-update:{id}"),
                timestamp: at,
                inclusive: true,
                native,
            };
            rows.extend(event.rows(&update["usage"], &Value::Null, None));
        })?;
        return Ok(rows);
    }
    let mut projects = HashMap::new();
    let modified = modified(path);
    capture(path, native, |line| {
        if line["turns"].is_array() && line["sessionId"].is_string() {
            rows.extend(turns(line, Session::default(), native));
            return;
        }
        let Some(id) = text(line, &["sessionId", "session_id"]) else {
            return;
        };
        match line["type"].as_str() {
            Some("system") if line["subtype"] == "init" => {
                projects.insert(id, string(line, "cwd"));
            }
            Some("end" | "result" | "error") | None if line["usage"].is_object() => {
                let request = text(line, &["requestId", "request_id"])
                    .unwrap_or_else(|| format!("{}-{}", file_name(path), rows.len()));
                let session = Session {
                    project: projects.get(&id).cloned().flatten(),
                    id,
                    ..Session::default()
                };
                let event = GrokEvent {
                    session: &session,
                    id: format!("headless:{request}"),
                    timestamp: stamp(&line["timestamp"]).or(modified),
                    inclusive: false,
                    native,
                };
                rows.extend(event.rows(
                    &line["usage"],
                    &line["modelUsage"],
                    line["model"].as_str(),
                ));
            }
            _ => {}
        }
    })?;
    Ok(rows)
}

fn attributes(value: &Value) -> HashMap<&str, &Value> {
    value
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|field| {
            Some((
                field["key"].as_str()?,
                first(&field["value"], &["stringValue", "intValue"]),
            ))
        })
        .collect()
}
fn telemetry(log: &Value, source: &'static str, native: bool) -> Option<Usage> {
    if log["body"]["stringValue"] != "api_request" {
        return None;
    }
    let attrs = attributes(&log["attributes"]);
    let attr = |key| attrs.get(key).copied().unwrap_or(&Value::Null);
    let hit = count(attr("cursor.api.request.cache_read_tokens"))?;
    let write = count(attr("cursor.api.request.cache_creation_tokens"))?;
    let fresh = count(attr("cursor.api.request.input_tokens"))?;
    let input = token_sum(&[Some(fresh), Some(hit), Some(write)])?;
    let output = count(attr("cursor.api.request.output_tokens"))?;
    if !native && input == 0 && output == 0 {
        return None;
    }
    let name = attr("cursor.model.name")
        .as_str()
        .filter(|s| !s.is_empty())
        .and_then(|s| if native { Some(s.to_owned()) } else { model(s) })
        .filter(|s| {
            !matches!(
                s.to_ascii_lowercase().as_str(),
                "auto" | "thinking" | "pro" | "premium"
            )
        });
    let at = count(&log["timeUnixNano"])
        .filter(|n| *n > 0)
        .map(|n| Stamp::from_timestamp_nanos(n as i64));
    Some(Usage {
        provider: "cursor",
        thread: attr("cursor.conversation.id")
            .as_str()
            .filter(|s| !s.is_empty())?
            .into(),
        event: format!(
            "otel:{}",
            attr("cursor.event.id").as_str().filter(|s| !s.is_empty())?
        ),
        tokens: Tokens {
            input: Some(input),
            output: Some(output),
            cached_input: Some(hit),
            cache_write: Some(write),
            ..Tokens::default()
        },
        project: attr("cursor.project.name").as_str().map(str::to_owned),
        model: name,
        source: Some(source),
        timestamp: at.map(|t| wire_date(t, false, false)),
        ..Usage::default()
    })
}

fn resource_logs(resources: &[Value], native: bool, rows: &mut Vec<Usage>) {
    for resource in resources {
        let attrs = attributes(&resource["resource"]["attributes"]);
        if attrs.get("service.name").and_then(|v| v.as_str()) != Some("cursor") {
            continue;
        }
        let source = match attrs.get("cursor.surface").and_then(|v| v.as_str()) {
            Some("desktop") => "ide",
            Some("cli") => "cli",
            _ => continue,
        };
        for scope in resource["scopeLogs"].as_array().into_iter().flatten() {
            if scope["scope"]["name"] == "cursor.telemetry" {
                rows.extend(
                    scope["logRecords"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(|log| telemetry(log, source, native)),
                );
            }
        }
    }
}

#[derive(Default)]
struct CursorSession {
    project: Option<String>,
    model: Option<String>,
    subagents: bool,
}

pub fn cursor(path: &Path, native: bool) -> io::Result<Vec<Usage>> {
    let mut sessions = HashMap::<String, CursorSession>::new();
    let mut rows = Vec::new();
    let mut cli_rows = 0;
    let modified = modified(path);
    capture(path, native, |line| {
        if let Some(resources) = line["resourceLogs"].as_array() {
            resource_logs(resources, native, &mut rows);
            return;
        }
        let Some(id) = text(line, &["sessionId", "session_id"]) else {
            return;
        };
        match line["type"].as_str() {
            Some("system") if line["subtype"] == "init" => {
                sessions.insert(
                    id,
                    CursorSession {
                        project: string(line, "cwd"),
                        model: string(line, "model"),
                        subagents: false,
                    },
                );
            }
            Some("tool_call")
                if line["tool_call"].as_object().is_some_and(|fields| {
                    fields.keys().any(|key| {
                        let key = key.to_ascii_lowercase();
                        key.contains("tasktoolcall") || key.contains("subagent")
                    })
                }) =>
            {
                if !native || sessions.contains_key(&id) {
                    sessions.entry(id).or_default().subagents = true;
                }
            }
            Some("result") if line["usage"].is_object() => {
                let session = sessions.entry(id.clone()).or_default();
                let usage = &line["usage"];
                let tokens = counts(usage, false, native);
                if tokens.is_none() && native {
                    return;
                }
                let resolved = if session.subagents {
                    None
                } else {
                    line["model"]
                        .as_str()
                        .or_else(|| usage["model"].as_str())
                        .or(session.model.as_deref())
                        .and_then(model)
                };
                session.subagents = false;
                let Some(tokens) = tokens else { return };
                let index = if native { rows.len() } else { cli_rows };
                let event = text(line, &["requestId", "request_id"])
                    .unwrap_or_else(|| format!("{}-{index}", file_name(path)));
                rows.push(Usage {
                    provider: "cursor",
                    thread: id,
                    event,
                    tokens,
                    source: Some("cli"),
                    model: resolved,
                    timestamp: stamp(first(line, &["timestamp_ms", "timestamp"]))
                        .or(modified)
                        .map(|t| wire_date(t, false, false)),
                    project: string(line, "cwd").or_else(|| session.project.clone()),
                    ..Usage::default()
                });
                cli_rows += 1;
            }
            _ => {}
        }
    })?;
    Ok(rows)
}
