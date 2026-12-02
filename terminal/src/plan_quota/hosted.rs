use super::parsers::{first, num, plan, unit, window};
use super::{Reading, cookie, directory, env_var, get, key, object, request_json, secret};
use crate::transcript::stamp;
use serde_json::{Value, json};
use std::{io, path::Path};

fn minutes(v: &Value) -> Option<u64> {
    let start = stamp(&v["billingCycleStart"])?;
    let end = stamp(&v["billingCycleEnd"])?;
    let m = (end - start).num_milliseconds() as f64 / 60000.0;
    (m > 0.0 && m < 366.0 * 1440.0).then(|| m.round() as u64)
}

pub(super) fn cursor(v: &Value) -> Reading {
    let mut out = Reading {
        plan_name: plan(&v["membershipType"]),
        ..Reading::default()
    };
    if v["isUnlimited"] == true {
        out.message = Some("Cursor reports unlimited account quota.".into());
        return out;
    }
    let usage = &v["individualUsage"];
    let reset = &v["billingCycleEnd"];
    let duration = minutes(v);
    let main = &usage["plan"];
    let overall = &usage["overall"];
    let bucket = if !main.is_object() || main["enabled"] == false && overall["enabled"] == true {
        overall
    } else {
        main
    };
    let metered = |name: &str, pool: &Value, prefer_reported: bool| {
        let limit = num(&pool["limit"]);
        let remain = num(&pool["remaining"]);
        let used = num(first(pool, &["used", "includedSpend"])).or_else(|| Some(limit? - remain?));
        let measured = limit
            .filter(|l| *l > 0.0)
            .zip(used)
            .map(|(l, u)| 100.0 * u / l);
        let reported = num(&pool["totalPercentUsed"]);
        let percent = if prefer_reported {
            reported.or(measured)
        } else {
            measured.or(reported)
        };
        let u = unit(&pool["unit"]);
        let counts = if u.is_some()
            && !measured
                .zip(percent)
                .is_some_and(|(a, b)| (a - b).abs() > 1.0)
        {
            remain
                .or_else(|| Some((limit? - used?).max(0.0)))
                .zip(limit)
        } else {
            None
        };
        window(name, percent, reset, duration, counts, u)
    };
    if bucket["enabled"] != false {
        for (k, name) in [
            ("autoPercentUsed", "Cursor Models"),
            ("apiPercentUsed", "Other Models"),
        ] {
            out.windows
                .extend(window(name, num(&bucket[k]), reset, duration, None, None));
        }
        out.windows.extend(metered("Plan", bucket, true));
    }
    if usage["onDemand"]["enabled"] == true {
        out.windows
            .extend(metered("On-demand limit", &usage["onDemand"], false));
    }
    out
}

fn legacy(v: &Value) -> Option<Value> {
    let rows = v
        .as_object()?
        .iter()
        .filter_map(|(name, row)| {
            Some((
                name,
                num(&row["numRequests"]).filter(|n| *n >= 0.0)?,
                num(&row["maxRequestUsage"]).filter(|n| *n > 0.0)?,
            ))
        })
        .collect::<Vec<_>>();
    let (_, used, limit) = rows
        .iter()
        .find(|(n, ..)| n.as_str() == "gpt-4")
        .or_else(|| rows.iter().max_by(|a, b| a.2.total_cmp(&b.2)))?;
    let reset = stamp(&v["startOfMonth"])
        .and_then(|d| d.checked_add_months(chrono::Months::new(1)))
        .map(|d| json!(d.to_rfc3339()))
        .unwrap_or_default();
    window(
        "Plan",
        Some(100.0 * *used / limit),
        &reset,
        None,
        Some(((limit - used).max(0.0), *limit)),
        Some("requests"),
    )
}

pub(super) fn cursor_probe() -> io::Result<Reading> {
    let Some(cookie) = cookie("CURSOR_USAGE_COOKIE", "WorkosCursorSessionToken") else {
        return Ok(Reading::default());
    };
    let headers = [
        ("Cookie", cookie.as_str()),
        ("Origin", "https://cursor.com"),
        ("Referer", "https://cursor.com/dashboard"),
    ];
    let summary = get("https://cursor.com/api/usage-summary", &headers)?;
    let mut out = cursor(&summary);
    out.plan_name = out
        .plan_name
        .or_else(|| plan(&json!(env_var("TOKEN_USAGE_CURSOR_PLAN"))));
    if summary["isUnlimited"] == true {
        return Ok(out);
    }
    let unified = summary["membershipType"]
        .as_str()
        .is_some_and(|v| v.starts_with("unified_"));
    let mut plans = out
        .windows
        .iter()
        .filter(|w| w["name"] != "On-demand limit")
        .peekable();
    if unified || plans.peek().is_some() && plans.all(|w| num(&w["usedPercent"]) == Some(0.0)) {
        if let Ok(mut period) = request_json(
            "https://cursor.com/api/dashboard/get-current-period-usage",
            &headers,
            true,
        ) && period["planUsage"].is_object()
            && let Some(mins) = minutes(&period)
            && (unified || mins < 27 * 1440)
        {
            period["individualUsage"] = json!({"plan":period["planUsage"]});
            let mut found = cursor(&period).windows;
            if !found.is_empty() {
                found.extend(
                    out.windows
                        .into_iter()
                        .filter(|w| w["name"] == "On-demand limit"),
                );
                out.windows = found;
                return Ok(out);
            }
        }
        if unified {
            out.windows.retain(|w| w["name"] == "On-demand limit");
        }
    }
    if !unified
        && out.windows.is_empty()
        && let Some(sub) = key("TOKEN_USAGE_CURSOR_SUBJECT").filter(|s| s.len() <= 512)
    {
        let mut url = url::Url::parse("https://cursor.com/api/usage").unwrap();
        url.query_pairs_mut().append_pair("user", &sub);
        if let Ok(v) = get(url.as_ref(), &headers) {
            out.windows.extend(legacy(&v));
        }
    }
    Ok(out)
}

