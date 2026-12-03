use super::{
    PROVIDER_QUOTA, origin,
    quotas::{array, now, reference},
};
use crate::{performance, providers, state, store};
use serde_json::{Value, json};
use std::{collections::BTreeMap, path::Path};
type Result<T> = std::result::Result<T, String>;

fn clean_text(v: &Value, limit: usize) -> Value {
    json!(
        v.as_str()
            .map(|s| s.chars().filter(|c| !c.is_control()).collect::<String>())
            .map(|s| s.trim().chars().take(limit).collect::<String>())
            .filter(|s| !s.is_empty())
    )
}
fn counted(v: &Value) -> u64 {
    v.as_u64().filter(|v| *v <= i64::MAX as u64).unwrap_or(0)
}
fn number(v: &Value) -> Option<f64> {
    v.as_f64()
        .or_else(|| v.as_str()?.parse::<f64>().ok())
        .filter(|v| v.is_finite())
}

pub(crate) fn default_poll_seconds(payload: &Value) -> u64 {
    payload[performance::POLLING_KEY]
        .as_u64()
        .filter(|&seconds| matches!(seconds, 900 | 1800 | 2700))
        .unwrap_or(performance::STANDARD_POLL)
}

pub(crate) fn poll_seconds(payload: &Value, id: &str, metric: &str) -> Option<u64> {
    payload["polling"].get(id).map_or_else(
        || Some(default_poll_seconds(payload)),
        |row| row[metric].as_u64(),
    )
}

pub fn clean(payload: &Value) -> Result<Value> {
    if !payload.is_object() {
        return Err("Invalid host settings response.".into());
    }
    let default_poll = default_poll_seconds(payload);
    let default_live = payload[performance::LIVE_KEY]
        .as_u64()
        .filter(|&seconds| matches!(seconds, 15 | 30 | 60))
        .unwrap_or(performance::STANDARD_LIVE);
    let mut sources = state::Object::new();
    let mut polling = state::Object::new();
    for &(id, _) in providers::ALL {
        if let Some(row) = payload["sources"].get(id).filter(|v| v.is_object()) {
            let pref = &row["preference"];
            let mode = pref["mode"]
                .as_str()
                .filter(|mode| matches!(*mode, "added" | "removed"))
                .unwrap_or("automatic");
            sources.insert(id.into(),json!({"provider":id,"detected":row["detected"]==true,
                "files":counted(&row["files"]),"events":counted(&row["events"]),"failures":counted(&row["failures"]),
                "note":clean_text(&row["note"],900),"executablePath":clean_text(&row["executablePath"],4096),"preference":{"mode":mode,"path":clean_text(&pref["path"],4096)}}));
        }
        if let Some(row) = payload["polling"].get(id).filter(|v| v.is_object()) {
            let mut fields = state::Object::new();
            for key in ["quotaSeconds", "usageSeconds"] {
                if let Some(v) = row.get(key) {
                    fields.insert(
                        key.into(),
                        if v.is_null() || v.as_u64().is_some_and(|s| (15..=86400).contains(&s)) {
                            v.clone()
                        } else {
                            json!(default_poll)
                        },
                    );
                }
            }
            polling.insert(id.into(), fields.into());
        }
    }
    let mut accounts = vec![];
    for row in array(&payload["accounts"]).iter().take(500) {
        let Some(id) = row["provider"]
            .as_str()
            .filter(|id| PROVIDER_QUOTA.contains(id))
        else {
            continue;
        };
        let status = &row["status"];
        let identity = row["identityKey"]
            .as_str()
            .filter(|s| s.len() == 64 && s.bytes().all(|b| matches!(b,b'0'..=b'9'|b'a'..=b'f')));
        let wins:Vec<_>=array(&status["windows"]).iter().take(100).filter_map(|w|{
            let name=clean_text(&w["name"],240);
            if name.is_null(){return None;}
            Some(json!({"name":name,"usedPercent":number(&w["usedPercent"])?.clamp(0.,100.),"resetsAt":reference(&w["resetsAt"]),
                "durationMinutes":w["durationMinutes"].as_u64().filter(|v|*v>0&&*v<=i64::MAX as u64),
                "remainingAmount":number(&w["remainingAmount"]),"limitAmount":number(&w["limitAmount"]),"unit":clean_text(&w["unit"],80)}))
        }).collect();
        accounts.push(json!({"provider":id,"profileID":clean_text(&row["profileID"],80),"identityKey":identity,
            "label":clean_text(&row["label"],160),"isSelected":row["isSelected"]==true,
            "status":{"provider":id,"windows":wins,"checkedAt":reference(&status["checkedAt"]),
                      "executablePath":clean_text(&status["executablePath"],4096),"message":clean_text(&status["message"],900),"planName":clean_text(&status["planName"],160)}}));
    }
    let live = payload["liveSpeedSeconds"]
        .as_u64()
        .filter(|n| (15..=600).contains(n));
    Ok(json!({
        "sources": sources, "polling": polling, "accounts": accounts,
        "checkedAt": reference(&payload["checkedAt"]),
        "defaultPollingSeconds": default_poll, "defaultLiveSpeedSeconds": default_live, "liveSpeedSeconds": live
    }))
}

