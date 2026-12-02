//! Short rolling windows of observed output increments, isolated by device and conversation.
mod families;
use crate::{
    Result, agent,
    desktop_rpc::{self, analytics::Data},
    merge, store,
};
use chrono::{DateTime, Utc};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, VecDeque},
    ffi::OsString,
    path::Path,
    thread,
    time::{Duration, Instant},
};

struct Remote {
    rows: Vec<Value>,
    job: Option<thread::JoinHandle<std::result::Result<Value, String>>>,
    after: Instant,
}
#[derive(Default)]
pub struct Monitor {
    scopes: HashMap<bool, Observer>,
    remotes: HashMap<String, Remote>,
}
#[derive(Default, serde::Deserialize, serde::Serialize)]
#[serde(default)]
struct Observer {
    #[serde(skip)]
    key: Value,
    seen: HashMap<String, (u64, i64)>,
    deltas: VecDeque<(i64, Value, u64)>,
    #[serde(skip)]
    sample: Value,
    #[serde(skip)]
    next: Option<Instant>,
}
type SessionKey = (String, String, String);
fn key(row: &Value) -> SessionKey {
    (
        row["provider"].as_str().unwrap_or_default().into(),
        row["conversationID"].as_str().unwrap_or_default().into(),
        row["origin"].as_str().unwrap_or_default().into(),
    )
}

pub fn interval(config: &Value) -> u64 {
    config["liveSpeedSeconds"]
        .as_u64()
        .filter(|n| (15..=60).contains(n))
        .unwrap_or(15)
}
fn matches(scope: &str, host: Option<&str>) -> bool {
    match (scope, host) {
        ("all", _) | ("local", None) => true,
        (scope, Some(h)) => scope.strip_prefix("remote:") == Some(h),
        _ => false,
    }
}

impl Monitor {
    fn remote_rows(&mut self, config: &Value, scope: &str, allow: bool) -> Vec<Value> {
        let hosts: Vec<_> = config["remoteHosts"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|r| r["destination"].as_str())
            .collect();
        self.remotes
            .retain(|name, _| hosts.contains(&name.as_str()));
        // Completed reads must release their slot even if the user has since selected another host.
        for (host, entry) in &mut self.remotes {
            if entry.job.as_ref().is_none_or(|job| !job.is_finished()) {
                continue;
            }
            let response = entry
                .job
                .take()
                .and_then(|job| job.join().ok())
                .and_then(|r| r.ok());
            entry.after =
                Instant::now() + Duration::from_secs(if response.is_some() { 1 } else { 30 });
            entry.rows = response
                .and_then(|mut v| v.as_array_mut().map(std::mem::take))
                .unwrap_or_default();
            for row in &mut entry.rows {
                if row.is_object() {
                    row["origin"] = json!(host);
                }
            }
        }
        let mut running = self.remotes.values().filter(|r| r.job.is_some()).count();
        let mut rows = vec![];
        for host in hosts
            .into_iter()
            .filter(|h| allow && matches(scope, Some(h)))
        {
            let entry = self.remotes.entry(host.into()).or_insert_with(|| Remote {
                rows: vec![],
                job: None,
                after: Instant::now(),
            });
            if entry.job.is_none() && running < 4 && Instant::now() >= entry.after {
                let name = host.to_owned();
                entry.job = Some(thread::spawn(move || crate::ssh::live(&name)));
                running += 1;
            }
            rows.extend(entry.rows.iter().filter(|r| r.is_object()).cloned());
        }
        rows
    }

