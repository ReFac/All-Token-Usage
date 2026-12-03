use crate::{providers, store};
use chrono::{DateTime, Utc};
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};

pub fn array(value: &Value) -> &[Value] {
    value.as_array().map_or(&[], Vec::as_slice)
}
pub fn stamp(value: &Value) -> Option<store::Stamp> {
    if let Some(s) = value.as_str() {
        return DateTime::parse_from_rfc3339(s).ok().map(|d| d.to_utc());
    }
    let seconds = value.as_f64()?;
    let micros = (seconds * 1_000_000.0).round();
    let epoch = 978_307_200_000_000i64;
    if !micros.is_finite() || micros < i64::MIN as f64 || micros > i64::MAX as f64 {
        return None;
    }
    DateTime::from_timestamp_micros((micros as i64).checked_add(epoch)?)
}
pub fn date(value: &Value) -> Value {
    json!(stamp(value).map(|v| store::wire_date(v, false, false)))
}
pub fn reference(value: &Value) -> Value {
    json!(stamp(value).map(|v| (v.timestamp_micros() - 978_307_200_000_000) as f64 / 1e6))
}
pub fn now() -> f64 {
    (Utc::now().timestamp_micros() - 978_307_200_000_000) as f64 / 1e6
}

fn five_hour(row: &Value) -> bool {
    if !row["durationMinutes"].is_null() {
        return row["durationMinutes"].as_f64() == Some(300.0);
    }
    let label = row["name"]
        .as_str()
        .unwrap_or_default()
        .rsplit('·')
        .next()
        .unwrap_or_default()
        .to_lowercase();
    let compact: String = label
        .chars()
        .filter(|c| !c.is_whitespace() && !matches!(*c, '_' | '-'))
        .collect();
    matches!(
        compact
            .strip_suffix("limit")
            .or_else(|| compact.strip_suffix("上限"))
            .unwrap_or(&compact),
        "5h" | "5hour" | "5hours" | "fivehour" | "fivehours" | "300minute" | "300minutes" | "5小时"
    )
}

pub fn quota(mut status: Value, config: &Value) -> Value {
    let now = Utc::now();
    let prefer = config["menuBarOptions"]["quotaWindowPreference"] != "other";
    let mut rows: Vec<_> = array(&status["windows"])
        .iter()
        .filter(|r| r.is_object())
        .cloned()
        .map(|mut w| {
            let reset = stamp(&w["resetsAt"]);
            let group = (reset.is_some_and(|d| d <= now), five_hour(&w) != prefer);
            w["resetsAt"] = date(&w["resetsAt"]);
            (group, w, reset)
        })
        .collect();
    rows.sort_by_key(|r| r.0);
    let mut best: Option<usize> = None;
    for (i, row) in rows.iter().enumerate() {
        if best.is_some_and(|j| rows[j].0 != row.0) {
            break;
        }
        if let Some(percent) = row.1["usedPercent"].as_f64()
            && best.is_none_or(|j| {
                rows[j].1["usedPercent"]
                    .as_f64()
                    .is_none_or(|previous| percent > previous)
            })
        {
            best = Some(i);
        }
    }
    let next = best.and_then(|j| {
        rows.iter()
            .filter(|r| r.0 == rows[j].0)
            .filter_map(|r| r.2)
            .filter(|d| *d > now)
            .min()
    });
    status["nextReset"] = json!(next.map(|v| store::wire_date(v, false, false)));
    status["checkedAt"] = date(&status["checkedAt"]);
    status["primaryWindow"] = best.map_or(Value::Null, |i| {
        let best = rows.remove(i);
        let row = best.1.clone();
        rows.insert(0, best);
        row
    });
    status["windows"] = Value::Array(rows.into_iter().map(|r| r.1).collect());
    status
}

pub fn polling_seconds(config: &Value, id: &str, metric: &str) -> Option<u64> {
    config["polling"].get(id).map_or_else(
        || Some(crate::performance::poll_seconds()),
        |row| row[metric].as_u64(),
    )
}

