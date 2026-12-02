use crate::{Result, merge, providers, state, store, transcript};
use chrono::Utc;
use serde_json::{Value, json};
use std::collections::{BTreeMap, HashMap};
use std::ffi::OsString;
use std::fs::File;
use std::io::{self, BufRead, BufReader, IsTerminal};
use std::path::Path;

const CURSOR_CSV_ERROR: &str = "No token events were found in a supported Cursor usage CSV.";
const EPOCH: i64 = 978_307_200;

fn csv_rows(path: &Path, mut consume: impl FnMut(&[String]) -> Result<()>) -> Result<()> {
    // Preserve quoted CR/LF and doubled quotes without loading the whole export.
    #[derive(PartialEq)]
    enum Field {
        Open,
        Quoted,
        Closed,
    }
    let mut reader = BufReader::new(File::open(path)?);
    if reader.fill_buf()?.starts_with(&[0xef, 0xbb, 0xbf]) {
        reader.consume(3);
    }
    let mut state = Field::Open;
    let mut skip_lf = false;
    let mut row = Vec::new();
    let mut field = Vec::new();
    loop {
        let buffer = reader.fill_buf()?;
        if buffer.is_empty() {
            break;
        }
        for &byte in buffer {
            if skip_lf {
                skip_lf = false;
                if byte == b'\n' {
                    continue;
                }
            }
            match (&state, byte) {
                (Field::Open, b'"') if field.is_empty() => state = Field::Quoted,
                (Field::Quoted, b'"') => state = Field::Closed,
                (Field::Closed, b'"') => {
                    field.push(byte);
                    state = Field::Quoted;
                }
                (Field::Quoted, _) => field.push(byte),
                (_, b',' | b'\n' | b'\r') => {
                    row.push(String::from_utf8(std::mem::take(&mut field))?);
                    if byte != b',' {
                        if row.iter().any(|cell| !cell.is_empty()) {
                            consume(&row)?;
                        }
                        row.clear();
                        skip_lf = byte == b'\r';
                    }
                    state = Field::Open;
                }
                (Field::Closed, _) => return Err(CURSOR_CSV_ERROR.into()),
                _ => field.push(byte),
            }
        }
        let consumed = buffer.len();
        reader.consume(consumed);
    }
    if state == Field::Quoted {
        return Err(CURSOR_CSV_ERROR.into());
    }
    if !row.is_empty() || !field.is_empty() {
        row.push(String::from_utf8(field)?);
        consume(&row)?;
    }
    Ok(())
}

pub fn cursor_csv(path: &Path) -> Result<Value> {
    let required = [
        "date",
        "model",
        "input (w/ cache write)",
        "input (w/o cache write)",
        "cache read",
        "output tokens",
        "total tokens",
    ];
    let mut columns = HashMap::new();
    // Store one accumulator per UTC day/model/surface, independently of event count.
    let mut groups = BTreeMap::new();
    csv_rows(path, |row| {
        if columns.is_empty() {
            columns.extend(
                row.iter()
                    .enumerate()
                    .map(|(i, name)| (name.trim().to_lowercase(), i)),
            );
            if !required.iter().all(|name| columns.contains_key(*name)) {
                return Err(CURSOR_CSV_ERROR.into());
            }
            return Ok(());
        }
        let field = |name: &str| {
            columns
                .get(name)
                .and_then(|&i| row.get(i))
                .map(|s| s.trim())
                .unwrap_or("")
        };
        if !field("product").is_empty() && !field("product").eq_ignore_ascii_case("cursor") {
            return Ok(());
        }
        let Ok(date) = chrono::DateTime::parse_from_rfc3339(field("date")) else {
            return Ok(());
        };
        let number = |key| {
            field(key)
                .parse::<u64>()
                .ok()
                .filter(|&n| n <= i64::MAX as u64)
        };
        let [Some(write), Some(fresh), Some(read), Some(out), Some(total)] = [
            required[2],
            required[3],
            required[4],
            required[5],
            required[6],
        ]
        .map(number) else {
            return Ok(());
        };
        if total == 0
            || [write, fresh, read, out]
                .into_iter()
                .map(u128::from)
                .sum::<u128>()
                != u128::from(total)
        {
            return Ok(());
        }
        let raw = field("model");
        let model = raw
            .strip_prefix("auto-intelligence:")
            .or_else(|| raw.strip_prefix("auto-balance:"))
            .unwrap_or(raw)
            .trim();
        let model = (!model.is_empty()
            && !["auto", "default", "unknown"]
                .iter()
                .any(|v| model.eq_ignore_ascii_case(v)))
        .then(|| model.to_owned());
        let day = date.timestamp().div_euclid(86_400) * 86_400 - EPOCH;
        let cloud = field("cloud agent id").starts_with("bc-");
        let (events, sums) = groups
            .entry((std::cmp::Reverse(day), model, cloud))
            .or_insert((0usize, [0u128; 5]));
        *events += 1;
        for (sum, value) in sums.iter_mut().zip([total - out, out, total, read, write]) {
            *sum += u128::from(value);
        }
        Ok(())
    })?;
    let Some(((earliest, _, _), _)) = groups.last_key_value() else {
        return Err(CURSOR_CSV_ERROR.into());
    };
    let start = earliest.0;
    let buckets: Vec<_> = groups
        .into_iter()
        .map(|((day, model, cloud), (events, sums))| {
            let mut tokens = state::Object::new();
            for (name, count) in ["input", "output", "total", "cachedInput", "cacheWrite"]
                .into_iter()
                .zip(sums)
            {
                if let Ok(total) = i64::try_from(count) {
                    tokens.insert(name.into(), json!(total));
                }
            }
            let mut bucket = json!({"day":day.0, "events":events, "tokens":tokens});
            if let Some(model) = model {
                bucket["model"] = json!(model);
            }
            if cloud {
                bucket["source"] = json!("cloud");
            }
            bucket
        })
        .collect();
    Ok(
        json!({"buckets":buckets, "startAt":start,"fetchedAt":Utc::now().timestamp_millis() as f64/1000.0-EPOCH as f64,"importedFromCSV":true}),
    )
}

