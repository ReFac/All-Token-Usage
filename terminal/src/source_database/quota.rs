use super::discovery::{Roots, walk};
use super::{first, metadata_time};
use chrono::{DateTime, Datelike, Duration, Local, NaiveDateTime, TimeZone, Utc};
use regex::Regex;
use serde_json::{Value, json};
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;
use std::sync::LazyLock;

fn date(value: &Value) -> Option<DateTime<Utc>> {
    if let Some(text) = value.as_str() {
        let raw = text.trim().replace(' ', "T");
        if let Ok(at) = DateTime::parse_from_rfc3339(&raw)
            .or_else(|_| DateTime::parse_from_str(&raw, "%Y-%m-%dT%H:%M:%S%.f%z"))
        {
            return Some(at.to_utc());
        }
        if let Ok(at) = NaiveDateTime::parse_from_str(&raw, "%Y-%m-%dT%H:%M:%S%.f") {
            return Local
                .from_local_datetime(&at)
                .earliest()
                .map(|d| d.to_utc());
        }
    }
    DateTime::parse_from_rfc3339(&metadata_time(value)?)
        .ok()
        .map(|s| s.to_utc())
}
fn reference_seconds(date: DateTime<Utc>) -> f64 {
    (date.timestamp() - 978307200) as f64 + date.timestamp_subsec_micros() as f64 / 1e6
}
fn window(name: &str, raw: &Value) -> Option<Value> {
    let number = |key: &str| {
        raw[key]
            .as_f64()
            .or_else(|| raw[key].as_str()?.parse::<f64>().ok())
            .filter(|n| n.is_finite() && *n >= 0.)
    };
    let (used, total, remaining) = (number("used")?, number("total")?, number("remaining")?);
    if total == 0.
        || remaining > total
        || !raw["unit"].is_null()
            && !raw["unit"].as_str().is_some_and(|s| {
                matches!(s.trim().to_ascii_lowercase().as_str(), "credit" | "credits")
            })
    {
        return None;
    }
    let mut row = json!({"name":name,"usedPercent":(used/total*100.).min(100.),"remainingAmount":remaining,"limitAmount":total,"unit":"credits"});
    if let Some(at) = date(first(raw, &["resetsAt", "resetAt"])).filter(|d| d.year() < 2100) {
        row["resetsAt"] = json!(reference_seconds(at));
    }
    Some(row)
}
fn entry(line: &str) -> Option<(DateTime<Utc>, Value)> {
    static STAMP: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"^\s*\[?(\d{4}-\d\d-\d\d[T ]\d\d:\d\d:\d\d(?:\.\d+)?(?:Z|[+-]\d\d:?\d\d)?)")
            .unwrap()
    });
    static LEGACY: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"\buserType=([\w+-]{1,32})\b.*?\bisQuotaExceeded=(?:true|false)\b.*?\buserQuota(?:=|\s+)used=([0-9.]+),\s*total=([0-9.]+),\s*remaining=([0-9.]+),\s*percentage=[0-9.]+,\s*unit=([\w-]+)").unwrap()
    });
    if !line.contains("\"qoderUsage\"") && !line.contains("isQuotaExceeded=") {
        return None;
    }
    let stamp = date(&json!(STAMP.captures(line)?.get(1)?.as_str()))?;
    if let Some(start) = line.find('{')
        && let Some(Ok(data)) = serde_json::Deserializer::from_str(&line[start..])
            .into_iter::<Value>()
            .next()
        && data["qoderUsage"].is_object()
    {
        return Some((stamp, data["qoderUsage"].clone()));
    }
    let caps = LEGACY.captures(line)?;
    Some((
        stamp,
        json!({"userType":caps[1],"userQuota":{"used":caps[2],"total":caps[3],"remaining":caps[4],"unit":caps[5]}}),
    ))
}
pub(super) fn read(roots: &Roots, name: &str, override_path: Option<&Path>) -> Option<Value> {
    let now = Utc::now();
    let oldest = now - Duration::days(7);
    let mut paths = Vec::new();
    if let Some(path) =
        override_path.filter(|p| p.is_file() && p.extension().is_some_and(|s| s == "log"))
    {
        paths.push(path.to_path_buf());
    } else {
        let (prefix, apps) = if name == "qoder" {
            ("QODER", ["Qoder", "com.qoder.app.stable"])
        } else {
            ("QODER_CN", ["QoderCN", "com.qodercn.app.stable"])
        };
        let dirs = if let Some(dir) = override_path.filter(|p| p.is_dir()) {
            vec![dir.to_owned()]
        } else if let Some(p) = roots.var(&format!("{prefix}_LOG_ROOT")) {
            vec![super::discovery::at(roots.home, p)]
        } else if let Some(p) = roots.var(&format!("{prefix}_HOME")) {
            vec![super::discovery::at(roots.home, p).join("logs")]
        } else {
            apps.map(|s| roots.desktop.join(s).join("logs")).to_vec()
        };
        for dir in dirs {
            walk(&dir, 4, |p| {
                if p.file_name()
                    .and_then(|n| n.to_str())
                    .is_some_and(|n| matches!(n, "main.log" | "renderer.log"))
                {
                    paths.push(p.to_owned());
                }
            });
        }
    }
    let mut recent: Vec<_> = paths
        .into_iter()
        .filter_map(|p| {
            if p.is_symlink() {
                return None;
            }
            let modified: DateTime<Utc> = p.metadata().ok()?.modified().ok()?.into();
            (modified >= oldest).then_some((modified, p))
        })
        .collect();
    recent.sort_by(|a, b| b.cmp(a));
    let mut best = None;
    for (_, path) in recent.into_iter().take(12) {
        let Ok(mut file) = File::open(path) else {
            continue;
        };
        let Ok(size) = file.seek(SeekFrom::End(0)) else {
            continue;
        };
        if file
            .seek(SeekFrom::Start(size.saturating_sub(2_000_000)))
            .is_err()
        {
            continue;
        }
        let mut buf = Vec::new();
        if file.take(2_000_000).read_to_end(&mut buf).is_err() {
            continue;
        }
        for line in String::from_utf8_lossy(&buf).lines().rev() {
            let Some((at, data)) = entry(line) else {
                continue;
            };
            if at < oldest
                || at > now + Duration::minutes(5)
                || best.as_ref().is_some_and(|(prev, _)| at <= *prev)
            {
                continue;
            }
            let windows: Vec<_> = [
                ("Plan credits", "userQuota"),
                ("Add-on credits", "addOnQuota"),
            ]
            .into_iter()
            .filter_map(|(title, key)| window(title, &data[key]))
            .collect();
            if windows.is_empty() {
                continue;
            }
            let mut reading =
                json!({"provider":name,"windows":windows,"checkedAt":reference_seconds(at)});
            if let Some(plan) = data["userType"].as_str().filter(|s| {
                s.len() <= 32
                    && s.bytes().next().is_some_and(|c| c.is_ascii_alphabetic())
                    && s.bytes().all(|c| {
                        c.is_ascii_alphanumeric() || matches!(c, b'_' | b'+' | b' ' | b'-')
                    })
            }) {
                reading["planName"] = json!(plan);
            }
            best = Some((at, reading));
        }
    }
    best.map(|(_, v)| v)
}
