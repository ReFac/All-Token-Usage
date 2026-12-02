use crate::store::{Tokens, wire_date};
use crate::transcript::{Usage, count, timestamp, token_sum, valid};
use ring::digest::{SHA256, digest};
use serde_json::{Value, json};
use std::ffi::OsString;
use std::fs::{self, File};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::path::Path;

const LIMIT: usize = 128 * 1024;
const PREFIX: &str = "cursor-hook:";

fn identifier(value: &Value) -> Option<&str> {
    value.as_str().filter(|s| {
        !s.is_empty()
            && s.len() <= 160
            && s.bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"./:_-".contains(&c))
    })
}

fn usage(fields: &Value, time: &str) -> Option<Usage> {
    let thread = identifier(&fields["conversation_id"])?;
    let generation = identifier(&fields["generation_id"])?;
    if fields["hook_event_name"] != "stop" || thread.starts_with("bc-") {
        return None;
    }
    let tokens = Tokens {
        input: Some(count(&fields["input_tokens"])?),
        output: Some(count(&fields["output_tokens"])?),
        cached_input: count(&fields["cache_read_tokens"]),
        cache_write: count(&fields["cache_write_tokens"]),
        ..Tokens::default()
    };
    if token_sum(&[tokens.input, tokens.output])? == 0 || !valid(&tokens) {
        return None;
    }
    let model = identifier(&fields["model_id"])
        .or_else(|| identifier(&fields["model"]))
        .filter(|s| {
            let lower = s.to_ascii_lowercase();
            !lower.starts_with("auto-")
                && !matches!(
                    lower.as_str(),
                    "default"
                        | "unknown"
                        | "auto"
                        | "router"
                        | "dynamic"
                        | "best"
                        | "pro"
                        | "thinking"
                )
        })
        .map(str::to_owned);
    Some(Usage {
        provider: "cursor",
        thread: thread.into(),
        event: format!("{PREFIX}{generation}"),
        tokens,
        source: Some("ide"),
        model,
        timestamp: Some(time.into()),
        ..Usage::default()
    })
}

pub(super) fn captured(path: &Path) -> io::Result<Vec<Usage>> {
    let bytes = bounded(File::open(path)?)?;
    let Some(fields) = serde_json::from_slice::<Value>(&bytes).ok() else {
        return Ok(vec![]);
    };
    Ok(timestamp(&fields["timestamp"])
        .and_then(|t| usage(&fields, &t))
        .into_iter()
        .collect())
}

pub(super) fn log(path: &Path) -> io::Result<Vec<Usage>> {
    let mut rows = Vec::new();
    let mut time = None;
    let mut stop = false;
    let mut payload: Option<Vec<u8>> = None;
    let mut reader = BufReader::new(File::open(path)?);
    let mut line = Vec::new();
    loop {
        line.clear();
        if (&mut reader)
            .take((LIMIT + 1) as u64)
            .read_until(b'\n', &mut line)?
            == 0
        {
            break;
        }
        if line.len() > LIMIT {
            if line.last() != Some(&b'\n') {
                reader.skip_until(b'\n')?;
            }
            payload = None;
            stop = false;
            continue;
        }
        while matches!(line.last(), Some(b'\n' | b'\r')) {
            line.pop();
        }
        let header = line
            .strip_prefix(b"[")
            .and_then(|s| s.split(|c| *c == b']').next())
            .and_then(|s| std::str::from_utf8(s).ok())
            .and_then(|s| timestamp(&json!(s)));
        if let Some(stamp) = header {
            time = Some(stamp);
            stop = false;
            payload = None;
            continue;
        }
        if let Some(bytes) = &mut payload {
            if bytes.len() + line.len() > LIMIT {
                payload = None;
                continue;
            }
            bytes.extend_from_slice(&line);
            if line == b"}" {
                if let Some(row) = serde_json::from_slice::<Value>(bytes)
                    .ok()
                    .and_then(|fields| usage(&fields, time.as_deref()?))
                {
                    rows.push(row);
                }
                payload = None;
            } else {
                bytes.push(b'\n');
            }
        } else if line == b"stop" {
            stop = true;
        } else if line == b"INPUT:" && stop && time.is_some() {
            stop = false;
            payload = Some(Vec::new());
        }
    }
    Ok(rows)
}

fn bounded(reader: impl Read) -> io::Result<Vec<u8>> {
    let mut bytes = Vec::new();
    reader.take((LIMIT + 1) as u64).read_to_end(&mut bytes)?;
    if bytes.len() > LIMIT {
        bytes.clear();
    }
    Ok(bytes)
}

fn create_private(path: &Path) -> io::Result<()> {
    let mut builder = fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.create(path)
}

fn save(path: &Path, value: &Value) -> io::Result<()> {
    let parent = path
        .parent()
        .ok_or_else(|| io::Error::other("Missing parent directory."))?;
    create_private(parent)?;
    let mut staged = tempfile::NamedTempFile::new_in(parent)?;
    serde_json::to_writer_pretty(&mut staged, value)?;
    staged.write_all(b"\n")?;
    staged.persist(path)?;
    Ok(())
}

