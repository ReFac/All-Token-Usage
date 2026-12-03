use crate::{providers, state, store};
use serde::de::{Deserializer, Error as _, SeqAccess, Visitor};
use serde_json::value::{RawValue, to_raw_value};
use serde_json::{Value, json};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fmt::Write as _;
use std::io::Read;
use std::path::Path;

const EPOCH: i64 = 978_307_200;
const META: [&str; 5] = [
    "title",
    "parentConversationID",
    "parentTitle",
    "agentID",
    "isAutomaticReview",
];

type PendingRecord = (String, Box<RawValue>, Option<(Source, u8)>);

#[derive(Default)]
pub(crate) struct UsageUpdates {
    rows: Vec<PendingRecord>,
    priorities: HashMap<Source, u8>,
}

pub fn records(root: &Path, readings: Vec<Value>, native: bool) -> Result<usize, String> {
    let mut updates = UsageUpdates::default();
    updates.extend(readings)?;
    updates.commit(root, native)
}

pub(crate) fn read_records(root: &Path, input: impl Read, native: bool) -> Result<usize, String> {
    struct Rows;
    impl<'de> Visitor<'de> for Rows {
        type Value = UsageUpdates;

        fn expecting(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            formatter.write_str("an array of usage records")
        }

        fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<UsageUpdates, A::Error> {
            let mut updates = UsageUpdates::default();
            while let Some(row) = seq.next_element()? {
                updates.push(row).map_err(A::Error::custom)?;
            }
            Ok(updates)
        }
    }
    let mut reader = serde_json::Deserializer::from_reader(input);
    let updates = reader
        .deserialize_seq(Rows)
        .map_err(|error| error.to_string())?;
    reader.end().map_err(|error| error.to_string())?;
    updates.commit(root, native)
}

impl UsageUpdates {
    pub(crate) fn len(&self) -> usize {
        self.rows.len()
    }

    pub(crate) fn push(&mut self, value: Value) -> Result<(), String> {
        let row = normalize(value)?;
        let rank = priority(&row);
        if let Some((key, rank)) = &rank {
            let current = self.priorities.entry(key.clone()).or_default();
            *current = (*current).max(*rank);
        }
        self.rows.push((identity(&row), raw(&row)?, rank));
        Ok(())
    }

    pub(crate) fn extend(
        &mut self,
        readings: impl IntoIterator<Item = Value>,
    ) -> Result<(), String> {
        readings.into_iter().try_for_each(|row| self.push(row))
    }

    pub(crate) fn commit(self, root: &Path, native: bool) -> Result<usize, String> {
        let Self {
            rows,
            mut priorities,
        } = self;
        if rows.is_empty() {
            return Ok(0);
        }
        let mut updates = 0;
        // Keep history compact and deserialize only rows whose fields participate in this update.
        state::update_document(
            root,
            "usage.json",
            BTreeMap::<String, Box<RawValue>>::new(),
            |history| {
                if !priorities.is_empty() {
                    for row in history.values() {
                        if let Some((key, rank)) = priority(&parse(row)?)
                            && let Some(current) = priorities.get_mut(&key)
                        {
                            *current = (*current).max(rank);
                        }
                    }
                }
                let before = history.len();
                if !priorities.is_empty() {
                    history.retain(|_, row| {
                        parse(row)
                            .ok()
                            .and_then(|row| priority(&row))
                            .is_none_or(|(key, rank)| {
                                rank >= priorities.get(&key).copied().unwrap_or(0)
                            })
                    });
                }
                let removed = history.len() != before;
                let mut updated = HashSet::new();
                for (id, mut value, rank) in rows {
                    if rank.is_some_and(|(key, rank)| {
                        rank < priorities.get(&key).copied().unwrap_or(0)
                    }) {
                        continue;
                    }
                    if let Some(old) = history.get(&id) {
                        if old.get() == value.get() {
                            continue;
                        }
                        let (old, mut row) = (parse(old)?, parse(&value)?);
                        if !native
                            && row["provider"] == "claude"
                            && old["tokens"]["output"].as_u64().unwrap_or(0)
                                > row["tokens"]["output"].as_u64().unwrap_or(0)
                        {
                            continue;
                        }
                        for field in META {
                            if row.get(field).is_none()
                                && let Some(value) = old.get(field).filter(|value| !value.is_null())
                            {
                                row[field] = value.clone();
                            }
                        }
                        if old == row {
                            continue;
                        }
                        value = raw(&row)?;
                    }
                    if native {
                        updated.insert(id.clone());
                    }
                    updates += 1;
                    history.insert(id, value);
                }
                if native {
                    updates = updated.len();
                }
                Ok(removed || updates > 0)
            },
        )?;
        Ok(updates)
    }
}

fn parse(row: &RawValue) -> Result<Value, String> {
    serde_json::from_str(row.get()).map_err(|error| error.to_string())
}

fn raw(row: &Value) -> Result<Box<RawValue>, String> {
    to_raw_value(row).map_err(|error| error.to_string())
}

