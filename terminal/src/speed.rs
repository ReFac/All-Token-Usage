use crate::report::grouped;
use crate::store::{Record, Stamp, wire_date};
use chrono::{DateTime, Duration};
use serde_json::{Value, json};
use std::collections::BTreeMap;

pub fn recorded<'a>(
    events: impl IntoIterator<Item = &'a Record>,
    native: bool,
    json_output: bool,
    zh: bool,
) -> Value {
    let mut minutes = BTreeMap::<Stamp, u128>::new();
    let mut missing = 0;
    for row in events {
        let Some((output, date)) = row.tokens.output.zip(row.stamp) else {
            missing += 1;
            continue;
        };
        if output > 0
            && let Some(start) = DateTime::from_timestamp(date.timestamp().div_euclid(60) * 60, 0)
        {
            *minutes.entry(start).or_insert(0) += u128::from(output);
        }
    }
    let peak = minutes
        .iter()
        .map(|(&stamp, &amount)| (amount, stamp))
        .max();
    let average = peak.map(|_| minutes.values().sum::<u128>() as f64 / minutes.len() as f64);
    if !json_output {
        let unit = if zh { "Token/分钟" } else { "tokens/min" };
        println!(
            "{}",
            if zh {
                "已记录的输出 Token 速度"
            } else {
                "Recorded output token speed"
            }
        );
        if let (Some(value), Some((amount, stamp))) = (average, peak) {
            println!(
                "{} · {value:.1} {unit}",
                if zh {
                    "活跃分钟平均"
                } else {
                    "Average per active minute"
                }
            );
            let amount = u64::try_from(amount).map_or_else(|_| amount.to_string(), grouped);
            println!(
                "{} · {amount} {unit} · {}",
                if zh { "峰值分钟" } else { "Peak minute" },
                wire_date(stamp, native, false)
            );
        } else {
            println!(
                "{}",
                if zh {
                    "当前视图没有带时间的输出用量。"
                } else {
                    "No timed output usage in this view."
                }
            );
        }
        if missing > 0 {
            println!(
                "{} · {}",
                if zh {
                    "不完整记录"
                } else {
                    "Incomplete records"
                },
                grouped(missing)
            );
        }
        return Value::Null;
    }
    let bucket = |start, tokens: u128| json!({"start": wire_date(start, native, false), "tokens": tokens as f64});
    let recent: Vec<_> = minutes
        .last_key_value()
        .into_iter()
        .flat_map(|(&latest, _)| {
            (0..60)
                .rev()
                .filter_map(move |offset| latest.checked_sub_signed(Duration::minutes(offset)))
        })
        .map(|stamp| bucket(stamp, minutes.get(&stamp).copied().unwrap_or(0)))
        .collect();
    let mut report = json!({
        "activeMinutes": minutes.len(), "latestHour": recent, "missingEvents": missing
    });
    if peak.is_some() || !native {
        report["average"] = json!(average);
        report["peak"] = peak.map_or(Value::Null, |(amount, stamp)| bucket(stamp, amount));
    }
    report
}
