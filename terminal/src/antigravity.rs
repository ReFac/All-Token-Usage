use crate::source_database::open;
use crate::store::{Stamp, Tokens, wire_date};
use crate::transcript::{Usage, count, lines, string, timestamp, token_sum, valid};
use rusqlite::{Connection, OptionalExtension, types::ValueRef};
use serde::Serialize;
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::io;
use std::path::{Path, PathBuf};

// Antigravity stores partial protobuf messages in SQLite. Keep length-delimited values
// borrowed and decode only explicitly requested child messages and metadata fields.
#[derive(Clone, Copy)]
enum Wire<'a> {
    Scalar(u64),
    Bytes(&'a [u8]),
}
struct Message<'a>(Vec<(u64, Wire<'a>)>);

fn varint(data: &mut &[u8]) -> Option<u64> {
    let mut value = 0;
    for shift in (0..64).step_by(7) {
        let (&byte, rest) = data.split_first()?;
        *data = rest;
        if shift == 63 && byte > 1 {
            return None;
        }
        value |= u64::from(byte & 127) << shift;
        if byte & 128 == 0 {
            return Some(value);
        }
    }
    None
}

impl<'a> Message<'a> {
    fn parse(mut bytes: &'a [u8]) -> Option<Self> {
        let mut fields = Vec::new();
        while !bytes.is_empty() {
            let tag = varint(&mut bytes)?;
            let no = tag >> 3;
            if no == 0 {
                return None;
            }
            match tag & 7 {
                0 => fields.push((no, Wire::Scalar(varint(&mut bytes)?))),
                wire @ (1 | 2 | 5) => {
                    let length = match wire {
                        1 => 8,
                        5 => 4,
                        _ => usize::try_from(varint(&mut bytes)?).ok()?,
                    };
                    let (data, rest) = bytes.split_at_checked(length)?;
                    bytes = rest;
                    if wire == 2 {
                        fields.push((no, Wire::Bytes(data)));
                    }
                }
                _ => return None,
            }
        }
        Some(Self(fields))
    }
    fn int(&self, no: u64) -> Option<u64> {
        self.0
            .iter()
            .rev()
            .find_map(|(key, v)| match v {
                Wire::Scalar(n) if *key == no => Some(*n),
                _ => None,
            })
            .filter(|n| *n <= i64::MAX as u64)
    }
    fn bytes(&self, no: u64) -> impl DoubleEndedIterator<Item = &'a [u8]> + '_ {
        self.0.iter().filter_map(move |(key, v)| match v {
            Wire::Bytes(b) if *key == no => Some(*b),
            _ => None,
        })
    }
    fn child(&self, no: u64) -> Option<Self> {
        Self::parse(self.bytes(no).next_back()?)
    }
    fn text(&self, no: u64) -> Option<&'a str> {
        std::str::from_utf8(self.bytes(no).next_back()?)
            .ok()
            .filter(|v| !v.is_empty())
    }
    fn time(&self) -> Option<Stamp> {
        let seconds = self.int(1).filter(|n| (1..=253_402_300_799).contains(n))?;
        let nanos = self.int(2).unwrap_or_default();
        if nanos >= 1_000_000_000 {
            return None;
        }
        Stamp::from_timestamp(seconds as i64, nanos as u32)
    }
}

#[derive(Default)]
struct Generation {
    name: Option<String>,
    model: Option<u64>,
    preceding: Option<i64>,
}
impl Generation {
    fn parse(data: &[u8]) -> Option<Self> {
        let meta = Message::parse(data)?.child(1)?;
        let mut generation = Self {
            name: meta.text(19).filter(|s| named_model(s)).map(str::to_owned),
            ..Self::default()
        };
        for pair in meta.bytes(20).filter_map(Message::parse) {
            let Some(value) = pair.text(2) else { continue };
            match pair.text(1) {
                Some("last_step_index") => generation.preceding = value.parse().ok(),
                Some("model_enum") => {
                    generation.model = value
                        .trim_start_matches("MODEL_PLACEHOLDER_")
                        .trim_start_matches(['m', 'M'])
                        .parse()
                        .ok()
                }
                _ => {}
            }
        }
        Some(generation)
    }
}

fn named_model(name: &str) -> bool {
    !name.is_empty()
        && !name.starts_with("MODEL_PLACEHOLDER_")
        && !name
            .chars()
            .all(|c| c.is_ascii_digit() || matches!(c, 'm' | 'M'))
}
fn vendor(name: Option<&str>) -> Option<String> {
    let value = name?.to_ascii_lowercase();
    [
        ("gemini-", "google"),
        ("claude-", "anthropic"),
        ("gpt-", "openai"),
    ]
    .into_iter()
    .find_map(|(p, v)| value.starts_with(p).then(|| v.to_owned()))
}
fn workspace(value: &str, native: bool) -> Option<String> {
    let url = url::Url::parse(value)
        .ok()
        .filter(|u| u.scheme() == "file" && !u.path().is_empty())?;
    if native {
        return percent_encoding::percent_decode_str(url.path())
            .decode_utf8()
            .ok()
            .map(|s| s.into_owned());
    }
    #[cfg(not(windows))]
    if let Some(host) = url
        .host_str()
        .filter(|v| !v.is_empty() && *v != "localhost")
    {
        return Some(format!(
            "//{host}{}",
            percent_encoding::percent_decode_str(url.path())
                .decode_utf8()
                .ok()?
        ));
    }
    url.to_file_path().ok()?.to_str().map(str::to_owned)
}

