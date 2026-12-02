use crate::store::{Record, Stamp};
use chrono::{Datelike, Duration, Timelike};
use regex::Regex;
use rust_decimal::Decimal;
use serde::Deserialize;
use std::collections::{HashMap, HashSet};
use std::sync::LazyLock;

#[derive(Default, Deserialize)]
#[serde(default)]
pub struct Catalog {
    sources: Vec<Source>,
}

#[derive(Deserialize)]
struct Source {
    id: String,
    #[serde(default)]
    rates: Vec<Rate>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Rate {
    model: String,
    #[serde(default)]
    minimum_input: u64,
    input: Decimal,
    output: Decimal,
    cache_read: Option<Decimal>,
    cache_write: Option<Decimal>,
    long_cache_write: Option<Decimal>,
    off_peak: Option<OffPeak>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct OffPeak {
    input: Decimal,
    output: Decimal,
    cache_read: Decimal,
    #[serde(rename = "peakUTC", alias = "peakUtc")]
    peak_utc: Vec<PeakWindow>,
}

#[derive(Deserialize)]
struct PeakWindow {
    start: u16,
    end: u16,
}

impl OffPeak {
    fn applies(&self, stamp: Stamp) -> bool {
        if stamp.timestamp() < 1_786_896_000
            || self.peak_utc.is_empty()
            || !self
                .peak_utc
                .iter()
                .all(|window| window.start < window.end && window.end <= 1440)
        {
            return false;
        }
        let minute = (stamp.hour() * 60 + stamp.minute()) as u16;
        if stamp.weekday().num_days_from_monday() >= 5
            || !self
                .peak_utc
                .iter()
                .any(|window| (window.start..window.end).contains(&minute))
        {
            return true;
        }
        let Some(china) = stamp.checked_add_signed(Duration::hours(8)) else {
            return false;
        };
        let date = china.year() * 10_000 + china.month() as i32 * 100 + china.day() as i32;
        matches!(date,
            20260101..=20260103 | 20260215..=20260223 | 20260404..=20260406 | 20260501..=20260505 |
            20260619..=20260621 | 20260925..=20260927 | 20261001..=20261007 |
            20270101..=20270103 | 20270205..=20270213 | 20270403..=20270405 | 20270501..=20270505 |
            20270609 | 20270915 | 20271001..=20271007)
    }
}

type ModelSources = Vec<(String, String)>;

#[derive(Default)]
pub struct Prices {
    tiers: HashMap<String, HashMap<String, Vec<Rate>>>,
    matches: HashMap<(String, Option<String>, bool), ModelSources>,
}

impl Prices {
    pub fn new(catalog: Catalog) -> Self {
        let mut seen = HashSet::new();
        let mut tiers = HashMap::new();
        for source in catalog.sources {
            if !seen.insert(source.id.clone()) {
                continue;
            }
            let mut rates: HashMap<_, Vec<Rate>> = HashMap::new();
            for rate in source.rates {
                rates.entry(rate.model.clone()).or_default().push(rate);
            }
            for tiers in rates.values_mut() {
                tiers.sort_by_key(|rate| std::cmp::Reverse(rate.minimum_input));
            }
            tiers.insert(source.id, rates);
        }
        Self {
            tiers,
            matches: HashMap::new(),
        }
    }

    pub fn estimate(&mut self, row: &Record, native: bool) -> Option<Decimal> {
        if let Some(reported) = row
            .reported_cost_usd
            .filter(|amount| *amount >= Decimal::ZERO)
        {
            return Some(reported);
        }
        let model = row.model.as_ref()?;
        let input = row.tokens.input?;
        let desktop = row.location.provider == "cursor";
        let options = self
            .matches
            .entry((model.clone(), row.model_vendor.clone(), desktop))
            .or_insert_with(|| candidates(model, row.model_vendor.as_deref(), desktop, native));
        for (vendor, model) in options {
            if let Some(rate) = self
                .tiers
                .get(vendor)
                .and_then(|source| source.get(model))
                .and_then(|rates| rates.iter().find(|rate| rate.minimum_input <= input))
            {
                return rate.estimate(row, input);
            }
        }
        None
    }
}

pub(crate) fn individual_rate(
    value: serde_json::Value,
    row: Record,
) -> crate::Result<Option<Decimal>> {
    let rate: Rate = serde_json::from_value(value)?;
    Ok(row
        .tokens
        .input
        .and_then(|input| rate.estimate(&row, input)))
}

impl Rate {
    fn estimate(&self, row: &Record, input: u64) -> Option<Decimal> {
        let output = row.tokens.output?;
        let reads = row.tokens.cached_input.unwrap_or(0);
        let writes = row.tokens.cache_write.unwrap_or(0);
        let long_writes = row.cache_write_long.unwrap_or(0);
        let discount = self
            .off_peak
            .as_ref()
            .filter(|price| row.stamp.is_some_and(|stamp| price.applies(stamp)));
        let input_rate = discount.map_or(self.input, |rate| rate.input);
        let output_rate = discount.map_or(self.output, |rate| rate.output);
        let read = discount.map(|rate| rate.cache_read).or(self.cache_read);
        let read_rate = read.unwrap_or(input_rate);
        let write_rate = self.cache_write.unwrap_or(input_rate);
        if (row.tokens.cached_input.is_none() && read_rate != input_rate)
            || (reads > 0 && read.is_none())
            || (row.tokens.cache_write.is_none() && write_rate != input_rate)
        {
            return None;
        }
        [
            (input.checked_sub(reads)?.checked_sub(writes)?, input_rate),
            (reads, read_rate),
            (writes.checked_sub(long_writes)?, write_rate),
            (long_writes, self.long_cache_write.unwrap_or(write_rate)),
            (output, output_rate),
        ]
        .into_iter()
        .try_fold(Decimal::ZERO, |sum, (tokens, rate)| {
            sum.checked_add(Decimal::from(tokens).checked_mul(rate)?)
        })?
        .checked_div(Decimal::from(1_000_000))
    }
}

pub fn model_id(model: &str) -> String {
    static QUALIFIER: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"\s*\([^)]*(?:deprecated|retired|limited availability)[^)]*\).*").unwrap()
    });
    static SEPARATOR: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"[^a-z0-9.\-]+").unwrap());
    let raw = model
        .rsplit('/')
        .find(|component| !component.is_empty())
        .unwrap_or(model)
        .to_ascii_lowercase();
    let label = QUALIFIER.replace(&raw, "");
    let mut name = SEPARATOR
        .replace_all(&label, "-")
        .trim_matches('-')
        .to_owned();
    if name.starts_with("claude-") {
        name = name.replace('.', "-");
    }
    name
}

