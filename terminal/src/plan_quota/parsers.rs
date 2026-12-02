use crate::transcript::{count, stamp};
use serde::Serialize;
use serde_json::{Value, json};

#[derive(Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Reading {
    pub windows: Vec<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub plan_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub host_identity_key: Option<String>,
}

impl Reading {
    pub fn message(text: &str) -> Self {
        Self {
            message: Some(text.to_owned()),
            ..Self::default()
        }
    }
    fn push(&mut self, window: Option<Value>) {
        self.windows.extend(window);
    }
}

pub(super) fn first<'a>(obj: &'a Value, keys: &[&str]) -> &'a Value {
    keys.iter()
        .find_map(|key| obj.get(key).filter(|v| !v.is_null()))
        .unwrap_or(&Value::Null)
}

pub(super) fn num(v: &Value) -> Option<f64> {
    v.as_f64()
        .or_else(|| v.as_str()?.parse().ok())
        .filter(|n| n.is_finite())
}

pub(super) fn plan(v: &Value) -> Option<String> {
    let raw = v.as_str()?.trim();
    if raw.is_empty() {
        return None;
    }
    let lower = raw.to_lowercase();
    let name = lower.strip_prefix("unified_").unwrap_or(&lower);
    Some(match name {
        "free" | "free_tier" => "Free".into(),
        "prolite" | "pro_lite" => "Pro Lite".into(),
        "pro_plus" | "pro+" => "Pro+".into(),
        "team" | "teams" => "Teams".into(),
        _ => name
            .replace('_', " ")
            .split_whitespace()
            .map(|word| {
                let mut chars = word.chars();
                chars.next().unwrap().to_uppercase().to_string() + chars.as_str()
            })
            .collect::<Vec<_>>()
            .join(" "),
    })
}
pub(super) fn period(n: u64) -> String {
    match n {
        300 => "Five-hour limit".into(),
        1440 => "Daily limit".into(),
        10080 => "Weekly limit".into(),
        43200 => "Monthly limit".into(),
        _ => format!("{n}-minute limit"),
    }
}
pub(super) fn unit(v: &Value) -> Option<&'static str> {
    let lower = v.as_str()?.trim().to_lowercase();
    Some(match lower.strip_prefix("unit_").unwrap_or(&lower) {
        "token" | "tokens" => "tokens",
        "request" | "requests" => "requests",
        "credit" | "credits" => "credits",
        "prompt" | "prompts" => "prompts",
        "usd" => "USD",
        "cny" => "CNY",
        _ => return None,
    })
}

pub(super) fn window(
    name: &str,
    used: Option<f64>,
    reset: &Value,
    minutes: Option<u64>,
    amounts: Option<(f64, f64)>,
    unit: Option<&str>,
) -> Option<Value> {
    let used = used.filter(|n| n.is_finite() && *n >= 0.0)?;
    let mut out = json!({"name":name, "usedPercent": used.min(100.0)});
    if let Some(minutes) = minutes {
        out["durationMinutes"] = json!(minutes);
    }
    if let Some(t) = stamp(reset).or_else(|| stamp(&json!(num(reset)?))) {
        out["resetsAt"] =
            json!(t.timestamp() as f64 - 978307200.0 + t.timestamp_subsec_nanos() as f64 / 1e9);
    }
    if let Some((r, l)) = amounts.filter(|(r, l)| *l > 0.0 && (0.0..=*l).contains(r)) {
        out["remainingAmount"] = json!(r);
        out["limitAmount"] = json!(l);
        if let Some(unit) = unit {
            out["unit"] = json!(unit);
        }
    }
    Some(out)
}
fn ratio(used: Option<f64>, limit: Option<f64>) -> Option<f64> {
    Some(100.0 * used? / limit.filter(|v| *v > 0.0)?)
}