fn imported_rows(path: &Path, selected: Option<&str>, native: bool) -> Result<Vec<Value>> {
    let canonical = || -> Result<Vec<Value>> {
        let mut records = Vec::new();
        let stream = serde_json::Deserializer::from_reader(BufReader::new(File::open(path)?))
            .into_iter::<Value>();
        for item in stream {
            let values = match item? {
                Value::Array(rows) => rows,
                row => vec![row],
            };
            for mut row in values {
                if !row["eventID"].is_string()
                    || !row["conversationID"].is_string()
                    || !row["provider"].is_string()
                {
                    return Err("Invalid interchange record.".into());
                }
                if !row["timestamp"].is_null() {
                    row["timestamp"] = json!(
                        transcript::timestamp(&row["timestamp"])
                            .ok_or("Invalid usage timestamp.")?
                    );
                }
                if selected.is_none_or(|name| row["provider"] == name) {
                    records.push(row);
                }
            }
        }
        Ok(records)
    };
    match canonical() {
        Ok(rows) => Ok(rows),
        Err(error) => {
            let format = match selected {
                Some("codex") => "codex",
                Some("claude") => "claude",
                Some("grok") if native => "grok-capture-native",
                Some("grok") => "grok-capture",
                Some("cursor") if native => "cursor-native",
                Some("cursor") => "cursor",
                Some("antigravity") => "antigravity",
                _ => return Err(error),
            };
            transcript::read(format, path)?
                .records
                .into_iter()
                .map(|row| Ok(serde_json::to_value(row)?))
                .collect()
        }
    }
}

pub fn file(root: &Path, path: &Path, provider: Option<&str>, native: bool) -> Result<Value> {
    if provider.is_some_and(|p| !providers::ALL.iter().any(|(id, _)| *id == p)) {
        return Err("Invalid provider.".into());
    }
    if path
        .extension()
        .is_some_and(|ext| ext.eq_ignore_ascii_case("csv"))
        && provider.is_none_or(|id| id == "cursor")
    {
        let report = cursor_csv(path)?;
        let count: u64 = report["buckets"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|v| v["events"].as_u64())
            .sum();
        state::update(
            root,
            "observations.json",
            state::Object::new(),
            |observations| {
                for key in ["sources", "accounts", "remoteStatus"] {
                    observations.entry(key).or_insert_with(|| json!({}));
                }
                observations.insert("cursorImportedUsage".into(), report);
                Ok(true)
            },
        )?;
        return Ok(json!({"count":count,"provider":"cursor"}));
    }
    let records = imported_rows(path, provider, native)?;
    if records.is_empty() {
        return Err("No attributable usage records were found.".into());
    }
    Ok(json!({"count":merge::records(root, records,native)?}))
}

pub fn command(root: &Path, args: &[OsString], capture: bool, native: bool) -> Result<()> {
    let provider_id = |name: &std::ffi::OsStr| {
        providers::identify(name.to_str().unwrap_or("")).ok_or("Unknown CLI provider.")
    };
    let result = if capture {
        let [name] = args else {
            return Err("Usage: token-usage capture cursor|grok".into());
        };
        let provider = provider_id(name)?;
        if !matches!(provider, "grok" | "cursor") || io::stdin().is_terminal() {
            return Err("Pipe a structured cursor or grok stream into capture.".into());
        }
        let mut temp = tempfile::NamedTempFile::new()?;
        io::copy(&mut io::stdin().lock(), &mut temp)?;
        file(root, temp.path(), Some(provider), native)?
    } else {
        let (path, provider) = match args {
            [path] => (path, None),
            [path, flag, name] if flag == "--provider" => (path, Some(provider_id(name)?)),
            [flag, name, path] if flag == "--provider" => (path, Some(provider_id(name)?)),
            [path, flag] if flag.to_str().is_some_and(|s| s.starts_with("--provider=")) => (
                path,
                Some(
                    providers::identify(&flag.to_str().unwrap()[11..])
                        .ok_or("Unknown CLI provider.")?,
                ),
            ),
            _ => return Err("Usage: token-usage import FILE [--provider ID]".into()),
        };
        file(root, Path::new(path), provider, native)?
    };
    let chinese = store::read::<store::Settings>(root, "settings.json")?.chinese(native);
    let csv = result["provider"] == "cursor";
    let count = result["count"].as_u64().unwrap_or_default();
    let text = match (chinese, csv) {
        (true, true) => "Grok Build 账户事件已导入",
        (true, false) => "用量记录已更新",
        (false, true) => "Grok Build account events imported",
        (false, false) => "usage records updated",
    };
    if native {
        println!(
            "{} · {}",
            match (chinese, csv) {
                (true, true) => "已导入 Grok Build 账户事件",
                (true, false) => "已更新用量记录",
                (false, false) => "Usage records updated",
                _ => text,
            },
            crate::report::grouped(count)
        );
    } else if chinese {
        println!("{count} 条{text}");
    } else {
        println!("{count} {text}");
    }
    Ok(())
}
