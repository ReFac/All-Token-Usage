use super::{Remote, Result, execute, execute_request, provider};
use crate::{merge, transcript};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::time::{Duration, Instant};

#[derive(Default)]
pub(crate) struct Collected {
    pub rows: Value,
    pub codex_checkpoint: Value,
}

pub(super) fn fetch(
    remote: &Remote,
    runner: &[String],
    names: &[String],
    checkpoint: Option<&Value>,
) -> Result<Collected> {
    if names.len() > crate::providers::ALL.len() || names.iter().any(|name| !provider(name)) {
        return Err("Invalid remote source.".into());
    }
    if names.is_empty() {
        return Ok(Collected {
            rows: json!([]),
            ..Collected::default()
        });
    }
    let mut request = vec![
        if checkpoint.is_some() {
            "batch-delta"
        } else {
            "batch"
        }
        .to_owned(),
    ];
    request.extend_from_slice(names);
    let deadline = Instant::now() + Duration::from_secs(90);
    let (mut status, mut batch) = execute_request(remote, runner, &request, 90, checkpoint)?;
    if checkpoint.is_some() && matches!(status, 1 | 2) {
        // Older installations still serve full batches.
        request[0] = "batch".into();
        (status, batch) = execute(
            remote,
            runner,
            &request,
            deadline
                .saturating_duration_since(Instant::now())
                .as_secs()
                .max(1),
        )?;
    }
    if status == 2 {
        batch = json!({});
        for name in names {
            let seconds = deadline.saturating_duration_since(Instant::now()).as_secs();
            if seconds == 0 {
                break;
            }
            let request = vec!["scan".to_owned(), "--provider".into(), name.clone()];
            if let Ok((0, records)) = execute(remote, runner, &request, seconds) {
                batch[name] = json!({"records": records});
            }
        }
    } else if status != 0 || !batch.is_object() {
        return Err("The remote collector could not return the requested sources.".into());
    }

    let mut cursor_inventory = if names.iter().any(|n| n == "cursor") {
        let command = ["inventory", "--provider", "cursor"].map(str::to_owned);
        match execute(remote, runner, &command, 60) {
            Ok((0, rows)) => inventory(rows, remote.host),
            _ => None, // Keep the previous inventory on hosts with an older worker.
        }
    } else {
        None
    };
    let mut codex_checkpoint = batch["codexCheckpoint"].take();
    let mut readings = Vec::with_capacity(names.len());
    for name in names {
        let entry = batch.get_mut(name).map(Value::take).unwrap_or_default();
        let mut reading = clean_entry(entry, remote.host, name);
        if name == "codex" && reading["error"] == "Invalid remote source data." {
            codex_checkpoint = Value::Null;
        }
        if name == "cursor"
            && let Some(rows) = cursor_inventory.take()
        {
            reading["inventory"] = Value::Array(rows);
        }
        readings.push(reading);
    }
    if checkpoint.is_none() {
        codex_checkpoint = Value::Null;
    }
    Ok(Collected {
        rows: Value::Array(readings),
        codex_checkpoint,
    })
}

fn clean_entry(mut entry: Value, host: &str, provider: &str) -> Value {
    let mut out = json!({"provider":provider,"host":host,"records":[]});
    let Some(Value::Array(rows)) = entry.get_mut("records").map(Value::take) else {
        out["error"] = json!("Invalid remote source data.");
        return out;
    };
    let mut clean = Vec::with_capacity(rows.len());
    for mut row in rows {
        let stamp = row
            .get("timestamp")
            .filter(|v| !v.is_null())
            .map(transcript::timestamp);
        if stamp == Some(None) {
            out["error"] = json!("Invalid remote source data.");
            return out;
        }
        if let Some(Some(time)) = &stamp {
            row["timestamp"] = json!(time);
        }
        let Ok(mut normalized) = merge::normalize(row) else {
            out["error"] = json!("Invalid remote source data.");
            return out;
        };
        if normalized["provider"] != provider {
            continue;
        }
        normalized["origin"] = json!(host);
        if let Some(Some(time)) = stamp {
            normalized["timestamp"] = json!(time);
        }
        clean.push(normalized);
    }
    out["records"] = Value::Array(clean);
    if entry["failures"].as_u64().unwrap_or_default() > 0 {
        out["error"] = json!("Some sources could not be read.");
    }
    out
}

fn inventory(value: Value, host: &str) -> Option<Vec<Value>> {
    let mut entries = BTreeMap::new();
    for item in value.as_array()? {
        let id = item["conversationID"].as_str().filter(|s| !s.is_empty())?;
        if item["provider"] != "cursor" || item["source"] != "ide" {
            return None;
        }
        let mut row = json!({"provider":"cursor","source":"ide","conversationID":id,"origin":host});
        for key in ["project", "parentConversationID", "title"] {
            if let Some(value) = item[key].as_str().filter(|s| !s.is_empty()) {
                row[key] = json!(value);
            }
        }
        if !item["timestamp"].is_null() {
            row["timestamp"] = json!(transcript::timestamp(&item["timestamp"])?);
        }
        entries.insert(id, row);
    }
    Some(entries.into_values().collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn attributes_and_isolates_remote_reads() {
        let entry = json!({"records":[{"provider":"codex","eventID":"a","conversationID":"x","origin":"wrong","timestamp":"2026-11-29T07:04:03.111Z","tokens":{"input":4,"output":3}}],"failures":1});
        let answer = clean_entry(entry, "server", "codex");
        assert_eq!(
            answer["records"][0]["timestamp"],
            "2026-11-29T07:04:03.111000Z"
        );
        assert_eq!(answer["records"][0]["origin"], "server");
        assert_eq!(answer["error"], "Some sources could not be read.");
        for entry in [
            Value::Null,
            json!({"records":"invalid"}),
            json!({"records":[{"provider":"grok","eventID":"a","conversationID":"x","tokens":{"input":-7}}]}),
        ] {
            assert_eq!(
                clean_entry(entry, "server", "grok")["error"],
                "Invalid remote source data."
            );
        }
        assert!(clean_entry(json!({"records":[]}), "server", "claude")["error"].is_null());
        let rows=inventory(json!([{"provider":"cursor","source":"ide","conversationID":"root"},{"provider":"cursor","source":"ide","conversationID":"child","parentConversationID":"root","origin":"untrusted"}]),"server").unwrap();
        assert_eq!(rows[0]["parentConversationID"], "root");
        assert_eq!(rows[0]["origin"], "server");
        assert!(inventory(json!([{}]), "server").is_none());
        assert_eq!(inventory(json!([]), "server").unwrap().len(), 0);
    }
}
