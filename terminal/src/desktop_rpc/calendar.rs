use crate::store::{Record, Stamp};
use chrono::{Days, Duration, Local, Months, NaiveDate, SecondsFormat, TimeZone, Timelike};
use serde_json::{Value, json};
use std::collections::BTreeMap;

pub fn bounds(
    period: &str,
    params: &Value,
    now: Stamp,
) -> Result<(Option<Stamp>, Option<Stamp>), String> {
    let today = now.with_timezone(&Local).date_naive();
    let days = match period {
        "last24h" => return Ok((Some(now - Duration::hours(24)), Some(now))),
        "all" => return Ok((None, None)),
        "custom" => {
            let read = |key: &str| {
                let text = params[key]
                    .as_str()
                    .ok_or("Choose both dates for a custom range.")?;
                crate::date_bound(text).map_err(|error| error.to_string())
            };
            let (start, end) = (read("from")?, read("until")?);
            if start >= end {
                return Err("The start date must precede the end date.".into());
            }
            return Ok((Some(start), Some(end)));
        }
        "today" => 1,
        "week" => 7,
        "month" => 30,
        _ => return Err("Invalid period.".into()),
    };
    let midnight = |day: NaiveDate| {
        let time = day.and_hms_opt(0, 0, 0).unwrap();
        // In zones with a midnight DST transition the first local instant can be 01:00.
        (0..=24)
            .find_map(|hour| {
                Local
                    .from_local_datetime(&(time + Duration::hours(hour)))
                    .earliest()
            })
            .map(|stamp| stamp.to_utc())
            .ok_or_else(|| "Invalid local calendar boundary.".to_owned())
    };
    Ok((
        Some(midnight(today - Days::new(days - 1))?),
        Some(midnight(today + Days::new(1))?),
    ))
}

const FIELDS: [&str; 6] = [
    "total",
    "input",
    "output",
    "cacheHit",
    "cacheWrite",
    "reasoning",
];
type Counts = [Option<u64>; 6];

fn bucket(date: String, counts: Counts) -> Value {
    let mut value = json!({"date": date});
    for (key, amount) in FIELDS.iter().zip(counts) {
        value[*key] = json!(amount);
    }
    value
}

pub struct Buckets {
    pub daily: Vec<Value>,
    pub activity: Vec<Value>,
    pub hourly: Vec<Value>,
}

pub fn buckets<'a>(
    records: impl IntoIterator<Item = &'a Record>,
    lower: Option<Stamp>,
    upper: Option<Stamp>,
    period: &str,
    months: u32,
    today: NaiveDate,
    hourly: bool,
) -> Buckets {
    let last = upper
        .map(|stamp| {
            (stamp - Duration::microseconds(1))
                .with_timezone(&Local)
                .date_naive()
        })
        .unwrap_or(today);
    let first = lower
        .map(|stamp| stamp.with_timezone(&Local).date_naive())
        .unwrap_or(today - Days::new(29))
        .max(last - Days::new(364));
    let activity_start = if period == "all" {
        today - Months::new(months) + Days::new(1)
    } else {
        first
    };
    let mut days = BTreeMap::<NaiveDate, Counts>::new();
    let mut hours = BTreeMap::<Stamp, Counts>::new();
    for row in records {
        let Some(local) = row.stamp.map(|t| t.with_timezone(&Local)) else {
            continue;
        };
        let day = local.date_naive();
        if day < first.min(activity_start) || day > last {
            continue;
        }
        let daily = days.entry(day).or_default();
        // Preserve the UTC offset for each occurrence of a repeated local hour.
        let hour = if let Some(start) = lower.filter(|_| period == "last24h") {
            start + Duration::hours((local.to_utc() - start).num_hours())
        } else {
            local.to_utc()
                - Duration::seconds((local.minute() * 60 + local.second()) as i64)
                - Duration::nanoseconds(i64::from(local.nanosecond()))
        };
        let mut by_hour = (hourly && day >= first).then(|| hours.entry(hour).or_default());
        let values = row.tokens.measures();
        for (i, source) in [0, 1, 2, 3, 5, 7].into_iter().enumerate() {
            if let Some(value) = values[source] {
                let add = |slot: &mut Option<u64>| {
                    *slot = Some(slot.unwrap_or(0).saturating_add(value).min(i64::MAX as u64));
                };
                add(&mut daily[i]);
                if let Some(count) = by_hour.as_mut() {
                    add(&mut count[i]);
                }
            }
        }
    }
    if hourly
        && matches!(period, "today" | "last24h")
        && let (Some(mut t), Some(end)) = (lower, upper)
    {
        while t < end {
            hours.entry(t).or_default();
            t += Duration::hours(1);
        }
    }
    let calendar = |from: NaiveDate| {
        from.iter_days()
            .take_while(|day| *day <= last)
            .map(|day| bucket(day.to_string(), days.get(&day).copied().unwrap_or_default()))
            .collect()
    };
    Buckets {
        daily: calendar(first),
        activity: calendar(activity_start),
        hourly: hours
            .into_iter()
            .map(|(time, counts)| {
                bucket(
                    time.with_timezone(&Local)
                        .to_rfc3339_opts(SecondsFormat::AutoSi, false),
                    counts,
                )
            })
            .collect(),
    }
}
