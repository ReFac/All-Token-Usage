//! Cursor's account-wide billing ledger is separate from local conversation totals.
//! Only provider events that match a known IDE conversation may join local usage.
mod events;

use crate::{desktop_rpc, state, store::Stamp, transcript};
use chrono::{Days, Utc};
use events::Events;
use serde_json::{Value, json};
use std::{
    collections::HashSet,
    path::Path,
    time::{Duration, Instant},
};

const AUTH: &str =
    "Cursor rejected this session. Sign in again or update the saved session cookie.";
const UNAVAILABLE: &str = "Cursor dashboard token usage is temporarily unavailable.";
const INCOMPLETE: &str = "Cursor dashboard returned an incomplete usage history.";
const LOGIN: &str = "Sign in to Cursor to load dashboard token usage.";

fn fetch(cookie: &str, ids: &HashSet<String>, start: Stamp, end: Stamp) -> Value {
    let client: ureq::Agent = ureq::Agent::config_builder()
        .max_redirects(0)
        .http_status_as_error(false)
        .timeout_global(Some(Duration::from_secs(10)))
        .build()
        .into();
    let deadline = Instant::now() + Duration::from_secs(35);
    let response = |mut r: ureq::http::Response<ureq::Body>| -> Result<Value, &'static str> {
        if matches!(r.status().as_u16(), 401 | 403) {
            return Err(AUTH);
        }
        if !r.status().is_success() {
            return Err(UNAVAILABLE);
        }
        let bytes = r
            .body_mut()
            .with_config()
            .limit(8_388_608)
            .read_to_vec()
            .map_err(|_| UNAVAILABLE)?;
        serde_json::from_slice(&bytes).map_err(|_| UNAVAILABLE)
    };
    let load = || -> Result<Value, &'static str> {
        let mut pages = HashSet::new();
        let mut after = None::<String>;
        let mut events = Events::new(start, end, ids);
        for _ in 0..64 {
            if Instant::now() >= deadline {
                break;
            }
            let mut req = client
                .get("https://cursor.com/api/dashboard/v2/query-billing-items")
                .header("Cookie", cookie)
                .header("Accept", "application/json")
                .header("Origin", "https://cursor.com")
                .header("Referer", "https://cursor.com/dashboard/usage")
                .query("scope", "user")
                .query("startTime", start.to_rfc3339())
                .query("endTime", end.to_rfc3339())
                .query("pageSize", "500");
            if let Some(a) = &after {
                req = req.query("cursor", a);
            }
            let data = response(req.call().map_err(|_| UNAVAILABLE)?)?;
            let rows = data["data"].as_array().ok_or(UNAVAILABLE)?;
            let more = data["pagination"]["hasMore"].as_bool().ok_or(UNAVAILABLE)?;
            for row in rows {
                events.add(row);
            }
            if !more {
                return Ok(events.result());
            }
            let next = data["pagination"]["nextCursor"]
                .as_str()
                .filter(|s| !s.is_empty() && s.len() <= 4096)
                .ok_or(INCOMPLETE)?;
            if !pages.insert(next.to_owned()) {
                break;
            }
            after = Some(next.to_owned());
        }
        Err(INCOMPLETE)
    };
    let mut data = match load() {
        Ok(report) => report,
        Err(message @ (AUTH | INCOMPLETE)) => return json!({"records":[],"message":message}),
        Err(message) => json!({"records":[],"message":message}),
    };
    let mut unresolved = ids.clone();
    if let Some(records) = data["records"].as_array() {
        for r in records {
            if let Some(id) = r["conversationID"].as_str() {
                unresolved.remove(id);
            }
        }
    }
    if unresolved.is_empty() {
        return data;
    }
    let mut items = Vec::new();
    for page in 1..=10 {
        if Instant::now() >= deadline {
            break;
        }
        let body = json!({"page":page,"pageSize":100,"teamId":0,"startDate":start.timestamp_millis().to_string(),"endDate":end.timestamp_millis().to_string()});
        let Ok(raw) = client
            .post("https://cursor.com/api/dashboard/get-filtered-usage-events")
            .header("Cookie", cookie)
            .header("Accept", "application/json")
            .header("Content-Type", "application/json")
            .header("Origin", "https://cursor.com")
            .header("Referer", "https://cursor.com/dashboard/usage")
            .send(body.to_string().as_str())
        else {
            break;
        };
        let Ok(result) = response(raw) else {
            break;
        };
        let Some(rows) = result
            .get("usageEventsDisplay")
            .or_else(|| result.get("usageEvents"))
            .and_then(Value::as_array)
        else {
            break;
        };
        let more = result["pagination"]["hasNextPage"]
            .as_bool()
            .or_else(|| transcript::count(&result["totalUsageEventsCount"]).map(|n| page * 100 < n))
            .unwrap_or(rows.len() >= 100);
        // Retain only possible matches; the legacy endpoint may return the entire team's activity.
        items.extend(
            rows.iter()
                .filter(|r| {
                    r.get("conversationId")
                        .or_else(|| r.get("conversation_id"))
                        .and_then(Value::as_str)
                        .is_some_and(|id| unresolved.contains(id))
                })
                .cloned(),
        );
        if !more {
            data["records"].as_array_mut().unwrap().extend(
                events::legacy(&items, start, end, &unresolved)
                    .iter()
                    .map(|r| json!(r)),
            );
            break;
        }
        if rows.is_empty() {
            break;
        }
    }
    data
}

