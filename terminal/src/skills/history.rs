//! A journal stores only the tool/skill pairs changed by an operation. Rolling
//! back one row must leave unrelated later edits to the same skill in place.
use super::*;
use chrono::{DateTime, TimeDelta, Utc};
use uuid::Uuid;

const JOURNAL: &str = "operations.json";

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Change {
    pub slug: String,
    pub target: String,
    pub installed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub original: Option<originals::Original>,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Operation {
    id: String,
    timestamp: DateTime<Utc>,
    kind: String,
    changes: Vec<Change>,
    can_undo: bool,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Journal {
    retention_hours: u16,
    history: Vec<Operation>,
}

impl Default for Journal {
    fn default() -> Self {
        Self {
            retention_hours: 24,
            history: vec![],
        }
    }
}

impl Journal {
    fn prune(&mut self, tools: &[Target]) -> bool {
        let cutoff = Utc::now() - TimeDelta::hours(i64::from(self.retention_hours));
        let size = self.history.len();
        self.history.retain(|op| {
            if op.timestamp >= cutoff {
                return true;
            }
            for pair in &op.changes {
                originals::expire(tools, pair);
            }
            false
        });
        size != self.history.len()
    }

    fn push(&mut self, changes: Vec<Change>, rollback: bool) {
        if changes.is_empty() {
            return;
        }
        let kind = if rollback {
            "rollback"
        } else if changes.iter().all(|pair| pair.installed) {
            "install"
        } else if changes.iter().all(|pair| !pair.installed) {
            "uninstall"
        } else {
            "change"
        };
        self.history.push(Operation {
            id: Uuid::new_v4().to_string(),
            timestamp: Utc::now(),
            kind: kind.into(),
            changes,
            can_undo: !rollback,
        });
    }

    // All callers hold the same skills.lock that protects installation directories.
    fn load(root: &Path, tools: &[Target]) -> Result<Self> {
        if let Some(mut log) = read_json::<Self>(&root.join(JOURNAL))? {
            if log.prune(tools) {
                write_json(root, JOURNAL, &log)?;
            }
            return Ok(log);
        }
        let mut log = Self::default();
        // Preserve an existing one-step undo across the upgrade. Its timestamp is
        // the original receipt's modification time, not the date of migration.
        let legacy = root.join("undo.json");
        if let Some(row) = read_json::<Option<UndoRecord>>(&legacy)?.flatten() {
            let steps = match row {
                UndoRecord::Single(s) => vec![s],
                UndoRecord::Batch(v) => v,
            };
            let mut changes = vec![];
            for step in steps {
                if let Some(entry) = package(root, &step.slug)? {
                    for tool in tools {
                        let installed = managed(&tool.location(&entry).destination, &entry.id);
                        if step.targets.iter().any(|s| s == tool.id) != installed {
                            changes.push(Change {
                                slug: step.slug.clone(),
                                target: tool.id.into(),
                                installed,
                                original: None,
                            });
                        }
                    }
                }
            }
            log.push(changes, false);
            if let Some(op) = log.history.last_mut() {
                op.timestamp = fs::metadata(&legacy)?.modified()?.into();
            }
            log.prune(tools);
            write_json(root, JOURNAL, &log)?;
            fs::remove_file(legacy)?;
        }
        Ok(log)
    }
}

pub(super) fn migrate(root: &Path, tools: &[Target]) -> Result<()> {
    if !root.join(JOURNAL).exists() && root.join("undo.json").is_file() {
        Journal::load(root, tools)?;
    }
    Ok(())
}

pub(super) fn summary(root: &Path, tools: &[Target]) -> Result<Value> {
    let log = Journal::load(root, tools)?;
    let can_undo = log.history.iter().any(|op| op.can_undo);
    let history = log
        .history
        .into_iter()
        .rev()
        .map(serde_json::to_value)
        .collect::<serde_json::Result<Vec<_>>>()?;
    let mut summary = json!({"canUndo": can_undo, "retentionHours": log.retention_hours});
    summary["history"] = Value::Array(history);
    Ok(summary)
}

pub(super) fn retention(root: &Path, tools: &[Target], hours: u16) -> Result<()> {
    if ![24, 168, 720].contains(&hours) {
        return Err("Choose 24 hours, 7 days or 30 days.".into());
    }
    let mut log = Journal::load(root, tools)?;
    log.retention_hours = hours;
    log.prune(tools);
    write_json(root, JOURNAL, &log)
}

pub(super) fn append(root: &Path, tools: &[Target], steps: &[Undo]) -> Result<()> {
    if steps.is_empty() {
        return Ok(());
    }
    let mut log = Journal::load(root, tools)?;
    log.push(
        steps
            .iter()
            .flat_map(|s| s.changes.iter().cloned())
            .collect(),
        false,
    );
    write_json(root, JOURNAL, &log)
}

pub(super) fn undo(root: &Path, tools: &[Target], id: Option<&str>) -> Result<Value> {
    let _lock = lock(root)?;
    let mut log = Journal::load(root, tools)?;
    let index = log
        .history
        .iter()
        .rposition(|op| op.can_undo && id.is_none_or(|id| op.id == id))
        .ok_or("There is no matching skill operation to undo within the history period.")?;
    let mut groups: BTreeMap<&str, Vec<&Change>> = BTreeMap::new();
    let changes = log.history[index].changes.clone();
    let mut applied = Vec::new();
    let result: Result<()> = (|| {
        for pair in &changes {
            if pair.original.is_some() {
                applied.push(originals::reverse(tools, pair)?);
            } else {
                groups.entry(&pair.slug).or_default().push(pair);
            }
        }
        for (slug, pairs) in groups {
            let entry = package(root, slug)?.ok_or("The skill is no longer in the library.")?;
            let mut desired: BTreeSet<&str> = tools
                .iter()
                .filter(|tool| managed(&tool.location(&entry).destination, &entry.id))
                .map(|tool| tool.id)
                .collect();
            for pair in pairs {
                if pair.installed {
                    desired.remove(pair.target.as_str());
                } else {
                    desired.insert(pair.target.as_str());
                }
            }
            apply(root, tools, &entry, desired, None, |step| {
                applied.push(step);
                Ok(())
            })?;
        }
        log.history[index].can_undo = false;
        log.push(
            applied
                .iter()
                .flat_map(|s| s.changes.iter().cloned())
                .collect(),
            true,
        );
        write_json(root, JOURNAL, &log)
    })();
    if let Err(error) = result {
        rollback(root, tools, applied)?;
        return Err(error);
    }
    inventory(root, tools)
}
