//! Render cached readings for Terminal and desktop callers.
use super::Result;
use crate::{
    desktop_rpc::{self, quotas},
    providers, report, state, store,
};
use serde_json::{Value, json};
use std::path::Path;

pub(crate) fn account_rows(
    root: &Path,
    selected: Option<&str>,
    native: bool,
    include_removed: bool,
) -> Result<(Vec<Value>, Vec<Value>)> {
    let config = state::settings(root).map_err(|e| e.to_string())?;
    let info = desktop_rpc::cached_quotas(root, &config, selected)?;
    let mut accounts = quotas::array(&info["quotas"]).to_vec();
    let mut plans = quotas::array(&info["planQuota"]).to_vec();
    if !include_removed {
        let visible = |r: &Value| {
            config["sourceOptions"][r["provider"].as_str().unwrap_or("")]["mode"] != "removed"
        };
        accounts.retain(visible);
        plans.retain(visible);
    }
    for r in &mut accounts {
        for key in ["primaryWindow", "nextReset", "hostIdentityKey"] {
            r.as_object_mut().unwrap().remove(key);
        }
    }
    if native {
        for r in accounts.iter_mut().chain(plans.iter_mut()) {
            let is_plan = r.get("executablePath").is_none() && r.get("message").is_none();
            for key in ["checkedAt", "resetsAt"] {
                native_date(r, key);
            }
            if let Some(wins) = r["windows"].as_array_mut() {
                for w in wins {
                    native_date(w, "resetsAt");
                    if let Some(fields) = w.as_object_mut() {
                        fields.retain(|k, v| !v.is_null() && (!is_plan || k != "durationMinutes"));
                    }
                }
            }
            if let Some(fields) = r.as_object_mut() {
                fields.retain(|_, v| !v.is_null());
            }
        }
    }
    Ok((accounts, plans))
}

fn native_date(row: &mut Value, key: &str) {
    if let Some(date) = quotas::stamp(&row[key]) {
        row[key] = json!(store::wire_date(date, true, false));
    }
}

pub(crate) fn account_text(rows: &[Value], native: bool, zh: bool, allowance: bool) -> String {
    use std::fmt::Write;
    let mut text = String::new();
    if allowance && !rows.is_empty() {
        if native {
            text.push('\n');
        }
        let _ = writeln!(
            text,
            "{}",
            if zh {
                "套餐剩余额度"
            } else {
                "Remaining plan allowance"
            }
        );
    }
    let number = |v: f64| {
        let raw = format!("{v:.2}");
        if native {
            raw.trim_end_matches('0').trim_end_matches('.').to_owned()
        } else {
            raw
        }
    };
    for r in rows {
        let mut title = providers::title(r["provider"].as_str().unwrap_or("")).to_owned();
        if let Some(plan) = r["planName"].as_str() {
            title.push_str(" · ");
            title.push_str(&report::safe(plan));
        }
        if native && !allowance {
            title.push_str(" · ");
            title.push_str(match (r["executablePath"].is_string(), zh) {
                (true, true) => "已安装 CLI",
                (true, false) => "CLI available",
                (false, true) => "未找到 CLI",
                _ => "CLI unavailable",
            });
        }
        let _ = writeln!(text, "{title}");
        if let Some(path) = r["executablePath"].as_str() {
            let _ = writeln!(text, "  {}", report::safe(path));
        }
        for w in quotas::array(&r["windows"]) {
            let raw = w["name"].as_str().unwrap_or("");
            let title = match (raw, zh) {
                ("Five-hour limit", true) => "5 小时上限",
                ("Weekly limit", true) => "每周上限",
                ("Monthly limit", true) => "每月上限",
                ("Monthly membership credits", true) => "每月会员共享额度",
                _ => raw,
            };
            let used = w["usedPercent"].as_f64().unwrap_or(0.);
            let mut parts = vec![
                report::safe(title).replace(
                    "Cursor Models",
                    if zh {
                        "Grok Build 模型"
                    } else {
                        "Grok Build Models"
                    },
                ),
                format!(
                    "{}% {}",
                    number(100. - used.clamp(0., 100.)),
                    if zh { "剩余" } else { "remaining" }
                ),
                format!("{}% {}", number(used), if zh { "已用" } else { "used" }),
            ];
            if let Some(amount) = w["remainingAmount"].as_f64() {
                let unit = w["unit"].as_str().unwrap_or("");
                let value = if unit.eq_ignore_ascii_case("USD") {
                    w["remainingAmount"]
                        .to_string()
                        .parse()
                        .map_or_else(|_| format!("${amount:.2}"), report::usd)
                } else {
                    format!("{amount} {unit}")
                };
                parts.push(format!("{value} {}", if zh { "剩余" } else { "remaining" }));
            }
            if let Some(date) = w["resetsAt"].as_str() {
                parts.push(format!(
                    "{} {date}",
                    if zh {
                        if native { "重置时间" } else { "重置" }
                    } else {
                        "resets"
                    }
                ));
            }
            let _ = writeln!(text, "  {}", parts.join(" · "));
        }
        if let Some(msg) = r["message"].as_str() {
            let _ = writeln!(text, "  {}", report::safe(msg));
        }
    }
    text
}