pub(super) fn claude(v: &Value) -> Reading {
    let mut out = Reading::default();
    for (k, name) in [
        ("five_hour", "Five-hour limit"),
        ("seven_day", "Weekly limit"),
        ("seven_day_opus", "Opus · Weekly limit"),
        ("seven_day_sonnet", "Sonnet · Weekly limit"),
        ("fable_weekly", "Fable · Weekly limit"),
        ("fable_seven_day", "Fable · Weekly limit"),
        ("seven_day_fable", "Fable · Weekly limit"),
    ] {
        let row = &v[k];
        out.windows.extend(window(
            name,
            num(first(row, &["utilization", "used_percentage"])),
            &row["resets_at"],
            Some(if k == "five_hour" { 300 } else { 10080 }),
            None,
            None,
        ));
    }
    for row in v["limits"].as_array().into_iter().flatten() {
        if row["kind"] == "weekly_scoped"
            && row["is_active"] != false
            && let Some(label) = row["scope"]["model"]["display_name"]
                .as_str()
                .filter(|s| !s.is_empty())
        {
            out.windows.extend(window(
                &format!("{label} · Weekly limit"),
                num(&row["percent"]),
                &row["resets_at"],
                Some(10080),
                None,
                None,
            ));
        }
    }
    let mut seen = std::collections::HashSet::new();
    out.windows.reverse();
    out.windows
        .retain(|v| seen.insert(v["name"].as_str().unwrap_or_default().to_lowercase()));
    out.windows.reverse();
    out
}

pub(super) fn gateway(dir: &Path) -> bool {
    let doc = object(&dir.join("settings.json"));
    let fallback = &doc["env"];
    let get = |k: &str| env_var(k).or_else(|| fallback[k].as_str().map(str::to_owned));
    if ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"]
        .iter()
        .any(|k| get(k).as_deref().and_then(secret).is_some())
    {
        return true;
    }
    get("ANTHROPIC_BASE_URL")
        .as_deref()
        .and_then(|s| url::Url::parse(s).ok())
        .is_some_and(|u| {
            u.scheme() != "https"
                || u.host_str() != Some("api.anthropic.com")
                || u.port_or_known_default() != Some(443)
        })
}

pub(super) fn claude_probe(home: &Path) -> io::Result<Reading> {
    let dir = directory(home, "CLAUDE_CONFIG_DIR", ".claude");
    let default = home.join(".claude");
    let now = chrono::Utc::now();
    let mut fallback = Reading::default();
    if dir == default
        || dir
            .canonicalize()
            .ok()
            .zip(default.canonicalize().ok())
            .is_some_and(|(a, b)| a == b)
    {
        let capture = env_var("TOKEN_USAGE_DATA_DIR")
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|| home.join("Library/Application Support/CLI Token Usage"))
            .join("Captures/Claude/statusline.json");
        fallback = claude(&object(&capture)["rate_limits"]);
        fallback.windows.retain(|v| {
            num(&v["resetsAt"])
                .is_some_and(|t| t > now.timestamp_millis() as f64 / 1000.0 - 978307200.0)
        });
    }
    let auth = object(&dir.join(".credentials.json"));
    let oauth = &auth["claudeAiOauth"];
    let token = key("TOKEN_USAGE_CLAUDE_SESSION")
        .or_else(|| key("CLAUDE_CODE_OAUTH_TOKEN").filter(|s| s.starts_with("sk-ant-oat")))
        .or_else(|| {
            if stamp(&oauth["expiresAt"]).is_some_and(|t| t <= now) {
                return None;
            }
            oauth["accessToken"]
                .as_str()
                .and_then(secret)
                .map(str::to_owned)
        });
    if let Some(token) = token {
        let response = get(
            "https://api.anthropic.com/api/oauth/usage",
            &[
                ("Authorization", &format!("Bearer {token}")),
                ("anthropic-beta", "oauth-2025-04-20"),
            ],
        );
        if response.is_err() && fallback.windows.is_empty() {
            return Err(super::invalid());
        }
        if let Ok(v) = response {
            let mut found = claude(&v);
            if !found.windows.is_empty() {
                found.plan_name = plan(&oauth["subscriptionType"]);
                return Ok(found);
            }
        }
    }
    if fallback.windows.is_empty() && gateway(&dir) {
        fallback.message=Some("Claude Code uses an API key or gateway. Subscription quota requires an Anthropic account sign-in.".into());
    }
    Ok(fallback)
}