pub(crate) fn normalize(value: Value) -> Result<Value, String> {
    let has_timestamp = value.get("timestamp").is_some_and(|value| !value.is_null());
    let record: store::Record = serde_json::from_value(value).map_err(|error| error.to_string())?;
    let counts = &record.tokens;
    let amounts = [
        counts.total,
        counts.input,
        counts.output,
        counts.cached_input,
        counts.cache_write,
        counts.reasoning,
    ];
    if !providers::ALL
        .iter()
        .any(|(id, _)| *id == record.location.provider)
        || record.event_id.is_empty()
        || record.location.id.is_empty()
        || amounts.iter().all(Option::is_none)
        || amounts
            .into_iter()
            .flatten()
            .any(|value| value > i64::MAX as u64)
        || counts.input.is_some_and(|input| {
            counts.cached_input.unwrap_or(0) + counts.cache_write.unwrap_or(0) > input
        })
        || counts
            .output
            .is_some_and(|output| counts.reasoning.unwrap_or(0) > output)
        || record
            .cache_write_long
            .is_some_and(|amount| amount > counts.cache_write.unwrap_or(0))
        || record
            .reported_cost_usd
            .is_some_and(|amount| amount < rust_decimal::Decimal::ZERO)
    {
        return Err("Invalid usage event.".into());
    }
    if has_timestamp && record.stamp.is_none() {
        return Err("Invalid usage timestamp.".into());
    }
    let mut out = serde_json::to_value(&record).map_err(|error| error.to_string())?;
    if let Some(stamp) = record.stamp {
        out["timestamp"] = json!(
            (stamp.timestamp() - EPOCH) as f64
                + stamp.timestamp_subsec_micros() as f64 / 1_000_000.0
        );
    }
    Ok(out)
}

pub(crate) fn identity(row: &Value) -> String {
    let mut key = String::new();
    for field in ["provider", "conversationID", "origin", "eventID"] {
        let text = row[field].as_str().unwrap_or("");
        let _ = write!(key, "{}:{text}", text.len());
    }
    key
}

#[derive(Clone, PartialEq, Eq, Hash)]
pub(crate) struct Source {
    provider: String,
    conversation: String,
    origin: Option<String>,
    day: Option<i64>,
}

pub(crate) fn priority(row: &Value) -> Option<(Source, u8)> {
    let provider = row["provider"].as_str()?;
    let prefix = row["eventID"].as_str()?.split(':').next()?;
    let (rank, day) = match (provider, prefix) {
        ("grok", "native-turn") => (3, None),
        ("grok", "native-update") => (2, None),
        ("grok", "headless") => (1, None),
        ("cursor", prefix) if row["source"] == "ide" => {
            let rank = match prefix {
                "cursor-dashboard" => 1,
                "cursor-hook" => 2,
                _ => 3,
            };
            let day = row["timestamp"]
                .as_f64()
                .map(|seconds| (seconds / 86_400.0).floor() as i64)
                .or_else(|| {
                    chrono::DateTime::parse_from_rfc3339(row["timestamp"].as_str()?)
                        .ok()
                        .map(|time| (time.timestamp() - EPOCH).div_euclid(86_400))
                });
            (rank, day)
        }
        _ => return None,
    };
    Some((
        Source {
            provider: provider.into(),
            conversation: row["conversationID"].as_str()?.into(),
            origin: row["origin"].as_str().map(str::to_owned),
            day,
        },
        rank,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn history_keeps_unknown_fields_and_does_not_rewrite_equal_rows() {
        let temp = tempfile::tempdir().unwrap();
        let row = json!({
            "provider": "codex", "conversationID": "fixture", "eventID": "one",
            "tokens": {"output": 20}, "title": "Saved title"
        });
        let legacy = json!({"futureField": ["value", 42]});
        let original = serde_json::to_string_pretty(&BTreeMap::from([
            (identity(&row), row.clone()),
            ("legacy-key".into(), legacy.clone()),
        ]))
        .unwrap();
        let file = temp.path().join("usage.json");
        std::fs::write(&file, &original).unwrap();
        let incomplete = format!("[{row},");
        assert!(read_records(temp.path(), incomplete.as_bytes(), true).is_err());
        assert_eq!(records(temp.path(), vec![row.clone()], true).unwrap(), 0);
        assert_eq!(std::fs::read_to_string(&file).unwrap(), original);

        let mut changed = row;
        changed.as_object_mut().unwrap().remove("title");
        changed["tokens"]["output"] = json!(30);
        let id = identity(&changed);
        assert_eq!(records(temp.path(), vec![changed], true).unwrap(), 1);
        let history: state::Object = store::read(temp.path(), "usage.json").unwrap();
        assert_eq!(history["legacy-key"], legacy);
        assert_eq!(history[&id]["title"], "Saved title");
        assert_eq!(history[&id]["tokens"]["output"], 30);
    }

    #[test]
    fn merges_idempotently_and_prioritizes_native_grok_turns() {
        let temp = tempfile::tempdir().unwrap();
        let row = |event, tokens| json!({"provider": "grok", "conversationID": "fixture", "eventID": event, "tokens": {"output": tokens}});
        assert_eq!(
            records(temp.path(), vec![row("headless:1", 10)], false).unwrap(),
            1
        );
        assert_eq!(
            records(temp.path(), vec![row("native-turn:1", 20)], false).unwrap(),
            1
        );
        assert_eq!(
            records(
                temp.path(),
                vec![row("headless:1", 10), row("native-turn:1", 20)],
                false
            )
            .unwrap(),
            0
        );
        let store = store::read::<state::Object>(temp.path(), "usage.json").unwrap();
        assert_eq!(store.len(), 1);
        assert_eq!(store.values().next().unwrap()["tokens"]["output"], 20);
    }
}
