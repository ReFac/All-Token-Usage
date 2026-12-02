use crate::store::{Tokens, wire_date};
use crate::transcript::{Usage, count, lines, string, timestamp, token_sum};
use rusqlite::{Connection, OpenFlags, Row, types::ValueRef};
use serde_json::{Value, json};
use std::collections::HashSet;
use std::io;
use std::path::Path;
use std::time::Duration;

pub fn opencode(path: &Path, native: bool) -> io::Result<Vec<Usage>> {
    fn scan(db: &Connection, native: bool) -> rusqlite::Result<Vec<Usage>> {
        let mut result = Vec::new();
        let mut recognized = false;
        for (legacy, messages, sessions) in [
            (false, "session_message", "session_v2"),
            (true, "message", "session"),
        ] {
            if columns(db, messages)?.is_empty() {
                continue;
            }
            let session_columns = columns(db, sessions)?;
            if session_columns.is_empty() {
                continue;
            }
            recognized = true;
            let (model, vendor, condition) = if legacy {
                (
                    "$.modelID",
                    "$.providerID",
                    "json_extract(m.data, '$.role') = 'assistant'",
                )
            } else {
                ("$.model.id", "$.model.providerID", "m.type = 'assistant'")
            };
            let fork = if session_columns.contains("fork_session_id") {
                "AND (s.fork_session_id IS NULL OR m.time_created >= s.time_created)"
            } else {
                ""
            };
            let (lineage, join) = if session_columns.contains("parent_id") {
                (
                    "s.parent_id, parent.title",
                    format!("LEFT JOIN {sessions} AS parent ON parent.id=s.parent_id"),
                )
            } else {
                ("NULL, NULL", String::new())
            };
            let sql = format!(
                "SELECT m.session_id, m.id, json_extract(m.data, ?1), json_extract(m.data, ?2),
                        m.time_created, s.title, s.directory, json_extract(m.data, '$.tokens'), {lineage}
                 FROM {messages} AS m JOIN {sessions} AS s ON s.id=m.session_id {join}
                 WHERE {condition} AND json_type(m.data, '$.tokens')='object' {fork}"
            );
            let mut statement = db.prepare(&sql)?;
            let mut rows = statement.query([model, vendor])?;
            while let Some(row) = rows.next()? {
                let (Some(thread), Some(event)) = (text(row, 0), text(row, 1)) else {
                    continue;
                };
                let Some(used) =
                    text(row, 7).and_then(|value| serde_json::from_str::<Value>(&value).ok())
                else {
                    continue;
                };
                let parent = text(row, 8).filter(|parent| *parent != thread);
                let parent_title = parent.as_ref().and_then(|_| text(row, 9));
                let cached_input = count(&used["cache"]["read"]);
                let cache_write = count(&used["cache"]["write"]);
                let reasoning = count(&used["reasoning"]);
                let input = token_sum(&[count(&used["input"]), cached_input, cache_write]);
                let raw_output = count(&used["output"]);
                let reported = if legacy { count(&used["total"]) } else { None };
                let output = if reported.is_some() && reported == token_sum(&[input, raw_output]) {
                    raw_output
                } else {
                    token_sum(&[raw_output, reasoning])
                };
                crate::extended::push(
                    &mut result,
                    Usage {
                        provider: "opencode",
                        thread,
                        event,
                        model: text(row, 2),
                        model_vendor: text(row, 3),
                        timestamp: date(row, 4, native),
                        title: text(row, 5),
                        project: text(row, 6),
                        parent,
                        parent_title,
                        tokens: Tokens {
                            input,
                            output,
                            total: reported.or_else(|| token_sum(&[input, output])),
                            cached_input,
                            cache_write,
                            reasoning,
                        },
                        ..Usage::default()
                    },
                );
            }
        }
        if !recognized {
            return Err(rusqlite::Error::InvalidQuery);
        }
        Ok(result)
    }
    open(path)
        .and_then(|db| scan(&db, native))
        .map_err(io::Error::other)
}