fn record(directory: &Path, time: Option<&str>) -> io::Result<()> {
    let bytes = bounded(io::stdin().lock())?;
    let Some(fields) = serde_json::from_slice::<Value>(&bytes).ok() else {
        return Ok(());
    };
    let time = match time {
        Some(raw) => {
            timestamp(&json!(raw)).ok_or_else(|| io::Error::other("Invalid hook timestamp."))?
        }
        None => wire_date(chrono::Utc::now(), false, false),
    };
    let Some(row) = usage(&fields, &time) else {
        return Ok(());
    };
    let key = format!("{}\0{}", row.thread, row.event);
    let digest = digest(&SHA256, key.as_bytes())
        .as_ref()
        .iter()
        .map(|c| format!("{c:02x}"))
        .collect::<String>();
    let path = directory.join(format!("{digest}.json"));
    let mut kept = json!({"hook_event_name": "stop", "conversation_id": row.thread, "generation_id": &row.event[PREFIX.len()..], "timestamp": time, "input_tokens": row.tokens.input, "output_tokens": row.tokens.output});
    if let Some(model) = row.model {
        kept["model_id"] = json!(model);
    }
    if let Some(count) = row.tokens.cached_input {
        kept["cache_read_tokens"] = json!(count);
    }
    if let Some(count) = row.tokens.cache_write {
        kept["cache_write_tokens"] = json!(count);
    }
    if let Some(mut previous) = File::open(&path)
        .ok()
        .and_then(|file| serde_json::from_reader::<_, Value>(file).ok())
        .filter(Value::is_object)
    {
        previous["timestamp"] = json!(time);
        if previous == kept {
            return Ok(());
        }
    }
    save(&path, &kept)
}

fn existing(path: &Path) -> io::Result<Option<Vec<u8>>> {
    match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.is_file() => fs::read(path).map(Some),
        Ok(_) => Err(io::Error::other(
            "Cursor hook settings must be a regular JSON file.",
        )),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(err) => Err(err),
    }
}

fn configuration(path: &Path, command: &str, enabled: Option<bool>) -> io::Result<bool> {
    let original = existing(path)?;
    let invalid = || io::Error::other("Cursor hook settings must be a version 1 JSON file.");
    let mut doc: Value = match &original {
        Some(bytes) => serde_json::from_slice(bytes).map_err(|_| invalid())?,
        None => json!({"version":1}),
    };
    if count(&doc["version"]) != Some(1) || doc.get("hooks").is_some_and(|hooks| !hooks.is_object())
    {
        return Err(invalid());
    }
    let mut stop = match doc["hooks"].get("stop") {
        None => Vec::new(),
        Some(value) => value
            .as_array()
            .filter(|rows| rows.iter().all(Value::is_object))
            .cloned()
            .ok_or_else(|| {
                io::Error::other("Cursor stop hooks must be a JSON array of hook objects.")
            })?,
    };
    let configured = stop.iter().any(|row| row["command"] == command);
    let Some(enable) = enabled.filter(|e| *e != configured) else {
        return Ok(configured);
    };
    if enable {
        stop.push(json!({"command":command}));
    } else {
        stop.retain(|row| row["command"] != command);
    }
    if stop.is_empty() {
        doc["hooks"]
            .as_object_mut()
            .expect("validated hooks")
            .remove("stop");
    } else {
        doc["hooks"]["stop"] = Value::Array(stop);
    }
    if existing(path)? != original {
        return Err(io::Error::other("Cursor hook settings changed. Try again."));
    }
    save(path, &doc)?;
    Ok(enable)
}

pub fn record_stdin(directory: &Path) -> io::Result<()> {
    record(directory, None)
}

pub fn command(args: &[OsString]) -> io::Result<Value> {
    let usage = || io::Error::other("Supply Cursor inventory, record, or configure arguments.");
    let path = args.get(1).map(Path::new).ok_or_else(usage)?;
    match args.first().and_then(|s| s.to_str()) {
        Some("inventory") if args.len() == 2 => Ok(super::cursor_inventory(path)),
        Some("record") if args.len() <= 3 => {
            record(path, args.get(2).and_then(|s| s.to_str()))?;
            Ok(Value::Null)
        }
        Some("configure") if (3..=4).contains(&args.len()) => {
            let enable = match args.get(3).and_then(|s| s.to_str()) {
                None => None,
                Some("enable") => Some(true),
                Some("disable") => Some(false),
                _ => return Err(usage()),
            };
            configuration(path, args[2].to_str().ok_or_else(usage)?, enable).map(Value::Bool)
        }
        _ => Err(usage()),
    }
}

pub fn local_setting(action: &str) -> io::Result<bool> {
    let path = crate::store::home()?.join(".cursor/hooks.json");
    if action == "enable" && std::env::var_os("APPIMAGE").is_some() {
        return Err(io::Error::other(
            "Install the Ubuntu DEB to use persistent provider hooks.",
        ));
    }
    let exe = std::env::current_exe()?;
    let exe = exe
        .to_str()
        .ok_or_else(|| io::Error::other("Unsupported executable path."))?;
    let quoted = if cfg!(windows) {
        format!("& '{}' 'cursor-hooks' 'record'", exe.replace("'", "''"))
    } else {
        format!("'{}' cursor-hooks record", exe.replace("'", r#"'"'"'"#))
    };
    let simple = format!("{exe} cursor-hooks record");
    let existing = if !cfg!(windows)
        && exe
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"/@%+.,:_-=".contains(&c))
        && configuration(&path, &simple, None)?
    {
        &simple
    } else {
        &quoted
    };
    let change = match action {
        "status" => None,
        "enable" => Some(true),
        "disable" => Some(false),
        _ => return Err(io::Error::other("Choose status, enable or disable.")),
    };
    configuration(&path, existing, change)
}
