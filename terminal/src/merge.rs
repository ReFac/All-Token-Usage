use crate::{providers, state, store};
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
use std::path::Path;

const EPOCH: i64 = 978_307_200;
const META: [&str; 5] = [
    "title",
    "parentConversationID",
    "parentTitle",
    "agentID",
    "isAutomaticReview",
];

pub fn records(root: &Path, readings: Vec<Value>, native: bool) -> Result<usize, String> {
    if readings.is_empty() {
        return Ok(0);
    }
    let rows = readings
        .into_iter()
        .map(normalize)
        .collect::<Result<Vec<_>, _>>()?;
    let mut updates = 0;
    state::update(root, "usage.json", state::Object::new(), |history| {
        let mut priorities: HashMap<Source, u8> = HashMap::new();
        for record in &rows {
            if let Some((key, rank)) = priority(record) {
                let current = priorities.entry(key).or_default();
                *current = (*current).max(rank);
            }
        }
        if !priorities.is_empty() {
            for row in history.values() {
                if let Some((key, rank)) = priority(row)
                    && let Some(current) = priorities.get_mut(&key)
                {
                    *current = (*current).max(rank);
                }
            }
        }
        let before = history.len();
        if !priorities.is_empty() {
            history.retain(|_, row| {
                priority(row)
                    .is_none_or(|(key, rank)| rank >= priorities.get(&key).copied().unwrap_or(0))
            });
        }
        let removed = history.len() != before;
        let mut updated = HashSet::new();
        for mut row in rows {
            if priority(&row)
                .is_some_and(|(key, rank)| rank < priorities.get(&key).copied().unwrap_or(0))
            {
                continue;
            }
            let id = identity(&row);
            if let Some(old) = history.get(&id) {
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
                if *old == row {
                    continue;
                }
            }
            if native {
                updated.insert(id.clone());
            }
            updates += 1;
            history.insert(id, row);
        }
        if native {
            updates = updated.len();
        }
        Ok(removed || updates > 0)
    })?;
    Ok(updates)
}

pub(crate) fn normalize(value: Value) -> Result<Value, String> {
    let record: store::Record =
        serde_json::from_value(value.clone()).map_err(|error| error.to_string())?;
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
    if value.get("timestamp").is_some_and(|value| !value.is_null()) && record.stamp.is_none() {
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
    ["provider", "conversationID", "origin", "eventID"]
        .into_iter()
        .map(|field| {
            let text = row[field].as_str().unwrap_or("");
            format!("{}:{text}", text.len())
        })
        .collect()
}

#[derive(PartialEq, Eq, Hash)]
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