pub fn zcode(path: &Path, native: bool) -> io::Result<Vec<Usage>> {
    fn scan(db: &Connection, native: bool) -> rusqlite::Result<Vec<Usage>> {
        let (metadata, join) = if columns(db, "session")?.is_empty() {
            ("NULL, NULL", "")
        } else {
            (
                "s.title, s.directory",
                "LEFT JOIN session AS s ON s.id=u.session_id",
            )
        };
        let mut statement = db.prepare(&format!(
            "SELECT u.id, u.session_id, u.model_id, u.started_at, u.provider_id,
                    u.input_tokens, u.output_tokens, u.cache_read_input_tokens, u.cache_creation_input_tokens,
                    u.reasoning_tokens, coalesce(u.provider_total_tokens, u.computed_total_tokens), {metadata}
             FROM model_usage AS u {join} WHERE u.status != 'running'
             ORDER BY u.started_at, u.id"
        ))?;
        let mut rows = statement.query([])?;
        let mut result = Vec::new();
        while let Some(row) = rows.next()? {
            let (Some(event), Some(thread)) = (text(row, 0), text(row, 1)) else {
                continue;
            };
            let tokens = [5, 6, 7, 8, 9, 10].map(|column| {
                row.get_ref(column)
                    .ok()
                    .and_then(|value| match value {
                        ValueRef::Integer(number) => u64::try_from(number).ok(),
                        ValueRef::Text(text) => std::str::from_utf8(text)
                            .ok()
                            .and_then(|value| value.parse().ok()),
                        _ => None,
                    })
                    .filter(|value| *value <= i64::MAX as u64)
            });
            crate::extended::push(
                &mut result,
                Usage {
                    provider: "zcode",
                    thread,
                    event,
                    model: text(row, 2),
                    timestamp: date(row, 3, native),
                    model_vendor: zcode_vendor(text(row, 4)),
                    title: text(row, 11),
                    project: text(row, 12),
                    tokens: zcode_counts(tokens),
                    ..Usage::default()
                },
            );
        }
        Ok(result)
    }
    if path.extension().is_some_and(|ext| ext == "jsonl") {
        let fallback = path
            .file_stem()
            .and_then(|name| name.to_str())
            .and_then(|name| name.strip_prefix("model-io-"))
            .unwrap_or("");
        let mut result = Vec::new();
        lines(path, |_, entry| {
            if entry["type"].as_str() != Some("model_io") {
                return;
            }
            let Some(request) = string(&entry, "requestId") else {
                return;
            };
            let response = &entry["response"];
            let model = &entry["model"];
            let used = &response["usage"];
            let tokens = [
                "inputTokens",
                "outputTokens",
                "cacheReadTokens",
                "cacheWriteTokens",
                "reasoningTokens",
                "totalTokens",
            ]
            .map(|key| count(&used[key]));
            let attempt = count(&entry["attempt"]).unwrap_or(0);
            crate::extended::push(
                &mut result,
                Usage {
                    provider: "zcode",
                    thread: string(&entry, "sessionId").unwrap_or_else(|| fallback.to_owned()),
                    event: format!("{request}:{attempt}"),
                    model: string(model, "modelId").or_else(|| string(response, "modelId")),
                    timestamp: timestamp(&entry["startedAt"])
                        .or_else(|| timestamp(&entry["completedAt"])),
                    model_vendor: zcode_vendor(string(model, "providerId")),
                    tokens: zcode_counts(tokens),
                    ..Usage::default()
                },
            );
        })?;
        return Ok(result);
    }
    open(path)
        .and_then(|db| scan(&db, native))
        .map_err(io::Error::other)
}

fn zcode_counts(
    [raw, output, cached_input, cache_write, reasoning, total]: [Option<u64>; 6],
) -> Tokens {
    let cache = token_sum(&[cached_input, cache_write]);
    let mut input = raw.or(cache);
    if let Some((raw, cache)) = raw.zip(cache).filter(|(_, cache)| *cache > 0) {
        let with_cache = token_sum(&[Some(raw), Some(cache)]);
        if raw < cache
            || (output.is_some() && total.is_some() && token_sum(&[with_cache, output]) == total)
        {
            input = with_cache;
        }
    }
    Tokens {
        input,
        output,
        cached_input,
        cache_write,
        reasoning,
        total,
    }
}

fn zcode_vendor(value: Option<String>) -> Option<String> {
    let raw = value?;
    let lower = raw.to_ascii_lowercase();
    if matches!(lower.as_str(), "zai" | "zhipu" | "bigmodel")
        || ["zai-", "account:zai-", "account:bigmodel-"]
            .iter()
            .any(|prefix| lower.starts_with(prefix))
    {
        return Some("zai".into());
    }
    Some(raw)
}

pub(crate) fn open(path: &Path) -> rusqlite::Result<Connection> {
    let connection = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    connection.busy_timeout(Duration::from_millis(500))?;
    connection.pragma_update(None, "query_only", true)?;
    Ok(connection)
}

fn columns(db: &Connection, table: &str) -> rusqlite::Result<HashSet<String>> {
    let mut stmt = db.prepare("SELECT name FROM pragma_table_info(?1)")?;
    stmt.query_map([table], |row| row.get::<_, String>(0))?
        .collect()
}

fn text(row: &Row, column: usize) -> Option<String> {
    let ValueRef::Text(value) = row.get_ref(column).ok()? else {
        return None;
    };
    if value.is_empty() {
        return None;
    }
    Some(String::from_utf8_lossy(value).into_owned())
}

fn date(row: &Row, column: usize, native: bool) -> Option<String> {
    match row.get_ref(column).ok()? {
        ValueRef::Integer(value) if native => {
            chrono::DateTime::from_timestamp_millis(value).map(|at| wire_date(at, false, false))
        }
        ValueRef::Integer(value) => timestamp(&json!(value)),
        ValueRef::Real(value) => timestamp(&json!(if native { value / 1_000.0 } else { value })),
        ValueRef::Text(value) => timestamp(&json!(std::str::from_utf8(value).ok()?)),
        _ => None,
    }
}