pub(super) fn opencode(result: &Value) -> Reading {
    let access = &result["access"];
    let meters = result
        .get("usage")
        .or_else(|| access.get("meters"))
        .unwrap_or(&result["meters"]);
    let mut out = Reading {
        plan_name: plan(access.get("plan").unwrap_or(&result["plan"])),
        ..Reading::default()
    };
    for (modern, legacy, mins) in [
        ("rolling", "fiveHour", 300),
        ("weekly", "week", 10080),
        ("monthly", "month", 43200),
    ] {
        let row = first(meters, &[modern, legacy]);
        let used = num(&row["percent"])
            .or_else(|| ratio(num(&row["usedMicroCents"]), num(&row["limitMicroCents"])));
        out.push(window(
            &period(mins),
            used,
            &row["resetsAt"],
            Some(mins),
            None,
            None,
        ));
    }
    out
}

pub(super) fn kimi(result: &Value) -> Reading {
    let data = result
        .get("data")
        .filter(|v| v.is_object())
        .unwrap_or(result);
    let quota = data.get("quota").filter(|v| v.is_object()).unwrap_or(data);
    let ratios = quota.get("usages").unwrap_or(&data["usages"]);
    let totals = |name: &str, row: &Value, mins| {
        let limit = num(&row["limit"]).filter(|v| *v > 0.0)?;
        let remaining = num(&row["remaining"]);
        let used = num(&row["used"]).or_else(|| Some(limit - remaining?));
        let u = unit(first(row, &["limitUnit", "usageUnit", "unit"]));
        let amounts = if u.is_some() || limit > 100.0 {
            remaining
                .or_else(|| Some((limit - used?).max(0.0)))
                .map(|r| (r, limit))
        } else {
            None
        };
        window(
            name,
            ratio(used, Some(limit)),
            first(row, &["resetTime", "resetAt"]),
            Some(mins),
            amounts,
            u,
        )
    };
    let mut out = Reading::default();
    if let Some(limits) = quota.get("limits").unwrap_or(&data["limits"]).as_array() {
        for row in limits {
            let d = &row["window"];
            let Some(n) = count(&d["duration"]).filter(|v| (1..=43200).contains(v)) else {
                continue;
            };
            let unit = d["timeUnit"].as_str().unwrap_or("").to_uppercase();
            let factor = match unit.strip_prefix("TIME_UNIT_").unwrap_or(&unit) {
                "MINUTE" => 1,
                "HOUR" => 60,
                "DAY" => 1440,
                "WEEK" => 10080,
                _ => continue,
            };
            let mins = n * factor;
            if !out.windows.iter().any(|w| w["durationMinutes"] == mins) {
                out.push(totals(&period(mins), &row["detail"], mins));
            }
        }
    }
    for (a, b, mins, name) in [
        ("limit5h", "limit_5h", 300, "Five-hour limit"),
        ("limit7d", "limit_7d", 10080, "Weekly limit"),
        (
            "monthTotal",
            "limit_month_total",
            43200,
            "Monthly membership credits",
        ),
    ] {
        if out.windows.iter().any(|w| w["name"] == name) {
            continue;
        }
        if mins == 10080
            && let Some(w) = totals(name, quota.get("usage").unwrap_or(&data["usage"]), mins)
        {
            out.windows.push(w);
            continue;
        }
        let row = first(ratios, &[a, b]);
        out.push(window(
            name,
            num(first(row, &["usedRatio", "used_ratio"])).map(|n| n * 100.0),
            first(row, &["resetAt", "reset_time", "resetTime"]),
            Some(mins),
            None,
            None,
        ));
    }
    out.plan_name = plan(quota.get("planName").unwrap_or(&data["planName"]))
        .or_else(|| (!out.windows.is_empty()).then(|| "Kimi Membership".into()));
    if out.windows.is_empty() {
        out.message=Some("Kimi Code returned no membership quota. Open Kimi Membership to view available credits.".into());
    } else if !out
        .windows
        .iter()
        .any(|w| w["name"] == "Monthly membership credits")
    {
        out.message = Some(
            "Kimi Code did not return shared monthly credits. View them in Kimi Membership.".into(),
        );
    }
    out
}