pub fn polling(config: &Value, id: &str) -> Value {
    json!({"usageSeconds":polling_seconds(config, id, "usageSeconds"), "quotaSeconds":polling_seconds(config, id, "quotaSeconds")})
}
pub fn visible(config: &Value, host: &str, id: &str) -> bool {
    config["hostCLISwitches"][format!("{host}/{id}")]["quotaVisible"] != false
}
pub fn label(id: &str) -> &str {
    match id {
        "codex" => "Codex",
        "antigravity" => "agy",
        "cursor" => "cursor-agent",
        "minimax" => "mmx",
        "qoder" => "qodercli",
        "qoder-cn" => "qodercn",
        _ => id,
    }
}

pub fn accounts(views: &Value, config: &Value, origin: &str, quota_only: bool) -> Value {
    let views = array(views);
    if views.is_empty() {
        return Value::Null;
    }
    let mut selected: Vec<_> = views
        .iter()
        .filter(|v| origin == "all" || v["origin"] == origin)
        .collect();
    if selected.is_empty() {
        selected.push(&views[0]);
    }
    let prefs = &config["quotaAccountHostPreferences"];
    let mut groups: HashMap<String, usize> = HashMap::new();
    let mut rows: Vec<(Value, Vec<String>)> = vec![];
    for view in selected {
        let host = view["origin"].as_str().unwrap_or("local");
        let reading = &view["reading"];
        for (index, account) in array(&reading["accounts"]).iter().enumerate() {
            let Some(provider) = account["provider"].as_str() else {
                continue;
            };
            let shown = visible(config, host, provider);
            if quota_only && (!shown || array(&account["status"]["windows"]).is_empty()) {
                continue;
            }
            let key = account["identityKey"]
                .as_str()
                .filter(|s| !s.is_empty())
                .map_or_else(
                    || format!("{host}:{provider}:{index}"),
                    |key| format!("{provider}:{key}"),
                );
            let pos = *groups.entry(key.clone()).or_insert_with(|| {
                rows.push((Value::Null, vec![]));
                rows.len() - 1
            });
            let (old, hosts) = &mut rows[pos];
            if !hosts.iter().any(|s| s == host) {
                hosts.push(host.to_owned());
            }
            let preferred = prefs[&key].as_str();
            if !old.is_null() {
                let replace = if old["origin"] == host {
                    old["isSelected"] != true && account["isSelected"] == true
                } else {
                    preferred == Some(host)
                };
                if !replace {
                    continue;
                }
            }
            *old = account.clone();
            old["id"] = json!(key);
            old["origin"] = json!(host);
            old["quotaVisible"] = json!(shown);
            old["quotaEnabled"] = json!(
                reading["polling"][provider]
                    .get("quotaSeconds")
                    .is_none_or(|v| !v.is_null())
            );
            old["status"] = quota(account["status"].clone(), config);
        }
    }
    Value::Array(
        rows.into_iter()
            .map(|(mut row, hosts)| {
                row["availableHosts"] = json!(hosts);
                row
            })
            .collect(),
    )
}