fn candidates(
    model: &str,
    vendor: Option<&str>,
    desktop: bool,
    native: bool,
) -> Vec<(String, String)> {
    static SNAPSHOT: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"-(?:20\d{2}-\d{2}-\d{2}|20\d{6}|latest)$").unwrap());

    let name = model_id(model);
    let base = SNAPSHOT.replace(&name, "");
    let prefixes = [
        ("claude-", "anthropic"),
        ("gpt-", "openai"),
        ("grok-", "xai"),
        ("gemini-", "google"),
        ("glm-", "zai"),
        ("kimi-", "moonshot"),
        ("moonshot-", "moonshot"),
        ("composer-", "cursor"),
        ("minimax-", "minimax"),
        ("deepseek-", "deepseek"),
        ("mimo-", "mimo"),
        ("muse-", "muse"),
    ];
    let vendor = prefixes
        .iter()
        .find(|(prefix, _)| name.starts_with(prefix))
        .map(|(_, source)| *source)
        .or_else(|| {
            (native
                && matches!(
                    name.as_bytes(),
                    [b'o', b'1'..=b'9'] | [b'o', b'1'..=b'9', b'-', ..]
                ))
            .then_some("openai")
        })
        .or(vendor)
        .unwrap_or("");
    let mut sources = Vec::new();
    if desktop && vendor != "cursor" {
        sources.push("cursor");
    }
    sources.push(vendor);
    let mut result = Vec::new();
    for source in sources {
        result.push((source.to_ascii_lowercase(), name.clone()));
        if base != name {
            result.push((source.to_ascii_lowercase(), base.to_string()));
        }
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn estimates_context_tiers_and_distinguishes_missing_cache_counters() {
        let catalog = serde_json::from_value(json!({"sources": [{
            "id": "openai",
            "rates": [
                {"model": "gpt-example", "input": 2, "output": 10, "cacheRead": 0.2},
                {"model": "gpt-example", "input": 4, "output": 15, "cacheRead": 0.4, "minimumInput": 100}
            ]
        }]})).unwrap();
        let mut prices = Prices::new(catalog);
        let record = |input, cached: Option<u64>| {
            let mut tokens = json!({"input": input, "output": 10, "reasoning": 5});
            if let Some(cached) = cached {
                tokens["cachedInput"] = json!(cached);
            }
            serde_json::from_value::<Record>(json!({
                "provider": "codex", "conversationID": "chat", "eventID": "turn",
                "model": "openai/gpt-example-2026-11-01", "tokens": tokens
            }))
            .unwrap()
        };
        assert_eq!(
            prices.estimate(&record(99, Some(50)), true),
            Some(Decimal::new(208, 6))
        );
        assert_eq!(
            prices.estimate(&record(100, Some(50)), true),
            Some(Decimal::new(370, 6))
        );
        assert_eq!(prices.estimate(&record(100, None), true), None);
    }

    #[test]
    fn deepseek_uses_timestamp_and_chinese_holidays_for_the_off_peak_tariff() {
        let catalog = serde_json::from_value(json!({"sources": [{
            "id": "deepseek", "rates": [{
                "model": "deepseek-flash", "input": 0.3, "output": 0.6, "cacheRead": 0.08,
                "offPeak": {"input": 0.15, "output": 0.3, "cacheRead": 0.04,
                            "peakUTC": [{"start": 60, "end": 240}, {"start": 360, "end": 600}]}
            }]
        }]}))
        .unwrap();
        let mut pricing = Prices::new(catalog);
        let peak = Decimal::new(79, 2);
        let discount = Decimal::new(395, 3);
        for (timestamp, expected) in [
            (None, peak),
            (Some("2026-08-16T15:59:59Z"), peak),
            (Some("2026-11-23T00:59:59Z"), discount),
            (Some("2026-11-23T01:00:00Z"), peak),
            (Some("2026-11-23T12:00:00+08:00"), discount),
            (Some("2026-11-23T06:00:00Z"), peak),
            (Some("2026-11-23T10:00:00Z"), discount),
            (Some("2026-11-22T02:00:00Z"), discount),
            (Some("2026-10-01T02:00:00Z"), discount),
        ] {
            let record = serde_json::from_value(json!({
                "provider": "dsh", "conversationID": "demo", "eventID": "request",
                "model": "deepseek-flash", "timestamp": timestamp,
                "tokens": {"input": 1_000_000, "output": 1_000_000, "cachedInput": 500_000}
            }))
            .unwrap();
            assert_eq!(
                pricing.estimate(&record, true),
                Some(expected),
                "{timestamp:?}"
            );
        }
    }
}
