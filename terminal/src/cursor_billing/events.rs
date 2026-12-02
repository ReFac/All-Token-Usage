use crate::{
    store::{Stamp, Tokens, wire_date},
    transcript::{self, Usage, count},
};
use chrono::Utc;
use ring::digest::{SHA256, digest};
use serde_json::{Value, json};
use std::cmp::Reverse;
use std::collections::{BTreeMap, HashMap, HashSet};

pub(super) fn model(v: &Value) -> Option<String> {
    let name = v.as_str()?.trim();
    if name.is_empty()
        || ["auto", "default", "unknown"]
            .iter()
            .any(|p| p.eq_ignore_ascii_case(name))
    {
        return None;
    }
    Some(
        name.strip_prefix("auto-balance:")
            .or_else(|| name.strip_prefix("auto-intelligence:"))
            .unwrap_or(name),
    )
    .filter(|s| !s.is_empty())
    .map(str::to_owned)
}

type BucketKey = (Reverse<i64>, Option<String>, Option<&'static str>);
type BucketCounts = (u64, [Option<u64>; 5]);

pub(super) struct Events<'a> {
    start: Stamp,
    end: Stamp,
    ids: &'a HashSet<String>,
    seen: HashSet<String>,
    buckets: BTreeMap<BucketKey, BucketCounts>,
    pub records: Vec<Usage>,
}
fn counts(row: &Value) -> Option<Tokens> {
    let usage = row["usage"].as_object()?;
    let mut prompt = None;
    let mut hit = None;
    let mut write = None;
    let mut output = None;
    for (key, value) in usage {
        match key.to_ascii_lowercase().replace(' ', "-").as_str() {
            "prompt-text-tokens" => prompt = count(value),
            "cached-prompt-text-tokens" => hit = count(value),
            "cache-write-text-tokens" => write = count(value),
            "completion-text-tokens" => output = count(value),
            _ => {}
        }
    }
    let input = transcript::token_sum(&[prompt, hit, write]);
    let reported = row
        .get("totalTokens")
        .or_else(|| row["displayExtras"].get("totalTokens"))
        .and_then(count);
    let total = reported.or_else(|| transcript::token_sum(&[Some(input?), Some(output?)]));
    let tokens = Tokens {
        input,
        output,
        cached_input: hit,
        cache_write: write,
        total,
        ..Tokens::default()
    };
    (tokens.measures().iter().any(Option::is_some) && transcript::valid(&tokens)).then_some(tokens)
}
impl<'a> Events<'a> {
    pub fn new(start: Stamp, end: Stamp, ids: &'a HashSet<String>) -> Self {
        Self {
            start,
            end,
            ids,
            seen: HashSet::new(),
            buckets: BTreeMap::new(),
            records: vec![],
        }
    }
    pub fn add(&mut self, row: &Value) {
        if row["product"] != "cursor" || row["chargeCategory"] != "usage" {
            return;
        }
        let Some(id) = row["billingItemId"].as_str().filter(|s| !s.is_empty()) else {
            return;
        };
        let Some(at) =
            transcript::stamp(&row["eventTime"]).filter(|t| *t >= self.start && *t <= self.end)
        else {
            return;
        };
        let Some(tokens) = counts(row) else {
            return;
        };
        if !self.seen.insert(id.to_owned()) {
            return;
        }
        let extra = &row["displayExtras"];
        let model = model(&extra["model"]);
        let raw = [
            &row["surface"],
            &extra["surface"],
            &row["clientType"],
            &extra["clientType"],
        ]
        .into_iter()
        .find_map(Value::as_str)
        .unwrap_or("");
        let source = match raw.to_ascii_lowercase().as_str() {
            "ide" | "desktop" => Some("ide"),
            "cli" => Some("cli"),
            "cloud-agent" | "cloud_agent" => Some("cloud"),
            _ => None,
        };
        let day = at
            .date_naive()
            .and_hms_opt(0, 0, 0)
            .unwrap()
            .and_utc()
            .timestamp()
            - 978307200;
        let entry = self
            .buckets
            .entry((Reverse(day), model.clone(), source))
            .or_insert((0, [Some(0); 5]));
        entry.0 += 1;
        for (sum, amount) in entry.1.iter_mut().zip([
            tokens.total,
            tokens.input,
            tokens.output,
            tokens.cached_input,
            tokens.cache_write,
        ]) {
            *sum = sum
                .and_then(|n| n.checked_add(amount?))
                .filter(|n| *n <= i64::MAX as u64);
        }
        if let Some(thread) = row["conversationId"]
            .as_str()
            .or_else(|| extra["conversationId"].as_str())
            .filter(|s| self.ids.contains(*s))
            && source.is_none_or(|s| s == "ide")
        {
            self.records.push(Usage {
                provider: "cursor",
                source: Some("ide"),
                event: format!("cursor-dashboard:{id}"),
                thread: thread.to_owned(),
                tokens,
                model,
                timestamp: Some(wire_date(at, false, false)),
                ..Usage::default()
            });
        }
    }
    pub fn result(self) -> Value {
        let buckets=self.buckets.into_iter().map(|((day,model,source),(events,[total,input,output,cached_input,cache_write]))|{
            let mut row=json!({"day":day.0,"events":events,"tokens":Tokens{total,input,output,cached_input,cache_write,..Tokens::default()}});
            if let Some(model)=model{row["model"]=json!(model);}
            if let Some(source)=source{row["source"]=json!(source);}
            row
        }).collect::<Vec<_>>();
        json!({"records":self.records,"report":{"buckets":buckets,"startAt":reference(self.start),"fetchedAt":reference(self.end)}})
    }
}
pub(super) fn reference(t: chrono::DateTime<Utc>) -> f64 {
    t.timestamp_micros() as f64 / 1_000_000.0 - 978307200.0
}
pub(super) fn legacy(
    rows: &[Value],
    start: Stamp,
    end: Stamp,
    ids: &HashSet<String>,
) -> Vec<Usage> {
    let mut seen = HashSet::new();
    let mut generations = HashMap::new();
    let mut results = Vec::new();
    for row in rows {
        let Some(thread) = row["conversationId"]
            .as_str()
            .or(row["conversation_id"].as_str())
            .filter(|s| ids.contains(*s))
        else {
            continue;
        };
        let client = row["clientType"]
            .as_str()
            .unwrap_or("")
            .to_ascii_lowercase();
        if row["isHeadless"] == true
            || row["product"].as_str().is_some_and(|s| s != "cursor")
            || client == "cli"
            || client.ends_with("_cli")
            || client.ends_with("_cloud_agent")
        {
            continue;
        }
        let timestamp = &row["timestamp"];
        let Some(at) = transcript::stamp(timestamp)
            .or_else(|| transcript::stamp(&json!(timestamp.as_str()?.parse::<i64>().ok()?)))
            .filter(|d| *d >= start && *d <= end)
        else {
            continue;
        };
        let fields = &row["tokenUsage"];
        let (Some(fresh), Some(output)) = (
            count(&fields["inputTokens"]),
            count(&fields["outputTokens"]),
        ) else {
            continue;
        };
        let read = count(&fields["cacheReadTokens"]);
        let write = count(&fields["cacheWriteTokens"]);
        let Some(input) = transcript::token_sum(&[Some(fresh), read, write]) else {
            continue;
        };
        let name = model(&row["model"]);
        let identity =
            if let Some(reported) = row["usageEventId"].as_str().filter(|s| !s.is_empty()) {
                if !seen.insert(reported.to_owned()) {
                    continue;
                }
                format!("legacy-id:{reported}")
            } else {
                // Match the original macOS ID to preserve existing deduplication.
                let stamp = at.timestamp_micros() as f64 / 1_000_000.;
                let time = if stamp.fract() == 0. {
                    format!("{stamp:.1}")
                } else {
                    stamp.to_string()
                };
                let key = [
                    thread.to_owned(),
                    time,
                    name.clone().unwrap_or_default(),
                    fresh.to_string(),
                    output.to_string(),
                    read.map(|n| n.to_string()).unwrap_or_default(),
                    write.map(|n| n.to_string()).unwrap_or_default(),
                ]
                .join("\u{1f}");
                let hash = digest(&SHA256, key.as_bytes())
                    .as_ref()
                    .iter()
                    .map(|b| format!("{b:02x}"))
                    .collect::<String>();
                let n = generations.entry(hash.clone()).or_insert(0);
                let id = format!("legacy:{hash}:{n}");
                *n += 1;
                id
            };
        results.push(Usage {
            provider: "cursor",
            source: Some("ide"),
            event: format!("cursor-dashboard:{identity}"),
            thread: thread.to_owned(),
            model: name,
            timestamp: Some(wire_date(at, false, false)),
            tokens: Tokens {
                input: Some(input),
                output: Some(output),
                cached_input: read,
                cache_write: write,
                ..Tokens::default()
            },
            ..Usage::default()
        });
    }
    results
}
