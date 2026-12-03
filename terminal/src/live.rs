//! Short rolling windows of observed output increments, isolated by device and conversation.
mod families;
mod inputs;
use crate::{Result, agent, desktop_rpc, merge, store};
use chrono::{DateTime, Utc};
pub(crate) use inputs::recent_records;
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, HashMap, VecDeque},
    ffi::OsString,
    path::Path,
    thread,
    time::{Duration, Instant},
};

struct Remote {
    rows: Vec<Value>,
    interval: Option<u64>,
    interval_hint: Option<u64>,
    legacy: bool,
    job: Option<thread::JoinHandle<std::result::Result<crate::ssh::LiveReading, String>>>,
    after: Instant,
}

struct Local {
    rows: Vec<Value>,
    path: Value,
    period: u64,
    after: Instant,
}

#[derive(Default)]
pub struct Monitor {
    inputs: inputs::Inputs,
    local: HashMap<String, Local>,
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

pub(crate) const INTERVALS: std::ops::RangeInclusive<u64> = 15..=600;
const LEGACY_INTERVAL: u64 = 15;

pub fn interval(config: &Value) -> u64 {
    config["liveSpeedSeconds"]
        .as_u64()
        .filter(|n| INTERVALS.contains(n))
        .unwrap_or_else(crate::performance::live_seconds)
}

pub(crate) fn window(period: u64) -> u64 {
    match period {
        ..=30 => 30,
        31..=60 => 60,
        61..=120 => 120,
        121..=240 => 240,
        _ => 600,
    }
}

struct Periods {
    local: u64,
    remote: BTreeMap<String, u64>,
    includes_local: bool,
}

impl Periods {
    fn for_host(&self, host: Option<&str>) -> u64 {
        host.and_then(|host| self.remote.get(host))
            .copied()
            .unwrap_or(self.local)
    }

    fn host_periods(&self) -> impl Iterator<Item = (&str, u64)> {
        self.includes_local
            .then_some(("", self.local))
            .into_iter()
            .chain(
                self.remote
                    .iter()
                    .map(|(host, &period)| (host.as_str(), period)),
            )
    }

    fn windows_by_host(&self) -> BTreeMap<String, u64> {
        self.host_periods()
            .map(|(host, period)| {
                let name = if host.is_empty() {
                    "local".into()
                } else {
                    format!("remote:{host}")
                };
                (name, window(period))
            })
            .collect()
    }

    fn fastest(&self) -> u64 {
        self.host_periods()
            .map(|(_, p)| p)
            .min()
            .unwrap_or(self.local)
    }

    fn window_seconds(&self) -> u64 {
        let first = self
            .host_periods()
            .next()
            .map(|(_, p)| p)
            .unwrap_or(self.local);
        window(first)
    }
}
fn matches(scope: &str, host: Option<&str>) -> bool {
    match (scope, host) {
        ("all", _) | ("local", None) => true,
        (scope, Some(h)) => scope.strip_prefix("remote:") == Some(h),
        _ => false,
    }
}

impl Monitor {
    fn poll_remotes(&mut self, scope: &str, allow: bool, now: Instant) -> bool {
        let hosts = self.inputs.settings.hosts().collect::<Vec<_>>();
        self.remotes
            .retain(|host, _| hosts.contains(&host.as_str()));
        let mut result_changed = false;
        for (host, entry) in &mut self.remotes {
            if entry.job.as_ref().is_none_or(|job| !job.is_finished()) {
                continue;
            }
            let Some(job) = entry.job.take() else {
                continue;
            };
            result_changed |= matches(scope, Some(host));
            match job.join().ok().and_then(std::result::Result::ok) {
                Some(reading) => {
                    entry.legacy = reading.interval_seconds.is_none();
                    entry.interval = reading.interval_seconds;
                    entry.rows = reading.records;
                    entry.rows.retain(Value::is_object);
                    for row in &mut entry.rows {
                        row["origin"] = json!(host);
                    }
                    let period = entry
                        .interval
                        .or(entry.interval_hint)
                        .unwrap_or(LEGACY_INTERVAL);
                    entry.after += Duration::from_secs(period);
                }
                None => {
                    entry.rows.clear();
                    let period = entry.interval.or(entry.interval_hint).unwrap_or(30);
                    entry.after = now + Duration::from_secs(period.max(30));
                }
            }
        }

        if allow {
            let running = self.remotes.values().filter(|r| r.job.is_some()).count();
            let capacity = crate::performance::ssh_poll_workers().saturating_sub(running);
            let mut due = Vec::new();
            for host in hosts.into_iter().filter(|host| matches(scope, Some(host))) {
                let hint = self.inputs.host(host).and_then(inputs::Host::interval);
                let entry = self.remotes.entry(host.into()).or_insert_with(|| Remote {
                    rows: Vec::new(),
                    interval: None,
                    interval_hint: hint,
                    legacy: false,
                    job: None,
                    after: now,
                });
                if entry.job.is_none() && entry.interval_hint != hint {
                    entry.interval = None;
                    entry.interval_hint = hint;
                    entry.after = now;
                    result_changed = true;
                }
                if entry.job.is_none() && now >= entry.after {
                    due.push((entry.after, host));
                }
            }
            // Keep older pending checks ahead of devices that have just come due again.
            due.sort_unstable();
            for (_, host) in due.into_iter().take(capacity) {
                let entry = self.remotes.get_mut(host).expect("host was just added");
                let name = host.to_owned();
                let legacy = entry.legacy;
                entry.after = now;
                entry.job = Some(thread::spawn(move || crate::ssh::live(&name, legacy)));
            }
        }

        result_changed
    }