fn dates(end: Stamp) -> Stamp {
    (end.date_naive() - Days::new(29))
        .and_hms_opt(0, 0, 0)
        .unwrap()
        .and_utc()
}
pub(crate) fn request(request: &Value) -> Result<Value, String> {
    let end = transcript::stamp(&request["end"]).unwrap_or_else(Utc::now);
    let start = transcript::stamp(&request["start"]).unwrap_or_else(|| dates(end));
    if start > end {
        return Err("The start date must precede the end date.".into());
    }
    let ids = request["localIDEIDs"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .map(str::to_owned)
        .collect();
    match request["action"].as_str() {
        Some("fetch") => {
            let cookie = request["cookie"]
                .as_str()
                .filter(|s| s.len() <= 32768 && !s.chars().any(char::is_control))
                .and_then(|s| {
                    s.split(';').map(str::trim).find(|s| {
                        s.strip_prefix("WorkosCursorSessionToken=")
                            .is_some_and(|v| !v.is_empty())
                    })
                });
            let mut result = cookie.map_or_else(
                || json!({"records":[],"message":LOGIN}),
                |c| fetch(c, &ids, start, end),
            );
            result["credential"] = json!(cookie.map(desktop_rpc::cursor_fingerprint));
            result["checkedAt"] = json!(end.timestamp_micros() as f64 / 1_000_000.);
            Ok(result)
        }
        Some(action @ ("parse" | "legacy")) => {
            let rows = request["rows"]
                .as_array()
                .ok_or("Expected an array of billing events.")?;
            if action == "legacy" {
                return Ok(json!({"records":events::legacy(rows,start,end,&ids)}));
            }
            let mut events = Events::new(start, end, &ids);
            for row in rows {
                events.add(row);
            }
            Ok(events.result())
        }
        _ => Err("Unknown billing operation.".into()),
    }
}
pub(crate) fn refresh(root: &Path, ids: &HashSet<String>) -> Result<Vec<Value>, String> {
    let session = desktop_rpc::selected_cursor_session(root)?;
    refresh_with_session(root, ids, &session)
}

pub(crate) fn refresh_with_session(
    root: &Path,
    ids: &HashSet<String>,
    session: &desktop_rpc::CursorSession,
) -> Result<Vec<Value>, String> {
    let end = Utc::now();
    let started = end.timestamp_micros() as f64 / 1_000_000.;
    let reading = session.cookie.as_deref().map_or_else(
        || json!({"message":session.message.unwrap_or(LOGIN),"records":[]}),
        |c| fetch(c, ids, dates(end), end),
    );
    let mut accepted = false;
    state::update(root, "observations.json", Default::default(), |state| {
        if state
            .get("cursorAccountCheckedAt")
            .and_then(Value::as_f64)
            .is_some_and(|at| at > started)
        {
            return Ok(false);
        }
        let fingerprint = json!(session.fingerprint);
        if reading["report"].is_object() {
            state.insert("cursorAccountUsage".into(), reading["report"].clone());
        } else if fingerprint.is_null()
            || state.get("cursorAccountCredential") != Some(&fingerprint)
            || reading["message"] == AUTH
        {
            state.remove("cursorAccountUsage");
        }
        state.insert("cursorAccountCredential".into(), fingerprint);
        state.insert("cursorAccountCheckedAt".into(), json!(started));
        state.insert(
            "cursorAccountUsageMessage".into(),
            reading["message"].clone(),
        );
        accepted = true;
        Ok(true)
    })?;
    Ok(if accepted {
        reading["records"].as_array().cloned().unwrap_or_default()
    } else {
        vec![]
    })
}

pub(crate) fn cli(root: &Path, args: &[std::ffi::OsString], native: bool) -> crate::Result<()> {
    use crate::{report, store};
    let mut days = None;
    let mut cached = false;
    let mut imported = false;
    let mut json_output = false;
    let mut args = args.iter().map(|v| v.to_str().unwrap_or(""));
    while let Some(arg) = args.next() {
        match arg {
            "--cached" => cached = true,
            "--imported" => imported = true,
            "--json" => json_output = true,
            flag if flag == "--days" || flag.starts_with("--days=") => {
                let raw = flag.strip_prefix("--days=").or_else(|| args.next());
                days = Some(
                    raw.and_then(|s| s.parse::<u64>().ok())
                        .filter(|n| (1..=36500).contains(n))
                        .ok_or("Days must be an integer from 1 to 36500.")?,
                );
            }
            _ => return Err("Run token-usage help cursor-usage.".into()),
        }
    }
    let result = report_for(root, cached, imported, days)?;
    if json_output {
        return crate::write_json(std::io::stdout().lock(), &result);
    }
    let zh = store::read::<store::Settings>(root, "settings.json")?.chinese(native);
    println!(
        "{}",
        if zh {
            "Grok Build 账户活动"
        } else {
            "Grok Build account activity"
        }
    );
    if let Some(report) = result.get("report") {
        let label = match (zh, report["importedFromCSV"] == true) {
            (true, true) => "已导入 CSV",
            (true, false) => "更新于",
            (false, true) => "CSV imported",
            (false, false) => "Updated",
        };
        println!("{label} · {}", report["fetchedAt"].as_str().unwrap_or("—"));
        for row in report["buckets"].as_array().into_iter().flatten() {
            let date = row["day"].as_str().and_then(|d| d.get(..10)).unwrap_or("—");
            let model =
                row["model"]
                    .as_str()
                    .unwrap_or(if zh { "未知模型" } else { "Unknown model" });
            let source = match row["source"].as_str() {
                Some("ide") => "IDE",
                Some("cli") => "CLI",
                Some("cloud") => {
                    if zh {
                        "云端"
                    } else {
                        "Cloud"
                    }
                }
                _ => {
                    if zh {
                        "账户"
                    } else {
                        "Account"
                    }
                }
            };
            let n = row["tokens"]["total"]
                .as_u64()
                .map_or_else(|| "—".into(), |n| n.to_string());
            println!("  {date} · {} · {source} · {n}", report::safe(model));
        }
    }
    if let Some(message) = result["message"].as_str() {
        println!("{}", report::safe(message));
    }
    Ok(())
}

pub(crate) fn report_for(
    root: &Path,
    cached: bool,
    imported: bool,
    days: Option<u64>,
) -> Result<Value, String> {
    let state = if !cached && !imported {
        refresh(root, &HashSet::new())?;
        crate::store::read::<Value>(root, "observations.json").map_err(|e| e.to_string())?
    } else {
        crate::store::read(root, "observations.json").map_err(|e| e.to_string())?
    };
    let mut result = json!({});
    if imported {
        if state["cursorImportedUsage"].is_object() {
            result["report"] = state["cursorImportedUsage"].clone();
        } else {
            result["message"] = json!("No Grok Build usage CSV has been imported.");
        }
    } else {
        let session = desktop_rpc::selected_cursor_session(root)?;
        let matches = session
            .fingerprint
            .as_deref()
            .is_some_and(|id| state["cursorAccountCredential"] == id);
        if matches && state["cursorAccountUsage"].is_object() {
            result["report"] = state["cursorAccountUsage"].clone();
        } else if state["cursorImportedUsage"].is_object() {
            result["report"] = state["cursorImportedUsage"].clone();
        }
        if let Some(message) = if matches {
            state["cursorAccountUsageMessage"].as_str()
        } else {
            session.message
        } {
            result["message"] = json!(message);
        }
    }
    let since = days.map(|n| Utc::now().date_naive() - Days::new(n - 1));
    if let Some(entry) = result.get_mut("report") {
        for key in ["startAt", "fetchedAt"] {
            entry[key] = desktop_rpc::quotas::date(&entry[key]);
        }
        if let Some(buckets) = entry["buckets"].as_array_mut() {
            buckets.retain_mut(|b| {
                let d = desktop_rpc::stored_stamp(&b["day"]);
                b["day"] = desktop_rpc::quotas::date(&b["day"]);
                d.is_some_and(|at| since.is_none_or(|cut| at.date_naive() >= cut))
            });
        }
    }
    Ok(result)
}
