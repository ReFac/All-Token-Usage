use crate::source_database::open;
use crate::store::Tokens;
use crate::transcript::{Usage, count, lines, string, timestamp, token_sum};
use rusqlite::Connection;
use serde::Serialize;
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::{self, BufReader};
use std::path::Path;

#[derive(Default, Serialize)]
pub struct CodexHistory {
    pub(crate) titles: HashMap<String, String>,
    pub(crate) parents: HashMap<String, String>,
}

fn load_table(db: &Connection, index: &mut CodexHistory) -> rusqlite::Result<()> {
    let mut stmt = db.prepare("SELECT name FROM pragma_table_info('threads')")?;
    let cols = stmt
        .query_map([], |r| r.get::<_, String>(0))?
        .collect::<rusqlite::Result<HashSet<_>>>()?;
    if cols.contains("title") {
        let expression = if cols.contains("name") {
            "coalesce(nullif(name,''),title)"
        } else {
            "title"
        };
        let mut stmt = db.prepare(&format!(
            "SELECT id,substr({expression},1,180) FROM threads"
        ))?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            if let (Ok(id), Ok(title)) = (row.get::<_, String>(0), row.get::<_, String>(1))
                && !title.is_empty()
            {
                index.titles.entry(id).or_insert(title);
            }
        }
    }
    for sql in [
        "SELECT attached_thread_parent_id,id FROM threads WHERE attached_thread_parent_id IS NOT NULL",
        "SELECT parent_thread_id,child_thread_id FROM thread_spawn_edges",
    ] {
        let Ok(mut stmt) = db.prepare(sql) else {
            continue;
        };
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            if let (Ok(parent), Ok(id)) = (row.get::<_, String>(0), row.get::<_, String>(1))
                && !parent.is_empty()
                && !id.is_empty()
                && id != parent
            {
                index.parents.insert(id, parent);
            }
        }
    }
    Ok(())
}

pub fn codex_history(request: &Value) -> io::Result<CodexHistory> {
    let mut history = CodexHistory::default();
    let filename = request["titleFile"]
        .as_str()
        .ok_or_else(|| io::Error::other("Missing Codex session index path."))?;
    let _ = lines(Path::new(filename), |_, value| {
        if let (Some(id), Some(title)) = (string(&value, "id"), string(&value, "thread_name")) {
            history.titles.insert(id, title);
        }
    });
    if let Some(path) = request["database"].as_str()
        && let Ok(db) = open(Path::new(path))
    {
        let _ = load_table(&db, &mut history);
    }
    Ok(history)
}

pub fn opencode_message(path: &Path) -> io::Result<Vec<Usage>> {
    let obj: Value =
        serde_json::from_reader(BufReader::new(File::open(path)?)).map_err(io::Error::other)?;
    let mut result = Vec::new();
    if obj["role"] != "assistant" || !obj["tokens"].is_object() {
        return Ok(result);
    }
    let used = &obj["tokens"];
    let cache = count(&used["cache"]["read"]);
    let write = count(&used["cache"]["write"]);
    let reasoning = count(&used["reasoning"]);
    let input = token_sum(&[count(&used["input"]), cache, write]);
    let raw = count(&used["output"]);
    let reported = count(&used["total"]);
    let output = if reported.is_some() && reported == token_sum(&[input, raw]) {
        raw
    } else {
        token_sum(&[raw, reasoning])
    };
    let parent = path
        .parent()
        .and_then(Path::file_name)
        .unwrap_or_default()
        .to_string_lossy();
    let event = string(&obj, "id").unwrap_or_else(|| {
        path.file_stem()
            .unwrap_or_default()
            .to_string_lossy()
            .into_owned()
    });
    super::push(
        &mut result,
        Usage {
            provider: "opencode",
            thread: string(&obj, "sessionID").unwrap_or_else(|| parent.into_owned()),
            event,
            tokens: Tokens {
                input,
                output,
                reasoning,
                cached_input: cache,
                cache_write: write,
                total: reported.or_else(|| token_sum(&[input, output])),
            },
            timestamp: timestamp(
                obj["time"]
                    .get("completed")
                    .unwrap_or(&obj["time"]["created"]),
            ),
            model: string(&obj, "modelID"),
            model_vendor: string(&obj, "providerID"),
            project: string(&obj["path"], "cwd"),
            ..Usage::default()
        },
    );
    Ok(result)
}