    fn poll_local(
        &mut self,
        root: &Path,
        provider: Option<&str>,
        period: u64,
        since: i64,
        now: Instant,
    ) -> Result<Vec<Value>> {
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
        .filter(|tool| self.inputs.settings.visible(tool) && self.inputs.settings.used(tool, None))
        .collect();
        self.local.retain(|id, local| {
            tools.contains(&id.as_str())
                && local.after + Duration::from_secs(window(local.period)) > now
        });
        let requested = tools
            .into_iter()
            .filter(|tool| provider.is_none_or(|p| p == *tool))
            .collect::<Vec<_>>();
        let mut due = Vec::new();
        let config = &self.inputs.config;
        for &tool in &requested {
            let path = &config["sourceOptions"][tool]["path"];
            if self.local.get(tool).is_none_or(|local| {
                local.after <= now || local.period != period || local.path != *path
            }) {
                due.push(json!({"id": tool, "path": path}));
            }
        }
        if !due.is_empty() {
            let scans = agent::scan_readings(&json!({
                "home": store::home()?, "dataDirectory": root, "environment": agent::process_environment(),
                "includeManaged": true, "sources": due, "recentSince": since,
            }))?;
            for (id, scan) in scans {
                let rows = scan
                    .records
                    .into_iter()
                    .map(serde_json::to_value)
                    .collect::<std::result::Result<_, _>>()?;
                let path = config["sourceOptions"][&id]["path"].clone();
                self.local.insert(
                    id,
                    Local {
                        rows,
                        path,
                        period,
                        after: now + Duration::from_secs(period),
                    },
                );
            }
        }
        Ok(requested
            .into_iter()
            .filter_map(|tool| self.local.get(tool))
            .flat_map(|local| local.rows.iter().cloned())
            .collect())
    }