    pub fn read(&mut self, root: &Path, data: &mut Data, p: &Value) -> Result<Value> {
        data.update(root)?;
        let config = data.config();
        let scope = desktop_rpc::origin(p.get("origin").unwrap_or(&json!("all")))?.to_owned();
        let project_scope = desktop_rpc::origin(
            p.get("projectOrigin")
                .filter(|v| !v.is_null())
                .unwrap_or(&json!("all")),
        )?
        .to_owned();
        let provider = p
            .get("provider")
            .filter(|v| !v.is_null())
            .map(|v| {
                v.as_str()
                    .and_then(crate::providers::identify)
                    .ok_or("Invalid provider.")
            })
            .transpose()?;
        let channel = p
            .get("tray")
            .map(|v| v.as_bool().ok_or("Invalid speed channel."))
            .transpose()?
            .unwrap_or(false);
        let remote = p
            .get("refreshRemote")
            .map(|v| v.as_bool().ok_or("Invalid remote speed flag."))
            .transpose()?
            .unwrap_or(false);
        let period = interval(config);
        let opts = json!([
            scope,
            provider,
            p["model"],
            p["session"],
            p["project"],
            project_scope,
            period,
            config["hostCLISwitches"],
            config["sourceOptions"],
            config["remoteHosts"],
            remote
        ]);
        if let Some(previous) = self
            .scopes
            .values()
            .find(|o| o.key == opts && o.next.is_some_and(|t| t > Instant::now()))
        {
            return Ok(previous.sample.clone());
        }
        let now = Utc::now();
        let floor = now.timestamp() - 180;
        let mut incoming = self.remote_rows(config, &scope, remote);
        for record in data
            .recent()
            .filter(|r| r.stamp.is_some_and(|s| s.timestamp() >= floor))
        {
            let mut r = serde_json::to_value(record)?;
            r["timestamp"] = json!(record.stamp);
            incoming.push(r);
        }
        if scope == "local" || scope == "all" {
            let tools: Vec<_> = [
                "codex",
                "claude",
                "antigravity",
                "grok",
                "cursor",
                "opencode",
                "zcode",
                "kimi",
            ]
            .into_iter()
            .filter(|t| {
                provider.is_none_or(|s| s == *t)
                    && data.settings().visible(t)
                    && data.settings().used(t, None)
            })
            .map(|id| json!({"id":id,"path":config["sourceOptions"][id]["path"]}))
            .collect();
            let scan = agent::scan(
                &json!({"home":store::home()?,"dataDirectory":root,"environment":agent::process_environment(),"includeManaged":true,"sources":tools,"recentSince":floor}),
            )?;
            if let Value::Object(scans) = scan {
                for (_, mut provider) in scans {
                    if let Some(rows) = provider["records"].as_array_mut() {
                        incoming.append(rows);
                    }
                }
            }
        }
        let mut events: HashMap<String, Value> = HashMap::new();
        for row in incoming {
            let host = row["origin"].as_str();
            let Some(tool) = row["provider"].as_str() else {
                continue;
            };
            if !matches(&scope, host)
                || provider.is_some_and(|s| s != tool)
                || !data.settings().used(tool, host)
                || host.map_or(!data.settings().visible(tool), |h| {
                    !data.settings().has_host(h) || data.removed(h, tool)
                })
                || row["eventID"]
                    .as_str()
                    .is_none_or(|s| s.starts_with("cursor-dashboard:"))
            {
                continue;
            }
            if p["project"].as_str().is_some_and(|s| {
                row["project"].as_str().unwrap_or("") != s || !matches(&project_scope, host)
            }) || p["model"]
                .as_str()
                .is_some_and(|s| !s.eq_ignore_ascii_case(row["model"].as_str().unwrap_or("")))
            {
                continue;
            }
            let Some(t) = crate::transcript::stamp(&row["timestamp"]) else {
                continue;
            };
            if t.timestamp() < floor || t > now {
                continue;
            }
            let old = events.entry(merge::identity(&row)).or_default();
            if old.is_null() {
                *old = row;
                continue;
            }
            let (mut best, other) =
                if row["tokens"]["output"].as_u64() >= old["tokens"]["output"].as_u64() {
                    (row, old.take())
                } else {
                    (old.take(), row)
                };
            for field in ["parentConversationID", "parentTitle", "title"] {
                if best[field].is_null() {
                    best[field] = other[field].clone();
                }
            }
            *old = best;
        }
        let mut ranks = HashMap::new();
        for (key, rank) in events.values().filter_map(merge::priority) {
            let v = ranks.entry(key).or_insert(rank);
            *v = (*v).max(rank);
        }
        events.retain(|_, row| merge::priority(row).is_none_or(|(k, r)| ranks[&k] == r));
        let state = self.scopes.entry(channel).or_default();
        if state.key != opts
            || state
                .next
                .is_some_and(|t| t + Duration::from_secs(period * 2) < Instant::now())
        {
            *state = Observer {
                key: opts,
                ..Default::default()
            };
        }
        let result = state.sample(events, data.inventory(), now, period, p["session"].as_str());
        state.sample = result.clone();
        state.next = Some(Instant::now() + Duration::from_secs(period));
        Ok(result)
    }
}
impl Observer {
    fn sample(
        &mut self,
        events: HashMap<String, Value>,
        inventory: &[store::Inventory],
        now: DateTime<Utc>,
        period: u64,
        selected: Option<&str>,
    ) -> Value {
        let window = (period * 2).max(30);
        let ms = now.timestamp_millis();
        let floor = ms - window as i64 * 1000;
        self.seen.retain(|_, (_, seen)| ms - *seen < 300_000);
        self.deltas.retain(|(t, _, _)| *t > floor && *t <= ms);
        let mut quiet = Vec::new();
        for (id, row) in events {
            // An idle coordinator can still identify the parent of an active worker.
            let Some(count) = row["tokens"]["output"].as_u64() else {
                quiet.push(row);
                continue;
            };
            let stamp = crate::transcript::stamp(&row["timestamp"])
                .map(|t| t.timestamp_millis())
                .unwrap_or(0);
            let old = self.seen.get(&id).map(|p| p.0);
            let delta = count.saturating_sub(old.unwrap_or(0));
            self.seen.insert(id, (count.max(old.unwrap_or(0)), ms));
            let at = if old.is_some() { ms } else { stamp };
            if delta > 0 && at > floor {
                self.deltas.push_back((at, row, delta));
            } else {
                quiet.push(row);
            }
        }
        let (sessions, families, rate) =
            families::summarize(&self.deltas, &quiet, inventory, window, selected);
        json!({"sampledAt":store::wire_date(now,false,false),"windowSeconds":window,
               "tokensPerSecond":rate,"sessions":sessions,"families":families})
    }
}