fn table(db: &Connection, name: &str) -> rusqlite::Result<bool> {
    db.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1)",
        [name],
        |r| r.get(0),
    )
}

type ModelNames = HashMap<u64, HashSet<String>>;
fn unique(names: Option<&HashSet<String>>) -> Option<String> {
    names
        .filter(|names| names.len() == 1)?
        .iter()
        .next()
        .cloned()
}

fn generations(db: &Connection) -> rusqlite::Result<(ModelNames, ModelNames)> {
    let mut by_enum = ModelNames::new();
    let mut by_step = ModelNames::new();
    if !table(db, "gen_metadata")? {
        return Ok((by_enum, by_step));
    }
    let mut stmt =
        db.prepare("SELECT data FROM gen_metadata WHERE data IS NOT NULL ORDER BY idx")?;
    let mut rows = stmt.query([])?;
    let mut pending = Vec::new();
    while let Some(row) = rows.next()? {
        let ValueRef::Blob(blob) = row.get_ref(0)? else {
            continue;
        };
        let Some(gen_meta) = Generation::parse(blob) else {
            continue;
        };
        if let Some((model, name)) = gen_meta.model.zip(gen_meta.name.as_ref()) {
            by_enum.entry(model).or_default().insert(name.clone());
            if model < 1000 {
                by_enum
                    .entry(model + 1000)
                    .or_default()
                    .insert(name.clone());
            }
        }
        if let Some(step) = gen_meta
            .preceding
            .and_then(|s| s.checked_add(1))
            .and_then(|s| u64::try_from(s).ok())
        {
            pending.push((step, gen_meta.name, gen_meta.model));
        }
    }
    for (step, name, model) in pending {
        if let Some(name) = name.or_else(|| unique(by_enum.get(&model?))) {
            by_step.entry(step).or_default().insert(name);
        }
    }
    Ok((by_enum, by_step))
}

fn database(path: &Path, native: bool) -> rusqlite::Result<Vec<Usage>> {
    let mut db = open(path)?;
    let db = db.transaction()?;
    let conversation = db
        .query_row("SELECT cascade_id FROM trajectory_meta LIMIT 1", [], |r| {
            r.get::<_, Option<String>>(0)
        })
        .optional()?
        .flatten()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| {
            path.file_stem()
                .unwrap_or_default()
                .to_string_lossy()
                .into_owned()
        });
    let (enums, steps) = generations(&db)?;
    let project = if table(&db, "trajectory_metadata_blob")? {
        let blob = db
            .query_row(
                "SELECT data FROM trajectory_metadata_blob WHERE id='main' LIMIT 1",
                [],
                |row| row.get::<_, Option<Vec<u8>>>(0),
            )
            .optional()?
            .flatten();
        blob.as_deref()
            .and_then(Message::parse)
            .and_then(|m| m.child(1))
            .and_then(|m| workspace(m.text(1)?, native))
    } else {
        None
    };
    let mut stmt =
        db.prepare("SELECT idx, metadata FROM steps WHERE metadata IS NOT NULL ORDER BY idx")?;
    let mut cursor = stmt.query([])?;
    let mut records = Vec::new();
    while let Some(row) = cursor.next()? {
        let Some(step) = row
            .get::<_, i64>(0)
            .ok()
            .and_then(|step| u64::try_from(step).ok())
        else {
            continue;
        };
        let ValueRef::Blob(blob) = row.get_ref(1)? else {
            continue;
        };
        let Some(meta) = Message::parse(blob) else {
            continue;
        };
        let Some(usage) = meta.child(9) else { continue };
        let fresh = usage.int(2);
        let cached = usage.int(5);
        let reasoning = usage.int(9);
        let output = usage.int(3);
        if [fresh, cached, reasoning, output]
            .iter()
            .all(Option::is_none)
        {
            continue;
        }
        let input = token_sum(&[fresh, cached]);
        let output = output.or_else(|| token_sum(&[usage.int(10), reasoning]));
        let exact = unique(steps.get(&step));
        let mapped = usage.int(1).and_then(|i| unique(enums.get(&i)));
        let model = if exact.is_some() && mapped.is_some() && exact != mapped {
            None
        } else {
            exact.or(mapped)
        };
        let timestamp = [1, 6, 7, 8, 32]
            .into_iter()
            .find_map(|n| meta.child(n)?.time())
            .map(|time| wire_date(time, false, false));
        let tokens = Tokens {
            input: Some(input.unwrap_or(0)),
            output: Some(output.unwrap_or(0)),
            total: token_sum(&[input, output]),
            cached_input: Some(cached.unwrap_or(0)),
            reasoning: Some(reasoning.unwrap_or(0)),
            ..Tokens::default()
        };
        if tokens.positive() && valid(&tokens) {
            records.push(Usage {
                provider: "antigravity",
                thread: conversation.clone(),
                event: step.to_string(),
                timestamp,
                tokens,
                model_vendor: vendor(model.as_deref()),
                model,
                project: project.clone(),
                ..Usage::default()
            });
        }
    }
    Ok(records)
}