pub(super) fn glm(result: &Value) -> Reading {
    let data = result
        .get("data")
        .filter(|v| v.is_object())
        .unwrap_or(result);
    let mut out = Reading {
        plan_name: plan(first(data, &["planName", "plan"])),
        ..Reading::default()
    };
    for row in data["limits"].as_array().into_iter().flatten() {
        let timed = match row["type"].as_str() {
            Some("TOKENS_LIMIT") => false,
            Some("TIME_LIMIT") => true,
            _ => continue,
        };
        let unit_id = count(&row["unit"]);
        let n = count(&row["number"]);
        let mins = if timed && n == Some(1) && unit_id == Some(5) {
            Some(43200)
        } else {
            let factor = match unit_id {
                Some(1) => Some(1440),
                Some(3) => Some(60),
                Some(5) => Some(1),
                Some(6) => Some(10080),
                _ => None,
            };
            n.filter(|n| *n > 0)
                .zip(factor)
                .and_then(|(n, f)| n.checked_mul(f))
                .filter(|n| *n <= i64::MAX as u64)
        };
        let label = if timed {
            format!(
                "MCP · {}",
                mins.map(period).as_deref().unwrap_or("Usage limit")
            )
        } else {
            mins.map(period).unwrap_or_else(|| "Token limit".into())
        };
        let limit = num(&row["usage"]);
        let current = num(&row["currentValue"]);
        let remaining = num(&row["remaining"]);
        let used = ratio(current.or_else(|| Some(limit? - remaining?)), limit)
            .or_else(|| num(&row["percentage"]));
        out.push(window(
            &label,
            used,
            &row["nextResetTime"],
            mins,
            remaining
                .or_else(|| Some((limit? - current?).max(0.0)))
                .zip(limit),
            unit(first(row, &["usageUnit", "metricUnit", "unitName"])),
        ));
    }
    out
}

pub(super) fn minimax(result: &Value, model: Option<&str>, now: f64) -> Reading {
    if let Some(code) = result["base_resp"].get("status_code")
        && count(code) != Some(0)
    {
        return Reading::message(
            "The provider did not return account quota. Check your sign-in or API key.",
        );
    }
    let data = result
        .get("data")
        .filter(|v| v.is_object())
        .unwrap_or(result);
    let rows = data["model_remains"]
        .as_array()
        .map(Vec::as_slice)
        .unwrap_or_default();
    let selected = rows
        .iter()
        .find(|v| {
            v["model_name"]
                .as_str()
                .is_some_and(|s| s.eq_ignore_ascii_case(model.unwrap_or("general")))
        })
        .or_else(|| (model.is_none() && rows.len() == 1).then(|| &rows[0]));
    let Some(row) = selected else {
        return Reading::message("MiniMax did not return quota for the selected model.");
    };
    let mut out = Reading {
        plan_name: plan(data.get("plan_name").unwrap_or(&row["plan_name"])),
        ..Reading::default()
    };
    for (kind, mins, reset) in [
        ("interval", 300, "end_time"),
        ("weekly", 10080, "weekly_end_time"),
    ] {
        let field = |name| &row[format!("current_{kind}_{name}")];
        if count(field("status")) == Some(3) {
            continue;
        }
        let remain = num(field("remaining_count")).or_else(|| num(field("usage_count")));
        let limit = num(field("total_count"));
        let valid = |n: &f64| (0.0..=100.0).contains(n);
        let pct = num(field("remaining_percent"))
            .filter(valid)
            .or_else(|| ratio(remain, limit).filter(valid));
        let fallback = if kind == "weekly" {
            num(&row["weekly_remains_time"])
                .filter(|n| *n >= 0.0)
                .map(|n| json!(now + n / 1000.0))
        } else {
            None
        };
        out.push(window(
            &period(mins),
            pct.map(|n| 100.0 - n),
            row.get(reset).or(fallback.as_ref()).unwrap_or(&Value::Null),
            Some(mins),
            remain.zip(limit),
            Some("requests"),
        ));
    }
    out
}