pub fn status_lines(
    config: &Value,
    quotas: &[Value],
    codex: &[Value],
    hosted: &Value,
) -> (Value, Value) {
    let menu = &config["menuBarOptions"];
    let selected = menu["statusQuotaProviders"].as_array();
    let enabled = menu
        .get("showStatusQuota")
        .filter(|v| !v.is_null())
        .or_else(|| menu.get("showPlanQuota"))
        .is_none_or(|v| *v != false);
    if menu["label"] != "quota" || !enabled || selected.is_some_and(Vec::is_empty) {
        return (Value::Null, json!([]));
    }
    let names = selected.or_else(|| menu["visibleProviders"].as_array());
    let mut rows = HashMap::new();
    if hosted.is_null() {
        for q in quotas {
            let Some(p) = q["provider"].as_str() else {
                continue;
            };
            if visible(config, "local", p) && polling_seconds(config, p, "quotaSeconds").is_some() {
                let latest = if p == "codex" {
                    let signed: Vec<_> = codex
                        .iter()
                        .filter(|r| r["status"]["primaryWindow"].is_object())
                        .collect();
                    signed
                        .iter()
                        .find(|r| r["isSelected"] == true)
                        .or_else(|| signed.first())
                        .map(|r| &r["status"])
                } else {
                    None
                };
                rows.insert(p, latest.unwrap_or(q));
            }
        }
    } else {
        let mut chosen = HashSet::new();
        for r in array(hosted)
            .iter()
            .filter(|r| r["quotaEnabled"] == true && r["status"]["primaryWindow"].is_object())
        {
            let Some(p) = r["provider"].as_str() else {
                continue;
            };
            if !rows.contains_key(p) || r["isSelected"] == true && chosen.insert(p) {
                rows.insert(p, &r["status"]);
            }
        }
    }
    let order = array(&menu["customOrder"])
        .iter()
        .chain(array(&config["providerOrder"]))
        .filter_map(Value::as_str)
        .chain(providers::ALL.iter().map(|p| p.0));
    let mut seen = HashSet::new();
    let mut lines: Vec<_> = order
        .filter(|id| seen.insert(*id) && names.is_none_or(|list| list.iter().any(|v| v == id)))
        .filter_map(|id| {
            let q = rows.get(id)?;
            Some((
                id,
                q["primaryWindow"]["usedPercent"].as_f64()?,
                stamp(&q["nextReset"]),
            ))
        })
        .collect();
    match menu["order"].as_str() {
        Some("mostUsed") => lines.sort_by(|a, b| b.1.total_cmp(&a.1)),
        Some("name") => lines.sort_by_cached_key(|l| providers::title(l.0).to_lowercase()),
        Some("nearestReset") => lines.sort_by_key(|l| (l.2.is_none(), l.2)),
        _ => {}
    }
    if selected.is_none() && menu["showMultipleAccountLabels"] != true {
        lines.truncate(1);
    }
    let ids = json!(lines.iter().map(|r| r.0).collect::<Vec<_>>());
    let labels: Vec<_> = lines
        .iter()
        .map(|(id, p, _)| {
            let n = format!("{:.1}", p.clamp(0., 100.));
            format!("{} {}%", label(id), n.trim_end_matches(".0"))
        })
        .collect();
    (json!((!lines.is_empty()).then(|| labels.join(" · "))), ids)
}

pub fn allowance(config: &Value, order: &[&str], rows: &[Value]) -> Value {
    let mut plans = vec![];
    for &id in order {
        let Some(q) = rows.iter().find(|row| row["provider"] == id) else {
            continue;
        };
        if array(&q["windows"]).is_empty()
            || polling_seconds(config, id, "quotaSeconds").is_none()
            || !visible(config, "local", id)
        {
            continue;
        }
        let mut windows = array(&q["windows"]).to_vec();
        for w in &mut windows {
            if let Some(p) = w["usedPercent"].as_f64() {
                w["remainingPercent"] = json!(100. - p.clamp(0., 100.));
            }
        }
        plans.push(json!({"provider":id,"planName":q["planName"],"checkedAt":q["checkedAt"],"windows":windows}));
    }
    json!(plans)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn duplicate_hosts_prefer_local_and_respect_disabled_accounts() {
        let status =
            json!({"provider":"antigravity","windows":[{"name":"Weekly","usedPercent":25}]});
        let reading = json!({"accounts":[{"provider":"antigravity","identityKey":"same","isSelected":true,"status":status}]});
        let views = json!([{"origin":"local","reading":reading},{"origin":"remote:testhost","reading":reading}]);
        let rows = accounts(&views, &json!({}), "all", true);
        assert_eq!(array(&rows).len(), 1);
        assert_eq!(
            rows[0]["availableHosts"],
            json!(["local", "remote:testhost"])
        );
        assert_eq!(rows[0]["origin"], "local");
        let config = json!({"hostCLISwitches":{"local/antigravity":{"quotaVisible":false}}});
        assert_eq!(
            accounts(&views, &config, "all", true)[0]["origin"],
            "remote:testhost"
        );
    }
    #[test]
    fn menu_picks_selected_profile() {
        let cfg = json!({"menuBarOptions":{"label":"quota","showMultipleAccountLabels":true}});
        let profile = |is_selected, percent| json!({"provider":"codex","quotaEnabled":true,"isSelected":is_selected,"status":{"primaryWindow":{"usedPercent":percent}}});
        for rows in [
            vec![profile(false, 90), profile(true, 15)],
            vec![profile(true, 15), profile(false, 90)],
        ] {
            assert_eq!(status_lines(&cfg, &[], &[], &json!(rows)).0, "Codex 15%");
        }
    }
}