pub fn read(path: &Path, native: bool) -> io::Result<Vec<Usage>> {
    if path
        .extension()
        .is_some_and(|f| f.eq_ignore_ascii_case("db"))
    {
        return database(path, native).map_err(io::Error::other);
    }
    let conversation = path
        .ancestors()
        .nth(3)
        .and_then(Path::file_name)
        .unwrap_or_default()
        .to_string_lossy()
        .into_owned();
    let mut rows = Vec::new();
    lines(path, |_, line| {
        if line["type"] != "PLANNER_RESPONSE" {
            return;
        }
        let Some(step) = count(&line["step_index"]) else {
            return;
        };
        let Some(fresh) = count(&line["input_tokens"]) else {
            return;
        };
        let Some(output) = count(&line["output_tokens"]) else {
            return;
        };
        let cache = count(&line["cache_read_tokens"]);
        if native && line["cache_read_tokens"].as_i64().is_some_and(|n| n < 0) {
            return;
        }
        let Some(input) = token_sum(&[Some(fresh), cache]) else {
            return;
        };
        let model = string(&line, "model")
            .filter(|s| named_model(s))
            .map(|name| {
                if name.starts_with("gemini-")
                    && let Some((prefix, effort)) = name.rsplit_once('-')
                    && matches!(
                        effort,
                        "minimal" | "low" | "medium" | "high" | "xhigh" | "max"
                    )
                {
                    prefix.to_owned()
                } else {
                    name
                }
            });
        let tokens = Tokens {
            input: Some(input),
            output: Some(output),
            total: token_sum(&[Some(input), Some(output)]),
            cached_input: cache,
            reasoning: count(
                line.get("reasoning_tokens")
                    .unwrap_or(&line["thinking_tokens"]),
            ),
            ..Tokens::default()
        };
        super::push(
            &mut rows,
            Usage {
                provider: "antigravity",
                thread: conversation.clone(),
                event: step.to_string(),
                timestamp: timestamp(&line["created_at"]),
                model_vendor: vendor(model.as_deref()),
                model,
                tokens,
                ..Usage::default()
            },
        );
    })?;
    Ok(rows)
}

#[derive(Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Summary {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) project: Option<String>,
    #[serde(
        rename = "parentConversationID",
        skip_serializing_if = "Option::is_none"
    )]
    pub(crate) parent: Option<String>,
}

fn read_summaries(db: &Connection, result: &mut HashMap<String, Summary>) -> rusqlite::Result<()> {
    let mut stmt = db.prepare("SELECT name FROM pragma_table_info('conversation_summaries')")?;
    let columns = stmt
        .query_map([], |r| r.get::<_, String>(0))?
        .collect::<rusqlite::Result<HashSet<_>>>()?;
    if columns.contains("conversation_id") {
        let fields = ["title", "workspace_uris", "parent_conversation_id"]
            .map(|col| if columns.contains(col) { col } else { "NULL" })
            .join(",");
        let mut stmt = db.prepare(&format!(
            "SELECT conversation_id,{fields} FROM conversation_summaries"
        ))?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let Ok(id) = row.get::<_, String>(0) else {
                continue;
            };
            if id.is_empty() {
                continue;
            }
            let summary = result.entry(id.clone()).or_default();
            if summary.title.is_none() {
                summary.title = row
                    .get::<_, String>(1)
                    .ok()
                    .map(|s| s.trim().to_owned())
                    .filter(|s| !s.is_empty());
            }
            if summary.project.is_none() {
                summary.project = row
                    .get::<_, String>(2)
                    .ok()
                    .and_then(|s| serde_json::from_str::<Vec<Value>>(&s).ok())
                    .and_then(|refs| refs.iter().find_map(|v| workspace(v.as_str()?, false)));
            }
            if summary.parent.is_none() {
                summary.parent = row
                    .get::<_, String>(3)
                    .ok()
                    .filter(|s| !s.is_empty() && s != &id);
            }
        }
    }
    if table(db, "conversation_parents")? {
        let mut stmt = db.prepare("SELECT conversation_id,parent_id FROM conversation_parents")?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            if let (Ok(id), Ok(parent)) = (row.get::<_, String>(0), row.get::<_, String>(1))
                && !id.is_empty()
                && !parent.is_empty()
                && parent != id
            {
                result.entry(id).or_default().parent.get_or_insert(parent);
            }
        }
    }
    Ok(())
}

pub fn summaries(roots: &[PathBuf]) -> HashMap<String, Summary> {
    let mut result = HashMap::new();
    for root in roots {
        if let Ok(db) = open(&root.join("conversation_summaries.db")) {
            let _ = read_summaries(&db, &mut result);
        }
    }
    result
}
