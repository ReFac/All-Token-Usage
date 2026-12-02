use crate::source_database::open;
use crate::store::{Stamp, wire_date};
use crate::transcript::stamp;
use rusqlite::{Row, types::ValueRef};
use serde_json::{Value, json};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::Path;

const INDEX: &str =
    "SELECT id,title,updated_at FROM conversations WHERE source='local' AND id IS NOT NULL";
const COMPOSERS: &str = "
    SELECT substr(key,14),json_extract(CAST(value AS TEXT),'$.name'),
        json_extract(CAST(value AS TEXT),'$.createdAt'),json_extract(CAST(value AS TEXT),'$.lastUpdatedAt'),
        COALESCE(json_extract(CAST(value AS TEXT),'$.workspaceIdentifier.uri.fsPath'),
                 json_extract(CAST(value AS TEXT),'$.workspaceIdentifier.configPath.fsPath')),
        json_extract(CAST(value AS TEXT),'$.isDraft'),json_type(CAST(value AS TEXT),'$.subagentInfo'),
        json_extract(CAST(value AS TEXT),'$.isBestOfNSubcomposer'),
        json_extract(CAST(value AS TEXT),'$.subagentInfo.parentComposerId'),
        json_extract(CAST(value AS TEXT),'$.subagentInfo.rootParentConversationId')
    FROM cursorDiskKV WHERE key >= 'composerData:' AND key < 'composerData;' AND json_valid(CAST(value AS TEXT))";

#[derive(Default)]
struct Reading {
    files: usize,
    failures: usize,
}

impl Reading {
    fn visit(&mut self, path: &Path, query: &str, mut visit: impl FnMut(&Row)) -> bool {
        if !path.is_file() {
            return false;
        }
        self.files += 1;
        let mut read = || -> rusqlite::Result<()> {
            let db = open(path)?;
            let mut statement = db.prepare(query)?;
            let mut rows = statement.query([])?;
            while let Some(row) = rows.next()? {
                visit(row);
            }
            Ok(())
        };
        let success = read().is_ok();
        self.failures += usize::from(!success);
        success
    }
}

fn text(row: &Row, col: usize) -> Option<String> {
    row.get::<_, String>(col).ok().filter(|s| !s.is_empty())
}

fn local_id(row: &Row, col: usize) -> Option<String> {
    text(row, col).filter(|s| !s.starts_with("bc-"))
}

fn date(row: &Row, col: usize) -> Option<Stamp> {
    let field = match row.get_ref(col).ok()? {
        ValueRef::Integer(n) if n > 0 => json!(n),
        ValueRef::Real(n) if n > 0.0 => json!(n),
        ValueRef::Text(bytes) => {
            let value = std::str::from_utf8(bytes).ok()?;
            value
                .parse::<f64>()
                .ok()
                .filter(|n| *n > 0.0)
                .map_or_else(|| json!(value), |n| json!(n))
        }
        _ => return None,
    };
    stamp(&field)
}

#[derive(Default)]
struct Entry {
    title: Option<String>,
    project: Option<String>,
    timestamp: Option<Stamp>,
    parent: Option<String>,
}

struct Composer {
    entry: Entry,
    created: Option<Stamp>,
    parents: Vec<String>,
}

pub fn inventory(root: &Path) -> Value {
    let mut reading = Reading::default();
    let mut entries = BTreeMap::new();
    let indexed = reading.visit(&root.join("conversation-search.db"), INDEX, |row| {
        if let Some(id) = local_id(row, 0) {
            entries.insert(
                id,
                Entry {
                    title: text(row, 1),
                    timestamp: date(row, 2),
                    ..Entry::default()
                },
            );
        }
    });
    let mut known: HashSet<_> = entries.keys().cloned().collect();
    let mut children: HashMap<String, Vec<String>> = HashMap::new();
    let mut composers = HashMap::new();
    reading.visit(&root.join("state.vscdb"), COMPOSERS, |row| {
        let Some(id) = local_id(row, 0) else { return };
        let parents: Vec<_> = [8, 9]
            .into_iter()
            .filter_map(|col| local_id(row, col))
            .filter(|p| p != &id)
            .collect();
        if !row.get::<_, bool>(5).unwrap_or(false) && !row.get::<_, bool>(7).unwrap_or(false) {
            if !indexed && text(row, 6).as_deref() != Some("object") {
                known.insert(id.clone());
            }
            for parent in &parents {
                children.entry(parent.clone()).or_default().push(id.clone());
            }
        }
        composers.insert(
            id,
            Composer {
                entry: Entry {
                    title: text(row, 1),
                    project: text(row, 4),
                    timestamp: date(row, 3),
                    parent: None,
                },
                created: date(row, 2),
                parents,
            },
        );
    });
    let mut pending: Vec<_> = known.iter().cloned().collect();
    while let Some(parent) = pending.pop() {
        for child in children.remove(&parent).into_iter().flatten() {
            if known.insert(child.clone()) {
                pending.push(child);
            }
        }
    }
    for id in &known {
        if let Some(composer) = composers.remove(id) {
            let entry = entries.entry(id.clone()).or_default();
            entry.title = entry.title.take().or(composer.entry.title);
            entry.project = composer.entry.project;
            entry.timestamp = entry
                .timestamp
                .max(composer.entry.timestamp)
                .or(composer.created);
            entry.parent = composer.parents.into_iter().find(|p| known.contains(p));
        }
    }
    let inventory: Vec<_> = entries
        .into_iter()
        .map(|(id, entry)| {
            let mut row = json!({"provider": "cursor", "conversationID": id, "source":"ide"});
            for (key, field) in [
                ("title", entry.title),
                ("project", entry.project),
                (
                    "timestamp",
                    entry.timestamp.map(|d| wire_date(d, false, false)),
                ),
                ("parentConversationID", entry.parent),
            ] {
                if let Some(value) = field {
                    row[key] = Value::String(value);
                }
            }
            row
        })
        .collect();
    json!({"inventory": inventory, "files":reading.files, "failures":reading.failures})
}