    pub fn read(&mut self, root: &Path, p: &Value) -> Result<Value> {
        let now = Utc::now();
        let clock = Instant::now();
        self.inputs.update(root, now.timestamp() - 600)?;
        let scope = match p.get("origin") {
            Some(origin) => desktop_rpc::origin(origin)?,
            None => "all",
        };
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
        let remote_changed = self.poll_remotes(scope, remote, clock);
        let config = &self.inputs.config;
        let period = interval(config);
        let periods = Periods {
            local: period,
            remote: self
                .inputs
                .settings
                .hosts()
                .filter(|host| matches(scope, Some(host)))
                .map(|host| {
                    let configured = self.inputs.host(host).and_then(inputs::Host::interval);
                    let interval = self
                        .remotes
                        .get(host)
                        .and_then(|entry| entry.interval)
                        .or(configured)
                        .unwrap_or(LEGACY_INTERVAL);
                    (host.to_owned(), interval)
                })
                .collect(),
            includes_local: matches(scope, None),
        };
        let opts = json!([
            scope,
            provider,
            p["model"],
            p["session"],
            p["project"],
            project_scope,
            period,
            periods.remote,
            config["hostCLISwitches"],
            config["sourceOptions"],
            remote
        ]);
        if !remote_changed
            && let Some(previous) = self
                .scopes
                .values()
                .find(|o| o.key == opts && o.next.is_some_and(|t| t > clock))
        {
            return Ok(previous.sample.clone());
        }

        let mut incoming = if periods.includes_local {
            self.poll_local(
                root,
                provider,
                period,
                now.timestamp() - window(period).max(180) as i64,
                clock,
            )?
        } else {
            Vec::new()
        };
        if remote {
            incoming.extend(
                periods
                    .remote
                    .keys()
                    .filter_map(|host| self.remotes.get(host))
                    .flat_map(|entry| entry.rows.iter().cloned()),
            );
        }
        for record in self.inputs.recent() {
            if matches(scope, record.location.origin.as_deref()) {
                let mut row = serde_json::to_value(record)?;
                row["timestamp"] = json!(record.stamp);
                incoming.push(row);
            }
        }
        let mut events: HashMap<String, Value> = HashMap::new();
        for row in incoming {
            let host = row["origin"].as_str();
            let Some(tool) = row["provider"].as_str() else {
                continue;
            };
            if !matches(scope, host)
                || provider.is_some_and(|s| s != tool)
                || !self.inputs.settings.used(tool, host)
                || host.map_or(!self.inputs.settings.visible(tool), |h| {
                    !self.inputs.settings.has_host(h)
                        || self.inputs.host(h).is_some_and(|host| host.removed(tool))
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
            let period = periods.for_host(host);
            if t.timestamp() < now.timestamp() - window(period).max(180) as i64 || t > now {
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
                .is_some_and(|t| t + Duration::from_secs(window(periods.fastest()).max(30)) < clock)
        {
            *state = Observer {
                key: opts,
                ..Default::default()
            };
        }
        let result = state.sample(
            events,
            self.inputs
                .observations
                .inventory
                .as_deref()
                .unwrap_or_default(),
            now,
            &periods,
            p["session"].as_str(),
        );
        state.sample = result.clone();
        state.next = Some(clock + Duration::from_secs(periods.fastest()));
        Ok(result)
    }
}
impl Observer {
    fn sample(
        &mut self,
        events: HashMap<String, Value>,
        inventory: &[store::Inventory],
        now: DateTime<Utc>,
        periods: &Periods,
        selected: Option<&str>,
    ) -> Value {
        let ms = now.timestamp_millis();
        let lookback = periods
            .host_periods()
            .map(|(_, period)| window(period) + period)
            .max()
            .unwrap_or(periods.local);
        let floor = |row: &Value| {
            let period = periods.for_host(row["origin"].as_str());
            ms - window(period) as i64 * 1000
        };
        self.seen
            .retain(|_, (_, seen)| ms.saturating_sub(*seen) < lookback.max(300) as i64 * 1000);
        self.deltas
            .retain(|(t, row, _)| *t > floor(row) && *t <= ms);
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
            if delta > 0 && at > floor(&row) {
                self.deltas.push_back((at, row, delta));
            } else {
                quiet.push(row);
            }
        }
        let (sessions, families, rate) =
            families::summarize(&self.deltas, &quiet, inventory, periods, selected);
        json!({"sampledAt":store::wire_date(now,false,false),"windowSeconds":periods.window_seconds(),
               "windowsByHost":periods.windows_by_host(),"intervalSeconds":periods.fastest(),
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
        .filter(|n| INTERVALS.contains(n))
        .ok_or("Invalid sampling interval.")?;
    let periods = Periods {
        local: period,
        remote: request["originIntervals"]
            .as_object()
            .into_iter()
            .flatten()
            .filter_map(|(host, value)| {
                value
                    .as_u64()
                    .filter(|n| INTERVALS.contains(n))
                    .map(|n| (host.clone(), n))
            })
            .collect(),
        includes_local: request["includesLocal"].as_bool().unwrap_or(true),
    };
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
    let reading = state.sample(rows, &inventory, now, &periods, None);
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
    loop {
        let sample = monitor.read(root, &params)?;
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
            let zh = monitor.inputs.settings.chinese(native);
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
        thread::sleep(Duration::from_secs(
            sample["intervalSeconds"]
                .as_u64()
                .unwrap_or(LEGACY_INTERVAL),
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeDelta;

    #[test]
    fn averaging_windows_follow_sampling_interval_boundaries() {
        let cases = [
            (15, 30),
            (30, 30),
            (31, 60),
            (60, 60),
            (61, 120),
            (120, 120),
            (121, 240),
            (240, 240),
            (241, 600),
            (600, 600),
        ];
        for (interval, expected) in cases {
            assert_eq!(window(interval), expected);
        }
    }

    #[test]
    fn averages_normalize_each_host_and_do_not_repeat_an_observation() {
        let now = DateTime::from_timestamp(1_800_000_000, 0).unwrap();
        let row = |id, host: Option<&str>, age, count| {
            let date = now - TimeDelta::seconds(age);
            json!({"provider": "codex", "conversationID": id, "origin": host,
                   "eventID": id, "timestamp": date, "tokens": {"output": count}})
        };
        let mut request = json!({
            "now": now,
            "period": 15,
            "originIntervals": {"server": 300},
            "inventory": [],
            "records": [
                row("local-recent", None, 25, 60),
                row("local-old", None, 31, 400),
                row("remote-recent", Some("server"), 420, 600),
                row("remote-old", Some("server"), 601, 900)
            ]
        });
        let result = sample_for_ui(request.clone()).unwrap();
        let reading = &result["reading"];
        assert_eq!(reading["windowSeconds"], 30);
        assert_eq!(
            reading["windowsByHost"],
            json!({"local": 30,"remote:server": 600})
        );
        assert_eq!(reading["tokensPerSecond"], 3.0);
        assert_eq!(reading["sessions"].as_array().unwrap().len(), 2);
        assert_eq!(reading["sessions"][1]["windowSeconds"], 600);

        request["state"] = result["state"].clone();
        request["now"] = json!(now + TimeDelta::seconds(15));
        let later = sample_for_ui(request).unwrap();
        assert_eq!(later["reading"]["tokensPerSecond"], 1.0);
    }
}
