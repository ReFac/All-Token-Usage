use crate::{Result, price_feed, report, state, store};
use chrono::{DateTime, Utc};
use serde_json::{Value, json};
use std::{io::Read, path::Path, time::Duration};

fn configured() -> Vec<Value> {
    serde_json::from_str(include_str!("price_sources.json"))
        .expect("invalid built-in price feed catalog")
}

fn sources(saved: &Value) -> Vec<Value> {
    let mut sources = configured();
    for source in &mut sources {
        if let Some(prior) = saved["sources"]
            .as_array()
            .and_then(|rows| rows.iter().find(|row| row["id"] == source["id"]))
        {
            for key in ["rates", "message", "fetchedAt"] {
                if let Some(value) = prior.get(key) {
                    source[key] = value.clone();
                }
            }
        }
        if source.get("rates").is_none() {
            source["rates"] = json!([]);
        }
    }
    if let Some(rows) = saved["sources"].as_array() {
        for row in rows {
            if !sources.iter().any(|source| source["id"] == row["id"]) {
                sources.push(row.clone());
            }
        }
    }
    sources
}

fn fetch(client: &ureq::Agent, mut source: Value) -> Value {
    let id = source["id"].as_str().unwrap();
    let url = source["url"].as_str().unwrap();
    let mut urls = Vec::new();
    if matches!(id, "openai" | "zai") {
        urls.push(format!("{url}.md"));
    }
    urls.push(url.to_owned());
    let mut message = "Could not retrieve the official pricing page.";
    for url in urls {
        let response = client
            .get(&url)
            .header("User-Agent", "Mozilla/5.0")
            .header("Accept-Language", "en-US,en;q=0.9")
            .header(
                "Accept",
                if id == "mimo" {
                    "text/markdown"
                } else {
                    "text/html,*/*;q=0.8"
                },
            )
            .call();
        let Ok(response) = response else { continue };
        let mut data = Vec::new();
        if response
            .into_body()
            .into_reader()
            .take(12_000_001)
            .read_to_end(&mut data)
            .is_err()
            || data.len() > 12_000_000
        {
            continue;
        }
        let time = Utc::now();
        let rates = price_feed::parse(id, &String::from_utf8_lossy(&data), time);
        if !rates.is_empty() {
            source["rates"] = Value::Array(rates);
            source["fetchedAt"] = json!(reference_seconds(time));
            return source;
        }
        message = "The official page did not expose recognized model rate tables.";
    }
    source["message"] = json!(message);
    source
}

fn reference_seconds(time: DateTime<Utc>) -> f64 {
    (time.timestamp_millis() - 978_307_200_000) as f64 / 1000.0
}

fn merge_source(prior: &Value, mut fetched: Value) -> Value {
    let has = |source: &Value, predicate: fn(&Value) -> bool| {
        source["rates"]
            .as_array()
            .is_some_and(|rows| rows.iter().any(predicate))
    };
    let tier = |r: &Value| r["minimumInput"].as_u64().unwrap_or(0) > 0;
    let discount = |r: &Value| r["offPeak"].is_object();
    if fetched["rates"].is_array() {
        let lost = match fetched["id"].as_str() {
            Some("deepseek") if has(prior, discount) && !has(&fetched, discount) => {
                Some("Could not refresh the official off-peak tariff.")
            }
            Some("openai") if has(prior, tier) && !has(&fetched, tier) => {
                Some("Could not refresh the official long-context rates.")
            }
            _ => None,
        };
        if let Some(message) = lost {
            fetched["message"] = json!(message);
        } else {
            return fetched;
        }
    }
    fetched["rates"] = prior.get("rates").cloned().unwrap_or_else(|| json!([]));
    if let Some(stamp) = prior.get("fetchedAt") {
        fetched["fetchedAt"] = stamp.clone();
    }
    fetched
}

pub fn catalog(root: &Path, refresh: bool) -> Result<Value> {
    if refresh {
        let client: ureq::Agent = ureq::Agent::config_builder()
            .timeout_global(Some(Duration::from_secs(15)))
            .https_only(true)
            .build()
            .into();
        let fetched = std::thread::scope(|scope| {
            let workers: Vec<_> = configured()
                .into_iter()
                .map(|source| scope.spawn(|| fetch(&client, source)))
                .collect();
            workers
                .into_iter()
                .map(|w| w.join().map_err(|_| "Price request failed."))
                .collect::<std::result::Result<Vec<_>, _>>()
        })?;
        let saved = state::update(root, "prices.json", state::Object::new(), |store| {
            let mut rows = store
                .remove("sources")
                .and_then(|v| {
                    if let Value::Array(rows) = v {
                        Some(rows)
                    } else {
                        None
                    }
                })
                .unwrap_or_default();
            for item in fetched {
                if let Some(i) = rows.iter().position(|old| old["id"] == item["id"]) {
                    rows[i] = merge_source(&rows[i], item);
                } else {
                    rows.push(merge_source(&Value::Null, item));
                }
            }
            store.insert("lastAttemptAt".into(), json!(reference_seconds(Utc::now())));
            store.insert("sources".into(), Value::Array(rows));
            Ok(true)
        })?;
        return Ok(Value::Object(saved));
    }
    let mut saved = Value::Object(store::read(root, "prices.json")?);
    saved["sources"] = Value::Array(sources(&saved));
    Ok(saved)
}

pub fn print(root: &Path, refresh: bool, json: bool, native: bool) -> Result<()> {
    let mut value = catalog(root, refresh)?;
    if json {
        if native {
            fn date(field: &mut Value) {
                if let Some(s) = field.as_f64().and_then(|v| {
                    DateTime::from_timestamp_micros(((v + 978_307_200.0) * 1e6).round() as i64)
                }) {
                    *field = Value::String(store::wire_date(s, true, false));
                }
            }
            if let Some(time) = value.get_mut("lastAttemptAt") {
                date(time);
            }
            for source in value["sources"].as_array_mut().into_iter().flatten() {
                if let Some(time) = source.get_mut("fetchedAt") {
                    date(time);
                }
            }
        }
        return crate::write_json(std::io::stdout().lock(), &value);
    }
    let settings: store::Settings = store::read(root, "settings.json")?;
    let zh = settings.chinese(native);
    for source in value["sources"].as_array().into_iter().flatten() {
        println!(
            "{} · {} · {} {}",
            report::safe(source["name"].as_str().unwrap_or("")),
            report::safe(source["url"].as_str().unwrap_or("")),
            source["rates"].as_array().map_or(0, Vec::len),
            if zh { "个价格条目" } else { "rates" }
        );
        if let Some(message) = source["message"].as_str() {
            println!("  {}", report::safe(message));
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn partial_or_failed_refresh_preserves_last_complete_prices() {
        let prior = json!({"id":"openai","rates":[{"minimumInput":100}],"fetchedAt":20});
        for response in [
            json!({"id":"openai","rates":[{"minimumInput":0}],"fetchedAt":40}),
            json!({"id":"openai","message":"offline"}),
        ] {
            let next = merge_source(&prior, response);
            assert_eq!(next["rates"], prior["rates"]);
            assert_eq!(next["fetchedAt"], 20);
            assert!(next["message"].is_string());
        }
    }
}