pub(crate) fn save(root: &Path, results: &BTreeMap<String, Result<Value>>) -> Result<()> {
    state::update(root, "observations.json", state::Object::new(), |fields| {
        let config = state::settings(root).map_err(|e| e.to_string())?;
        let mut changed = false;
        for (host, response) in results {
            if !array(&config["remoteHosts"])
                .iter()
                .any(|h| h["destination"] == host.as_str())
            {
                continue;
            }
            let readings = fields
                .entry("hostSettings")
                .or_insert_with(|| json!({}))
                .as_object_mut()
                .ok_or("Invalid host settings cache.")?;
            match response {
                Ok(data)
                    if readings
                        .get(host)
                        .and_then(|r| r["checkedAt"].as_f64())
                        .unwrap_or(0.)
                        <= data["checkedAt"].as_f64().unwrap_or(0.) =>
                {
                    readings.insert(host.clone(), data.clone());
                    if let Some(errors) = fields
                        .get_mut("hostSettingsStatus")
                        .and_then(Value::as_object_mut)
                    {
                        errors.remove(host);
                    }
                    changed = true;
                }
                Err(error) => {
                    fields
                        .entry("hostSettingsStatus")
                        .or_insert_with(|| json!({}))
                        .as_object_mut()
                        .ok_or("Invalid host status cache.")?
                        .insert(host.clone(), json!(error));
                    changed = true;
                }
                _ => {}
            }
        }
        Ok(changed)
    })?;
    Ok(())
}

fn cadence(value: &Value, max: u64, allows_off: bool) -> Result<String> {
    if value.is_null()
        || value
            .as_str()
            .is_some_and(|s| s.trim().eq_ignore_ascii_case("default"))
    {
        return Ok("default".into());
    }
    let seconds = super::seconds(&if value.is_number() {
        json!(value.to_string())
    } else {
        value.clone()
    })?;
    if allows_off && seconds.is_null() {
        return Ok("off".into());
    }
    Ok(super::integers(&seconds, 15, max, "polling interval")?.to_string())
}

pub fn fetch(root: &Path, params: &Value, edit: bool) -> Result<Value> {
    let default = json!("all");
    let selection = origin(params.get("origin").unwrap_or(&default))?;
    if !edit && selection == "local" {
        return Ok(json!({}));
    }
    let config = state::settings(root).map_err(|e| e.to_string())?;
    let mut hosts: Vec<_> = array(&config["remoteHosts"])
        .iter()
        .filter_map(|h| h["destination"].as_str())
        .filter(|h| selection == "all" || selection.strip_prefix("remote:") == Some(*h))
        .collect();
    if edit && selection.strip_prefix("remote:").is_none() || selection != "all" && hosts.is_empty()
    {
        return Err("Choose a configured SSH host.".into());
    }
    let mut flags = vec![];
    if edit {
        for (key, flag) in [
            ("usageMinutes", "--usage-seconds"),
            ("quotaMinutes", "--quota-seconds"),
        ] {
            if let Some(value) = params.get(key).filter(|v| !v.is_null()) {
                let text = cadence(value, 86_400, true)?;
                flags.extend([flag.into(), text]);
            }
        }
        if !flags.is_empty() {
            let wanted = params
                .get("provider")
                .map(|v| v.as_str().ok_or("Invalid provider."))
                .transpose()?
                .unwrap_or("all");
            let provider = if wanted == "all" {
                "all"
            } else {
                providers::identify(wanted).ok_or("Invalid provider.")?
            };
            flags.extend(["--polling-provider".into(), provider.into()]);
        }
        if let Some(value) = params.get("liveMinutes") {
            flags.extend(["--live-seconds".into(), cadence(value, 600, false)?]);
        }
        if flags.is_empty() {
            return Err("Choose a polling interval.".into());
        }
    } else if params
        .get("refresh")
        .map(|v| v.as_bool().ok_or("Invalid refresh option."))
        .transpose()?
        .unwrap_or(false)
    {
        flags.push("--refresh".into());
    } else {
        let observations: Value =
            store::read(root, "observations.json").map_err(|e| e.to_string())?;
        let age = now();
        hosts.retain(|h| {
            let cached = &observations["hostSettings"][h];
            let debounce =
                60. * default_poll_seconds(cached) as f64 / performance::STANDARD_POLL as f64;
            cached["checkedAt"]
                .as_f64()
                .is_none_or(|t| age - t >= debounce)
        });
    }
    let mut responses = BTreeMap::new();
    let cursor = std::sync::atomic::AtomicUsize::new(0);
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::scope(|scope| {
        for _ in 0..hosts.len().min(performance::ssh_poll_workers()) {
            let tx = tx.clone();
            let cursor = &cursor;
            let hosts = &hosts;
            let flags = &flags;
            scope.spawn(move || {
                while let Some(&host) =
                    hosts.get(cursor.fetch_add(1, std::sync::atomic::Ordering::Relaxed))
                {
                    let result = crate::ssh::metadata(host, flags).and_then(|d| clean(&d));
                    let _ = tx.send((host.to_owned(), result));
                }
            });
        }
    });
    drop(tx);
    responses.extend(rx);
    if edit {
        let row = responses
            .values()
            .next()
            .ok_or("Unknown host.")?
            .as_ref()
            .map_err(Clone::clone)?
            .clone();
        save(root, &responses)?;
        return Ok(row);
    }
    if !responses.is_empty() {
        save(root, &responses)?;
    }
    Ok(Value::Object(
        responses
            .into_iter()
            .map(|(host, r)| (host, json!(r.err().unwrap_or_else(|| "Connected".into()))))
            .collect(),
    ))
}
