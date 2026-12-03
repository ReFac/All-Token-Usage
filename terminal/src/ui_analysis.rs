//! Small typed bridges for native views. Snapshot preparation runs once per data revision.
use crate::{
    Result,
    pricing::{Catalog, Prices},
    store::{self, Record},
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, value::RawValue};
use std::{
    collections::HashMap,
    ffi::OsString,
    fs,
    io::{self, BufWriter},
    path::Path,
};

#[derive(Serialize)]
struct PricedEvent {
    record: Box<RawValue>,
    cost: Option<String>,
}
#[derive(Deserialize)]
struct PricesRequest {
    catalog: Catalog,
    records: Vec<Record>,
}
fn identity(row: &Record) -> String {
    [
        &row.location.provider[..],
        &row.location.id,
        row.location.origin.as_deref().unwrap_or(""),
        &row.event_id,
    ]
    .into_iter()
    .map(|s| format!("{}:{s}", s.len()))
    .collect()
}
fn history(root: &Path, path: &Path) -> Result<()> {
    let mut prices = Prices::new(store::read::<Catalog>(root, "prices.json")?);
    let records: HashMap<String, Box<RawValue>> = store::read(root, "usage.json")?;
    let mut rows = Vec::with_capacity(records.len());
    for (_, raw) in records {
        let row: Record = serde_json::from_str(raw.get())?;
        let cost = prices.estimate(&row, true).map(|v| v.to_string());
        rows.push((
            std::cmp::Reverse(row.stamp),
            identity(&row),
            PricedEvent { record: raw, cost },
        ));
    }
    rows.sort_unstable_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    let mut file = fs::File::create_new(path)?;
    let mut writer = BufWriter::new(&mut file);
    serde_json::to_writer(&mut writer, &EventList(rows))?;
    use std::io::Write;
    writer.flush()?;
    Ok(())
}
struct EventList(Vec<(std::cmp::Reverse<Option<store::Stamp>>, String, PricedEvent)>);
impl Serialize for EventList {
    fn serialize<S: serde::Serializer>(
        &self,
        serializer: S,
    ) -> std::result::Result<S::Ok, S::Error> {
        serializer.collect_seq(self.0.iter().map(|event| &event.2))
    }
}
pub fn command(args: &[OsString]) -> Result<()> {
    let command = args
        .first()
        .and_then(|s| s.to_str())
        .ok_or("Missing analysis command.")?;
    match (command, args.len()) {
        ("history", 2) => history(&store::directory()?, Path::new(&args[1])),
        ("inspect", 1) => {
            let request = serde_json::from_reader(io::BufReader::new(io::stdin().lock()))?;
            crate::write_json(io::stdout().lock(), &inspection(request)?)?;
            Ok(())
        }
        ("sample", 1) => {
            let request = serde_json::from_reader(io::BufReader::new(io::stdin().lock()))?;
            crate::write_json(io::stdout().lock(), &crate::live::sample_for_ui(request)?)?;
            Ok(())
        }
        ("recent", 1) => {
            let since = serde_json::from_reader(io::BufReader::new(io::stdin().lock()))?;
            let rows = crate::live::recent_records(&store::directory()?, since)?;
            crate::write_records(io::stdout().lock(), rows.iter(), false)?;
            Ok(())
        }
        ("prices", 1) => {
            let input: PricesRequest =
                serde_json::from_reader(io::BufReader::new(io::stdin().lock()))?;
            let mut prices = Prices::new(input.catalog);
            let results: Vec<_> = input
                .records
                .iter()
                .map(|r| prices.estimate(r, true).map(|v| v.to_string()))
                .collect();
            crate::write_json(io::stdout().lock(), &results)?;
            Ok(())
        }
        ("rate", 1) => {
            let request: Value = serde_json::from_reader(io::stdin().lock())?;
            let result = crate::pricing::individual_rate(
                request["rate"].clone(),
                serde_json::from_value(request["record"].clone())?,
            )?;
            crate::write_json(io::stdout().lock(), &result.map(|v| v.to_string()))?;
            Ok(())
        }
        ("recorded-speed", 1) => {
            let records: Vec<Record> =
                serde_json::from_reader(io::BufReader::new(io::stdin().lock()))?;
            crate::write_json(
                io::stdout().lock(),
                &crate::speed::recorded(&records, true, true, false),
            )?;
            Ok(())
        }
        _ => Err("Unknown analysis command.".into()),
    }
}

fn inspection(mut request: Value) -> Result<Value> {
    let now = chrono::Utc::now();
    let since = request["recentSince"]
        .as_i64()
        .ok_or("Invalid live-reading cutoff.")?;
    let mut rows = request["stored"]
        .as_array_mut()
        .map(std::mem::take)
        .unwrap_or_default();
    let mut turns = Vec::new();
    if request["sources"]
        .as_array()
        .is_some_and(|tools| !tools.is_empty())
    {
        request["recentSince"] =
            Value::from(request["sourceRecentSince"].as_i64().unwrap_or(since));
        request["dataDirectory"] = serde_json::to_value(store::directory()?)?;
        request["environment"] = crate::agent::process_environment();
        request["includeManaged"] = Value::Bool(true);
        request["native"] = Value::Bool(true);
        let mut scans = crate::agent::scan(&request)?;
        for result in scans
            .as_object_mut()
            .into_iter()
            .flat_map(|m| m.values_mut())
        {
            if let Some(records) = result["records"].as_array_mut() {
                rows.append(records)
            }
            if let Some(items) = result["turns"].as_array_mut() {
                turns.append(items)
            }
        }
    }
    let mut events = HashMap::new();
    for mut row in rows {
        if !row["eventID"]
            .as_str()
            .is_some_and(|s| !s.is_empty() && !s.starts_with("cursor-dashboard:"))
        {
            continue;
        }
        if crate::transcript::stamp(&row["timestamp"])
            .is_none_or(|s| s.timestamp() < since || s > now)
        {
            continue;
        }
        let prior = events
            .entry(crate::merge::identity(&row))
            .or_insert(Value::Null);
        if prior.is_null() {
            *prior = row;
            continue;
        }
        if row["tokens"]["output"].as_u64() >= prior["tokens"]["output"].as_u64() {
            std::mem::swap(prior, &mut row)
        }
        for field in ["title", "parentTitle", "parentConversationID"] {
            if prior[field].is_null() && !row[field].is_null() {
                prior[field] = row[field].take();
            }
        }
    }
    let mut preferred = HashMap::new();
    for (key, priority) in events.values().filter_map(crate::merge::priority) {
        let rank = preferred.entry(key).or_insert(priority);
        *rank = (*rank).max(priority)
    }
    let records: Vec<_> = events
        .into_values()
        .filter(|r| crate::merge::priority(r).is_none_or(|(key, p)| preferred[&key] == p))
        .collect();
    Ok(serde_json::json!({"turns":turns,"records":records}))
}
