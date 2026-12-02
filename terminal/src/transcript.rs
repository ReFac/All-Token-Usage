use crate::store::{Stamp, Tokens, wire_date};
use chrono::DateTime;
use serde::Serialize;
use serde_json::Value;
use std::fs::File;
use std::io::{self, BufRead, BufReader};
use std::path::{Path, PathBuf};

#[derive(Clone, Default, Serialize)]
pub struct Rollout {
    pub records: Vec<Usage>,
    pub turn: Option<Turn>,
}

#[derive(Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Usage {
    pub provider: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source: Option<&'static str>,
    #[serde(rename = "conversationID")]
    pub thread: String,
    #[serde(rename = "eventID")]
    pub event: String,
    pub tokens: Tokens,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub timestamp: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub project: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model_vendor: Option<String>,
    #[serde(
        rename = "parentConversationID",
        skip_serializing_if = "Option::is_none"
    )]
    pub parent: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub parent_title: Option<String>,
    #[serde(rename = "agentID", skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cache_write_long: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub is_automatic_review: Option<bool>,
    #[serde(rename = "reportedCostUSD", skip_serializing_if = "Option::is_none")]
    pub reported_cost: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub parent_log: Option<String>,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Turn {
    #[serde(rename = "conversationID")]
    pub thread: String,
    #[serde(rename = "parentConversationID")]
    pub parent: Option<String>,
    pub project: Option<String>,
    pub model: Option<String>,
    pub timestamp: String,
    pub running: bool,
}

pub fn read(provider: &str, path: &Path) -> io::Result<Rollout> {
    match provider {
        "codex" => crate::codex::read(path),
        "claude" => crate::claude::read(path),
        "kimi" => crate::kimi::read(path, false),
        "kimi-native" => crate::kimi::read(path, true),
        "opencode" | "opencode-native" => {
            crate::source_database::opencode(path, provider.ends_with("-native")).map(|records| {
                Rollout {
                    records,
                    turn: None,
                }
            })
        }
        "zcode" | "zcode-native" => {
            crate::source_database::zcode(path, provider.ends_with("-native")).map(|records| {
                Rollout {
                    records,
                    turn: None,
                }
            })
        }
        name if crate::source_database::is_extended(name) => {
            crate::source_database::read_extended(name, path).map(|records| Rollout {
                records,
                turn: None,
            })
        }
        _ => crate::extended::read(provider, path).map(|records| Rollout {
            records,
            turn: None,
        }),
    }
}

pub fn batch(provider: &str, paths: &[PathBuf]) -> Vec<Option<Rollout>> {
    paths.iter().map(|path| read(provider, path).ok()).collect()
}

pub fn lines(path: &Path, mut visit: impl FnMut(usize, Value)) -> io::Result<()> {
    let file = File::open(path)?;
    if path
        .extension()
        .is_some_and(|ext| ext == "zst" || ext == "zstd")
    {
        return read_lines(
            BufReader::with_capacity(128 * 1024, zstd::Decoder::new(file)?),
            &mut visit,
        );
    }
    read_lines(BufReader::with_capacity(128 * 1024, file), &mut visit)
}

fn read_lines(mut file: impl BufRead, visit: &mut impl FnMut(usize, Value)) -> io::Result<()> {
    let mut buffer = Vec::new();
    let mut line = 0;
    while file.read_until(b'\n', &mut buffer)? > 0 {
        line += 1;
        if let Ok(value @ Value::Object(_)) = serde_json::from_slice(&buffer) {
            visit(line, value);
        }
        buffer.clear();
    }
    Ok(())
}

pub fn string(value: &Value, key: &str) -> Option<String> {
    value[key]
        .as_str()
        .filter(|value| !value.is_empty())
        .map(str::to_owned)
}

pub fn count(field: &Value) -> Option<u64> {
    field
        .as_u64()
        .or_else(|| field.as_str()?.parse().ok())
        .filter(|value| *value <= i64::MAX as u64)
}

pub fn token_sum(values: &[Option<u64>]) -> Option<u64> {
    let total: u128 = values
        .iter()
        .flatten()
        .map(|&value| u128::from(value))
        .sum();
    (values.iter().any(Option::is_some) && total <= i64::MAX as u128).then_some(total as u64)
}

pub fn valid(tokens: &Tokens) -> bool {
    tokens.input.is_none_or(|input| {
        tokens
            .cached_input
            .unwrap_or(0)
            .saturating_add(tokens.cache_write.unwrap_or(0))
            <= input
    }) && tokens
        .output
        .is_none_or(|output| tokens.reasoning.unwrap_or(0) <= output)
}

pub fn stamp(field: &Value) -> Option<Stamp> {
    if let Some(value) = field.as_str() {
        return DateTime::parse_from_rfc3339(value)
            .ok()
            .map(|date| date.to_utc());
    }
    let mut seconds = field.as_f64()?;
    if seconds.abs() > 100_000_000_000.0 {
        seconds /= 1000.0;
    }
    let micros = (seconds * 1_000_000.0).round() as i64;
    DateTime::from_timestamp_micros(micros).filter(|_| seconds.abs() < 253_402_300_800.0)
}

pub fn timestamp(field: &Value) -> Option<String> {
    stamp(field).map(|date| wire_date(date, false, false))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    #[test]
    fn streamed_json_lines_handles_long_records_and_unterminated_tail() {
        let mut file = tempfile::NamedTempFile::new().unwrap();
        let long_text = "x".repeat(860_000);
        writeln!(file, r#"{{"value":1}}"#).unwrap();
        writeln!(file, r#"{{"value":2,"text":"{long_text}"}}"#).unwrap();
        write!(file, "\n{{\"value\":3}}").unwrap();
        let mut values = Vec::new();
        lines(file.path(), |_, row| {
            values.push(row["value"].as_u64().unwrap())
        })
        .unwrap();
        assert_eq!(values, [1, 2, 3]);
    }
}