fn display_title<'a>(text: &'a str, id: &str) -> Option<&'a str> {
    let value = text.trim();
    (!value.is_empty() && value != id && uuid::Uuid::try_parse(value).is_err()).then_some(value)
}

pub(crate) fn sample_for_ui(mut request: Value) -> Result<Value> {
    let now = crate::transcript::stamp(&request["now"]).ok_or("Invalid sample timestamp.")?;
    let period = request["period"]
        .as_u64()
        .filter(|n| (15..=60).contains(n))
        .ok_or("Invalid sampling interval.")?;
    let mut state: Observer = request["state"]
        .as_str()
        .map(serde_json::from_str)
        .transpose()?
        .unwrap_or_default();
    let inventory: Vec<store::Inventory> = serde_json::from_value(request["inventory"].take())?;
    let mut rows = HashMap::new();
    for row in request["records"]
        .as_array_mut()
        .ok_or("Invalid samples.")?
        .drain(..)
    {
        let count = row["tokens"]["output"].as_u64();
        if crate::transcript::stamp(&row["timestamp"]).is_none_or(|date| date > now) {
            continue;
        }
        let old = rows.entry(merge::identity(&row)).or_insert(Value::Null);
        if old.is_null() || count > old["tokens"]["output"].as_u64() {
            *old = row;
        }
    }
    let reading = state.sample(rows, &inventory, now, period, None);
    Ok(json!({"state":serde_json::to_string(&state)?,"reading":reading}))
}
pub fn cli(root: &Path, args: &[OsString], native: bool) -> Result<()> {
    let mut params = json!({});
    let mut flags = args.iter();
    let mut live = false;
    let mut follow = false;
    let mut json_out = false;
    while let Some(flag) = flags.next() {
        let argument = flag.to_str().ok_or("Invalid speed option.")?;
        let (flag, inline) = argument
            .split_once('=')
            .map_or((argument, None), |(k, v)| (k, Some(v)));
        match flag {
            "--live" if inline.is_none() => live = true,
            "--follow" if inline.is_none() => follow = true,
            "--json" if inline.is_none() => json_out = true,
            "--model" | "--session" | "--origin" | "--provider" => {
                params[&flag[2..]] = json!(
                    inline
                        .or_else(|| flags.next()?.to_str())
                        .ok_or("Missing speed filter.")?
                )
            }
            _ => return Err(
                "Use --live with --follow, --origin, --provider, --model, --session, or --json."
                    .into(),
            ),
        }
    }
    if !live {
        return Err("--follow requires --live.".into());
    }
    params["refreshRemote"] = json!(follow);
    let mut monitor = Monitor::default();
    let mut data = Data::default();
    loop {
        let sample = monitor.read(root, &mut data, &params)?;
        if json_out {
            if follow {
                use std::io::Write;
                let mut out = std::io::stdout().lock();
                serde_json::to_writer(&mut out, &sample)?;
                out.write_all(b"\n")?;
                out.flush()?;
            } else {
                crate::write_json(std::io::stdout().lock(), &sample)?;
            }
        } else {
            let zh = data.settings().chinese(native);
            if let Some(rows) = sample["families"].as_array().filter(|r| !r.is_empty()) {
                for row in rows {
                    let name = row["provider"].as_str().unwrap_or("");
                    let app = crate::providers::ALL
                        .iter()
                        .find(|(id, _)| *id == name)
                        .map(|v| v.1)
                        .unwrap_or(name);
                    let models = row["models"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(Value::as_str)
                        .collect::<Vec<_>>()
                        .join(", ");
                    let labels = [
                        Some(app),
                        (!models.is_empty()).then_some(models.as_str()),
                        row["title"].as_str(),
                        row["origin"].as_str(),
                    ]
                    .into_iter()
                    .flatten()
                    .collect::<Vec<_>>()
                    .join(" · ");
                    println!(
                        "{} · {:.2} {}",
                        labels,
                        row["tokensPerSecond"].as_f64().unwrap_or(0.),
                        if zh { "Token/秒" } else { "tokens/s" }
                    );
                }
            } else {
                println!(
                    "{}",
                    if zh {
                        "等待 CLI 报告输出…"
                    } else {
                        "Waiting for a CLI to report output…"
                    }
                );
            }
        }
        if !follow {
            break;
        }
        thread::sleep(Duration::from_secs(interval(data.config())));
    }
    Ok(())
}