pub(crate) fn print_readings(
    root: &Path,
    query: &crate::Query,
    kind: &str,
    native: bool,
) -> crate::Result<()> {
    let settings: store::Settings = store::read(root, "settings.json")?;
    let zh = settings.chinese(native);
    if kind == "accounts" {
        let (rows, _) = account_rows(root, query.provider, native, true)?;
        if query.json {
            crate::write_json(std::io::stdout().lock(), &rows)?;
        } else {
            print!("{}", account_text(&rows, native, zh, false));
        }
        return Ok(());
    }
    let options = desktop_rpc::cli_sources(root)?;
    let observations: Value = store::read(root, "observations.json")?;
    let remote = observations
        .get("remoteStatus")
        .cloned()
        .unwrap_or_else(|| json!({}));
    let mut rows = vec![];
    let mut preferences = state::Object::new();
    for mut row in quotas::array(&options).iter().cloned() {
        let Some(id) = row["provider"].as_str().map(str::to_owned) else {
            continue;
        };
        let label = providers::title(&id);
        if query.provider.is_some_and(|p| p != id)
            || query
                .search
                .as_ref()
                .is_some_and(|s| !format!("{id} {label}").to_lowercase().contains(s))
        {
            continue;
        }
        if !query.all_sources
            && query.provider.is_none()
            && (row["preference"]["mode"] == "removed"
                || row["detected"] != true && row["preference"]["mode"] != "added")
        {
            continue;
        }
        preferences.insert(id.clone(), row["preference"].take());
        row.as_object_mut().unwrap().retain(|k, _| {
            matches!(
                k.as_str(),
                "provider" | "files" | "events" | "failures" | "note" | "detected"
            )
        });
        if !query.json {
            let files = row["files"].as_u64().unwrap_or(0);
            let events = row["events"].as_u64().unwrap_or(0);
            let errors = row["failures"].as_u64().unwrap_or(0);
            if zh {
                println!("{label} · {files} 个文件 · {events} 个事件 · {errors} 项错误");
            } else {
                println!("{label} · {files} files · {events} events · {errors} errors");
            }
            if let Some(note) = row["note"].as_str() {
                println!("  {}", report::safe(note));
            }
        }
        rows.push(row);
    }
    if query.json {
        crate::write_json(
            std::io::stdout().lock(),
            &json!({"sources":rows,"preferences":preferences,"remote":remote}),
        )?;
    } else {
        for (host, status) in remote.as_object().into_iter().flatten() {
            println!(
                "{} · {}",
                report::safe(host),
                report::safe(status.as_str().unwrap_or(""))
            );
        }
    }
    Ok(())
}
