use crate::report::grouped;
use crate::store::{Record, Stamp, wire_date};
use chrono::{DateTime, Duration, Utc};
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
    let mut peak = None;
    let mut total = 0;
    for (&stamp, &amount) in &minutes {
        peak = peak.max(Some((amount, stamp)));
        total += amount;
    }
    let hour = minutes.last_key_value().map(|(&latest, _)| {
        let start = latest
            .checked_sub_signed(Duration::minutes(59))
            .unwrap_or(DateTime::<Utc>::MIN_UTC);
        (start, latest)
    });
    let hour_peak = hour.and_then(|(start, _)| {
        minutes
            .range(start..)
            .map(|(&stamp, &amount)| (amount, stamp))
            .max()
    });
    let average = peak.map(|_| total as f64 / minutes.len() as f64);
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
            let print_peak = |label: &str, amount: u128, stamp| {
                let amount = u64::try_from(amount).map_or_else(|_| amount.to_string(), grouped);
                println!(
                    "{label} · {amount} {unit} · {}",
                    wire_date(stamp, native, false)
                );
            };
            if let Some((amount, stamp)) = hour_peak {
                print_peak(
                    if zh {
                        "该小时峰值"
                    } else {
                        "Latest hour peak"
                    },
                    amount,
                    stamp,
                );
            }
            print_peak(
                if zh {
                    "范围内峰值"
                } else {
                    "Selected range peak"
                },
                amount,
                stamp,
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
    let recent: Vec<_> = hour
        .into_iter()
        .flat_map(|(_, latest)| {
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
        report["latestHourPeak"] =
            hour_peak.map_or(Value::Null, |(amount, stamp)| bucket(stamp, amount));
    }
    report
}