mod adapters;
mod discovery;
mod interchange;
mod quota;
mod trae;

pub use discovery::scan_extended;

const EXTENDED_IDS: &[&str] = &[
    "hermes",
    "opensquilla",
    "copilot",
    "copilot-chat",
    "kilo-cli",
    "mimo",
    "dumate",
    "qoder",
    "qoder-cn",
    "zed",
    "goose",
    "unsloth",
    "anythingllm",
    "devin",
    "claude-science",
    "kilocode",
    "roocode",
    "kiro-db",
];

pub fn is_extended(name: &str) -> bool {
    EXTENDED_IDS.contains(&name)
}

pub fn read_extended(name: &str, path: &Path) -> io::Result<Vec<Usage>> {
    let name = if name == "kiro-db" { "kiro" } else { name };
    let provider = crate::providers::identify(name)
        .ok_or_else(|| io::Error::other("Unknown extended database provider"))?;
    match provider {
        "kilo-cli" | "dumate" | "mimo" => {
            let mut rows = opencode(path, false)?;
            if provider == "mimo" {
                rows.retain(|row| {
                    row.model_vendor.as_ref().is_some_and(|v| {
                        v.eq_ignore_ascii_case("mimo") || v.eq_ignore_ascii_case("xiaomi")
                    })
                });
            }
            for row in &mut rows {
                row.provider = provider;
            }
            Ok(rows)
        }
        "roocode" | "kilocode" => interchange::extension(provider, path),
        "copilot-chat" => interchange::otel(path),
        "kiro"
            if path.extension().is_some_and(|s| {
                s.eq_ignore_ascii_case("json") || s.eq_ignore_ascii_case("jsonl")
            }) =>
        {
            interchange::kiro(path)
        }
        _ => open(path)
            .and_then(|db| adapters::read(&db, provider))
            .map_err(io::Error::other),
    }
}

fn identifier(field: &Value) -> Option<String> {
    if let Some(s) = field.as_str() {
        return Some(s.trim()).filter(|s| !s.is_empty()).map(str::to_owned);
    }
    field.as_i64().map(|n| n.to_string())
}

fn first<'a>(row: &'a Value, keys: &[&str]) -> &'a Value {
    keys.iter()
        .map(|key| &row[key])
        .find(|v| !v.is_null() && v.as_str() != Some(""))
        .unwrap_or(&Value::Null)
}

fn metadata_time(value: &Value) -> Option<String> {
    let Some(raw) = value.as_str() else {
        return timestamp(value);
    };
    let text = raw.trim();
    if let Ok(number) = text.parse::<f64>() {
        return timestamp(&json!(number));
    }
    if let Some(stamp) = timestamp(&json!(text)) {
        return Some(stamp);
    }
    let naive = chrono::NaiveDateTime::parse_from_str(text, "%Y-%m-%dT%H:%M:%S%.f")
        .or_else(|_| chrono::NaiveDateTime::parse_from_str(text, "%Y-%m-%d %H:%M:%S%.f"))
        .ok()
        .or_else(|| {
            chrono::NaiveDate::parse_from_str(text, "%Y-%m-%d")
                .ok()?
                .and_hms_opt(0, 0, 0)
        })?;
    Some(wire_date(naive.and_utc(), false, false))
}

/// All projections use the same names for scalar metadata. Apply the provider's cache contract once.
fn usage(name: &'static str, row: &Value, cache_exclusive: bool) -> Option<Usage> {
    let mut tokens = Tokens {
        input: count(&row["inp"]),
        output: count(&row["out"]),
        cached_input: count(&row["cached"]),
        cache_write: count(&row["written"]),
        reasoning: count(&row["reasoning"]),
        total: count(&row["total"]),
    };
    if cache_exclusive && tokens.input.is_some() {
        tokens.input = Some(token_sum(&[
            tokens.input,
            tokens.cached_input,
            tokens.cache_write,
        ])?);
    }
    if tokens
        .input
        .is_some_and(|i| i < tokens.cached_input.unwrap_or(0) + tokens.cache_write.unwrap_or(0))
    {
        tokens.cached_input = None;
        tokens.cache_write = None;
    }
    if tokens
        .output
        .zip(tokens.reasoning)
        .is_some_and(|(o, r)| o < r)
    {
        tokens.reasoning = None;
    }
    if tokens
        .input
        .zip(tokens.output)
        .zip(tokens.total)
        .is_some_and(|((i, o), t)| i + o != t)
    {
        tokens.total = None;
    }
    if !tokens.positive() {
        return None;
    }
    let thread = identifier(&row["session"])?;
    let parent = identifier(&row["parent"]).filter(|p| p != &thread);
    Some(Usage {
        provider: name,
        thread,
        event: identifier(&row["event"])?,
        tokens,
        parent,
        model: string(row, "model"),
        model_vendor: string(row, "vendor"),
        project: string(row, "project"),
        timestamp: metadata_time(&row["stamp"]),
        ..Usage::default()
    })
}
