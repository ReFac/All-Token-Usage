//! Schedule and persist observations for the CLI, desktop worker, and SSH metadata receiver.
mod account;
mod native;
pub(crate) mod output;
pub(crate) use native::serve;

use crate::{
    agent,
    desktop_rpc::{PROVIDER_QUOTA, hosts, quotas},
    merge, performance, providers, state, store,
};
use serde_json::{Value, json};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::Path;
use std::time::{Duration, Instant, SystemTime};

type Result<T> = std::result::Result<T, String>;

#[derive(Default)]
pub(crate) struct Scheduler {
    checked: HashMap<(String, String, &'static str), Instant>,
    quota_profiles: HashMap<String, (Option<String>, Option<SystemTime>)>,
    stamps: HashMap<String, SystemTime>,
    metadata: HashMap<String, Instant>,
    price_attempt: Option<Instant>,
    installation: Option<Instant>,
}

#[derive(Default)]
struct Readings {
    sources: state::Object,
    installation: BTreeMap<String, bool>,
    accounts: state::Object,
    remote: state::Object,
    inventories: BTreeMap<Option<String>, Vec<Value>>,
    records: merge::UsageUpdates,
    codex: Option<agent::codex_cursor::Cursor>,
    remote_codex: state::Object,
    codex_lock: Option<std::fs::File>,
    cursor_credential: Option<String>,
}

enum Meter<'a> {
    Usage,
    Quota {
        profile: &'a Value,
        plans_changed: Option<SystemTime>,
    },
}
struct LocalInputs<'a> {
    root: &'a Path,
    home: &'a Path,
    env: &'a Value,
    config: &'a Value,
    registry: &'a Value,
}
struct RemotePlan<'a> {
    settings: &'a store::Settings,
    observations: &'a Value,
    ids: &'a [&'a str],
    provider: Option<&'a str>,
    mode: &'a str,
    origin: &'a str,
    force: bool,
}

fn remote_quota_interval(cached: &Value) -> f64 {
    cached["polling"]
        .as_object()
        .into_iter()
        .flatten()
        .filter(|(id, _)| PROVIDER_QUOTA.contains(&id.as_str()))
        .filter_map(|(_, r)| r["quotaSeconds"].as_f64().filter(|s| *s >= 15.))
        .fold(hosts::default_poll_seconds(cached) as f64, f64::min)
}

impl Scheduler {
    fn due(
        &mut self,
        root: &Path,
        host: &str,
        id: &str,
        meter: Meter<'_>,
        seconds: Option<f64>,
        force: bool,
    ) -> bool {
        let mut changed = false;
        let task = match meter {
            Meter::Usage => "usage",
            Meter::Quota { .. } => "quota",
        };
        if let Meter::Quota {
            profile,
            plans_changed,
        } = meter
            && host == "local"
        {
            let selection = (
                profile.as_str().map(str::to_owned),
                (id == "cursor").then_some(plans_changed).flatten(),
            );
            changed = self
                .quota_profiles
                .insert(id.into(), selection.clone())
                .as_ref()
                != Some(&selection);
        } else if task == "usage"
            && host == "local"
            && seconds.is_some()
            && let Ok(stamp) =
                std::fs::metadata(root.join("HookNotifications").join(format!("{id}.stamp")))
                    .and_then(|f| f.modified())
        {
            changed = self.stamps.insert(id.into(), stamp) != Some(stamp);
        }
        let key = (host.to_owned(), id.to_owned(), task);
        if force
            || seconds.is_some_and(|s| {
                changed
                    || self
                        .checked
                        .get(&key)
                        .is_none_or(|t| t.elapsed().as_secs_f64() >= s)
            })
        {
            self.checked.insert(key, Instant::now());
            true
        } else {
            false
        }
    }

    pub fn tick(&mut self, root: &Path, params: &Value, native: bool) -> Result<Value> {
        self.tick_with(root, params, native, &mut |_| Ok(Value::Null))
    }

    fn tick_with(
        &mut self,
        root: &Path,
        params: &Value,
        native: bool,
        start: &mut dyn FnMut(&[&str]) -> Result<Value>,
    ) -> Result<Value> {
        let mut started = false;
        let mut begin = |accounts: &[&str]| {
            if started {
                return Ok(Value::Null);
            }
            started = true;
            start(accounts)
        };
        let provider = params["provider"].as_str();
        if !params["provider"].is_null()
            && !providers::ALL.iter().any(|(id, _)| Some(*id) == provider)
        {
            return Err("Invalid provider.".into());
        }
        let mode = params
            .get("kind")
            .map(|v| v.as_str().ok_or("Invalid refresh kind."))
            .transpose()?
            .unwrap_or("all");
        if !matches!(mode, "all" | "usage" | "quota") {
            return Err("Invalid refresh kind.".into());
        }
        let force = params
            .get("force")
            .map(|v| v.as_bool().ok_or("Invalid manual refresh."))
            .transpose()?
            .unwrap_or(true);
        let origin = params
            .get("origin")
            .map(crate::desktop_rpc::origin)
            .transpose()?
            .unwrap_or("all");
        let config = state::settings(root).map_err(|e| e.to_string())?;
        let settings: store::Settings =
            serde_json::from_value(config.clone()).map_err(|e| e.to_string())?;
        let old: Value = store::read(root, "observations.json").map_err(|e| e.to_string())?;
        let registry = crate::profiles::registry(root).map_err(|e| e.to_string())?;
        let plans_changed = std::fs::metadata(root.join("Credentials/plans.json"))
            .and_then(|m| m.modified())
            .ok();
        let ids = settings
            .provider_order()
            .filter(|id| {
                provider.is_none_or(|p| p == *id) && providers::ALL.iter().any(|(p, _)| p == id)
            })
            .collect::<Vec<_>>();
        let mut readings = Readings::default();
        let local = matches!(origin, "local" | "all");
        if local {
            let home = store::home().map_err(|e| e.to_string())?;
            let env = agent::process_environment();
            let mut usage = vec![];
            let mut accounts = vec![];
            for &id in ids.iter().filter(|id| settings.visible(id)) {
                if mode != "quota"
                    && id != "minimax"
                    && settings.used(id, None)
                    && self.due(
                        root,
                        "local",
                        id,
                        Meter::Usage,
                        quotas::polling_seconds(&config, id, "usageSeconds").map(|s| s as f64),
                        force,
                    )
                {
                    usage.push(
                        json!({"id":id,"path":config["sourceOptions"][id]["path"],"read":true}),
                    );
                }
                if mode != "usage"
                    && PROVIDER_QUOTA.contains(&id)
                    && self.due(
                        root,
                        "local",
                        id,
                        Meter::Quota {
                            profile: &registry["active"][id],
                            plans_changed,
                        },
                        quotas::polling_seconds(&config, id, "quotaSeconds").map(|s| s as f64),
                        force,
                    )
                {
                    accounts.push(id);
                }
            }
            if native
                && mode != "quota"
                && provider.is_none()
                && self
                    .installation
                    .is_none_or(|t| t.elapsed() >= Duration::from_secs(performance::poll_seconds()))
            {
                self.installation = Some(Instant::now());
                let unscanned: Vec<_> = ids.iter().copied().filter(|id| settings.visible(id) && !crate::agent::is_primary(id) && *id != "minimax" && !usage.iter().any(|r|r["id"]==*id)).map(|id|json!({"id":id,"installedOnly":true,"read":false,"path":config["sourceOptions"][id]["path"]})).collect();
                if !unscanned.is_empty() {
                    let found = agent::scan(
                        &json!({"home":home,"environment":env,"dataDirectory":root,"sources":unscanned}),
                    )?;
                    for (id, row) in found.as_object().into_iter().flatten() {
                        if let Some(detected) = row["detected"].as_bool()
                            && old["sources"][id]["detected"].as_bool().unwrap_or(false) != detected
                        {
                            readings.installation.insert(id.clone(), detected);
                        }
                    }
                }
            }
            let credentials = if !accounts.is_empty() || !usage.is_empty() {
                begin(&accounts)?
            } else {
                Value::Null
            };
            let cursor_native = credentials.get("cursor").and_then(|value| {
                (value["profile"] == registry["active"]["cursor"]).then(|| {
                    crate::desktop_rpc::CursorSession::from_native(
                        value["cookie"].as_str(),
                        value["message"].as_str(),
                    )
                })
            });
            if !usage.is_empty() {
                if usage.iter().any(|source| source["id"] == "codex") {
                    readings.lock_codex(root)?;
                    let interval = quotas::polling_seconds(&config, "codex", "usageSeconds")
                        .unwrap_or_else(performance::poll_seconds);
                    readings.codex = Some(agent::codex_cursor::Cursor::open(
                        root, "local", force, interval,
                    ));
                }
                let batch = agent::scan_readings_with_cursor(
                    &json!({"home":home,"dataDirectory":root,"environment":env,"native":native,"includeManaged":std::env::var_os("TOKEN_USAGE_SKIP_MANAGED").is_none(),"sources":usage}),
                    readings.codex.as_mut(),
                )?;
                readings.local(batch, &old["sources"])?;
            }
            let cursor_usage = usage.iter().any(|s| s["id"] == "cursor");
            if cursor_usage {
                let info = agent::inventory(&home, &env, root);
                if let Some(rows) = info["inventory"].as_array() {
                    readings.inventories.insert(None, rows.clone());
                    if let Some(source) = readings.sources.get_mut("cursor") {
                        for key in ["files", "failures"] {
                            source[key] = json!(
                                source[key].as_u64().unwrap_or(0) + info[key].as_u64().unwrap_or(0)
                            );
                        }
                    }
                }
            }
            account::collect(
                &mut readings,
                LocalInputs {
                    root,
                    home: &home,
                    env: &env,
                    config: &config,
                    registry: &registry,
                },
                &accounts,
                cursor_native.as_ref(),
                &credentials,
            )?;
            if cursor_usage && !native || accounts.contains(&"cursor") {
                let inventory = readings
                    .inventories
                    .get(&None)
                    .map(Vec::as_slice)
                    .unwrap_or_else(|| quotas::array(&old["inventory"]));
                let ids = inventory
                    .iter()
                    .filter(|r| {
                        r["provider"] == "cursor" && r["source"] == "ide" && r["origin"].is_null()
                    })
                    .filter_map(|r| r["conversationID"].as_str().map(str::to_owned))
                    .collect();
                let events = if let Some(session) = cursor_native.as_ref() {
                    crate::cursor_billing::refresh_with_session(root, &ids, session)?
                } else {
                    crate::cursor_billing::refresh(root, &ids)?
                };
                readings.records.extend(events)?;
            }
        }
        if origin != "local" {
            self.remote(
                root,
                RemotePlan {
                    settings: &settings,
                    observations: &old,
                    ids: &ids,
                    provider,
                    mode,
                    origin,
                    force,
                },
                &mut readings,
                &mut begin,
            )?;
        }
        readings.commit(root, native, &registry)?;
        if local
            && params
                .get("pricing")
                .and_then(Value::as_bool)
                .unwrap_or(!force)
            && mode == "all"
            && provider.is_none()
            && config["refreshPricesAutomatically"] == true
            && self.price_attempt.is_none_or(|t| {
                t.elapsed() >= Duration::from_secs(96 * performance::poll_seconds())
            })
        {
            self.price_attempt = Some(Instant::now());
            let prices: Value = store::read(root, "prices.json").map_err(|e| e.to_string())?;
            if quotas::now() - prices["lastAttemptAt"].as_f64().unwrap_or(0.)
                >= (96 * performance::poll_seconds()) as f64
            {
                begin(&[])?;
                crate::price_catalog::catalog(root, true).map_err(|e| e.to_string())?;
            }
        }
        store::read(root, "observations.json").map_err(|e| e.to_string())
    }

    fn remote(
        &mut self,
        root: &Path,
        plan: RemotePlan<'_>,
        readings: &mut Readings,
        begin: &mut dyn FnMut(&[&str]) -> Result<Value>,
    ) -> Result<()> {
        let RemotePlan {
            settings,
            observations: old,
            ids,
            provider,
            mode,
            origin,
            force,
        } = plan;
        let mut jobs = vec![];
        for host in settings.hosts() {
            let key = format!("remote:{host}");
            if origin != "all" && origin != key {
                continue;
            }
            let cached = &old["hostSettings"][host];
            let mut names = vec![];
            let mut metadata_flags = None;
            if mode != "quota" {
                for &id in ids {
                    if id == "minimax"
                        || !settings.used(id, Some(host))
                        || cached["sources"][id]["preference"]["mode"] == "removed"
                    {
                        continue;
                    }
                    let seconds = hosts::poll_seconds(cached, id, "usageSeconds").map(|s| s as f64);
                    if self.due(root, &key, id, Meter::Usage, seconds, force) {
                        names.push(id.to_owned());
                    }
                }
            }
            if mode != "usage" {
                let interval = remote_quota_interval(cached);
                if force
                    || self
                        .metadata
                        .get(host)
                        .is_none_or(|t| t.elapsed().as_secs_f64() >= interval)
                {
                    self.metadata.insert(host.into(), Instant::now());
                    let mut flags = vec!["--refresh".into()];
                    if force {
                        flags.extend(["--force-quota".into(), provider.unwrap_or("all").into()]);
                    }
                    metadata_flags = Some(flags);
                }
            }
            if !names.is_empty() || metadata_flags.is_some() {
                jobs.push((host, names, metadata_flags));
            }
        }
        if !jobs.is_empty() {
            begin(&[])?;
        }
        let mut codex_checkpoints = if jobs.iter().any(|(_, names, _)| has_codex(names)) {
            readings.lock_codex(root)?;
            remote_codex_checkpoints(root)
        } else {
            state::Object::new()
        };
        let jobs: Vec<_> = jobs
            .into_iter()
            .map(|(host, names, flags)| {
                let checkpoint = has_codex(&names)
                    .then(|| json!({"checkpoint": codex_checkpoints.remove(host), "force": force}));
                (host, names, flags, checkpoint)
            })
            .collect();
        let mut metadata = BTreeMap::new();
        for batch in jobs.chunks(performance::ssh_poll_workers()) {
            let fetched = std::thread::scope(|scope| {
                let workers: Vec<_> = batch
                    .iter()
                    .map(|(host, names, flags, checkpoint)| {
                        scope.spawn(|| {
                            (
                                *host,
                                crate::ssh::refresh_host(
                                    host,
                                    names,
                                    flags.as_deref(),
                                    checkpoint.as_ref(),
                                ),
                            )
                        })
                    })
                    .collect();
                workers
                    .into_iter()
                    .map(|worker| {
                        worker
                            .join()
                            .map_err(|_| "Remote scan interrupted.".to_owned())
                    })
                    .collect::<Result<Vec<_>>>()
            })?;
            for (host, result) in fetched {
                if let Some(rows) = result.scan {
                    let status = match rows {
                        Ok(rows) => readings.host(host, rows)?,
                        Err(message) => message,
                    };
                    readings.remote.insert(host.into(), json!(status));
                }
                if let Some(row) = result.metadata {
                    metadata.insert(host.to_owned(), row.and_then(|v| hosts::clean(&v)));
                }
            }
        }
        if !metadata.is_empty() {
            hosts::save(root, &metadata)?;
        }
        Ok(())
    }
}

impl Readings {
    fn lock_codex(&mut self, root: &Path) -> Result<()> {
        if self.codex_lock.is_none() {
            self.codex_lock =
                Some(state::lock(root, ".codex-scan.lock").map_err(|e| e.to_string())?);
        }
        Ok(())
    }

    fn local(
        &mut self,
        batch: BTreeMap<String, agent::SourceReading>,
        previous: &Value,
    ) -> Result<()> {
        for (id, scan) in batch {
            let count = scan
                .records
                .iter()
                .map(|row| (row.provider, &row.thread, &row.event))
                .collect::<HashSet<_>>()
                .len();
            for record in scan.records {
                self.records
                    .push(serde_json::to_value(record).map_err(|error| error.to_string())?)?;
            }
            let events = if id == "codex" && self.codex.is_some() {
                (count as u64).max(previous[&id]["events"].as_u64().unwrap_or_default())
            } else {
                count as u64
            };
            let mut status = json!({"provider": id, "files": scan.files, "events": events, "failures": scan.failures, "detected": scan.detected});
            if let Some(note) = scan.note.flatten() {
                status["note"] = json!(note);
            }
            self.sources.insert(id, status);
        }
        Ok(())
    }
    fn host(&mut self, host: &str, scan: crate::ssh::Collected) -> Result<String> {
        let mut status = None;
        let Value::Array(batch) = scan.rows else {
            return Err("Invalid remote scan result.".into());
        };
        for mut row in batch {
            if let Some(Value::Array(events)) = row.get_mut("records").map(Value::take) {
                self.records.extend(events)?;
            }
            if let Some(Value::Array(entries)) = row.get_mut("inventory").map(Value::take) {
                self.inventories.insert(Some(host.into()), entries);
            }
            if status.is_none() {
                status = row["error"].as_str().map(str::to_owned);
            }
        }
        if scan.codex_checkpoint.is_object() {
            self.remote_codex.insert(host.into(), scan.codex_checkpoint);
        }
        Ok(status.unwrap_or_else(|| "Connected".into()))
    }
    fn commit(self, root: &Path, native: bool, registry: &Value) -> Result<()> {
        let new_history = !agent::codex_cursor::has_history(root);
        self.records.commit(root, native)?;
        if let Some(cursor) = self.codex {
            cursor.commit(root)?;
        }
        if !self.remote_codex.is_empty()
            || new_history && root.join(crate::ssh::CODEX_CHECKPOINTS).is_file()
        {
            state::update_cache(
                root,
                crate::ssh::CODEX_CHECKPOINTS,
                |saved: &mut state::Object| {
                    if new_history {
                        saved.clear();
                    }
                    saved.extend(self.remote_codex);
                    Ok(true)
                },
            )?;
        }
        drop(self.codex_lock);
        if self.sources.is_empty()
            && self.accounts.is_empty()
            && self.installation.is_empty()
            && self.remote.is_empty()
            && self.inventories.is_empty()
        {
            return Ok(());
        }
        let scanned = !self.sources.is_empty() || !self.remote.is_empty();
        state::update(root, "observations.json", Default::default(), |fields| {
            let active = crate::profiles::registry(root).map_err(|e| e.to_string())?;
            let mut state = Value::Object(std::mem::take(fields));
            for key in ["sources", "accounts", "remoteStatus", "accountSelection"] {
                if state[key].is_null() {
                    state[key] = json!({});
                }
                if !state[key].is_object() {
                    return Err("Invalid observation cache.".into());
                }
            }
            for (id, detected) in self.installation {
                if state["sources"][&id].is_null() {
                    state["sources"][&id] =
                        json!({"provider":id,"files":0,"events":0,"failures":0});
                }
                state["sources"][&id]["detected"] = json!(detected);
            }
            state["sources"]
                .as_object_mut()
                .unwrap()
                .extend(self.sources);
            state["remoteStatus"]
                .as_object_mut()
                .unwrap()
                .extend(self.remote);
            for (id, reading) in self.accounts {
                let selected = &registry["active"][&id];
                if active["active"][&id] != *selected {
                    continue;
                }
                let previous = &state["accounts"][&id];
                let matching = state["accountSelection"][&id] == *selected;
                if matching
                    && previous["checkedAt"].as_f64().unwrap_or(0.)
                        > reading["checkedAt"].as_f64().unwrap_or(0.)
                {
                    continue;
                }
                let mut reading = reading;
                let same_cursor = id != "cursor"
                    || self.cursor_credential.as_deref().is_some_and(|s| {
                        s == state["cursorQuotaCredential"].as_str().unwrap_or("")
                    });
                if matching
                    && same_cursor
                    && !quotas::array(&previous["windows"]).is_empty()
                    && quotas::array(&reading["windows"]).is_empty()
                    && matches!(
                        reading["message"].as_str(),
                        Some(
                            "Allow Cursor sign-in access to load account quota."
                                | "The provider did not return account quota. Check your sign-in or API key."
                        )
                    )
                {
                    reading["windows"] = previous["windows"].clone();
                    reading["checkedAt"] = previous["checkedAt"].clone();
                    if reading["planName"].is_null() {
                        reading["planName"] = previous["planName"].clone();
                    }
                }
                state["accounts"][&id] = reading;
                if selected.is_null() {
                    state["accountSelection"]
                        .as_object_mut()
                        .unwrap()
                        .remove(&id);
                } else {
                    state["accountSelection"][&id] = selected.clone();
                }
                if id == "cursor" {
                    state["cursorQuotaCredential"] = json!(self.cursor_credential);
                }
            }
            if !self.inventories.is_empty() {
                let mut rows = state["inventory"]
                    .as_array_mut()
                    .map(std::mem::take)
                    .unwrap_or_default();
                rows.retain(|r| {
                    r["provider"] != "cursor"
                        || r["source"] != "ide"
                        || !self
                            .inventories
                            .contains_key(&r["origin"].as_str().map(str::to_owned))
                });
                for mut r in self.inventories.into_values().flatten() {
                    if !r["timestamp"].is_null() {
                        r["timestamp"] = quotas::reference(&r["timestamp"]);
                    }
                    rows.push(r);
                }
                state["inventory"] = json!(rows);
            }
            if scanned {
                state["scannedAt"] =
                    json!(quotas::now().max(state["scannedAt"].as_f64().unwrap_or(0.)));
            }
            *fields = state.as_object_mut().map(std::mem::take).unwrap();
            Ok(true)
        })?;
        Ok(())
    }
}

pub(crate) fn refresh_local_quotas(
    root: &Path,
    metadata: &Value,
    force_quota: Option<&str>,
) -> Result<bool> {
    if force_quota.is_some_and(|s| s != "all" && !PROVIDER_QUOTA.contains(&s)) {
        return Err("Invalid forced quota provider.".into());
    }
    let registry = crate::profiles::registry(root).map_err(|e| e.to_string())?;
    let previous: Value = store::read(root, "observations.json").map_err(|e| e.to_string())?;
    let mut scheduler = Scheduler::default();
    let mut refreshed = false;
    for &id in PROVIDER_QUOTA {
        let known = metadata["sources"][id]["detected"] == true
            || quotas::array(&metadata["accounts"])
                .iter()
                .any(|r| r["provider"] == id);
        if !known || force_quota.is_some_and(|s| s != "all" && s != id) {
            continue;
        }
        let interval = metadata["polling"][id]["quotaSeconds"].as_f64();
        let previous_at = previous["accounts"][id]["checkedAt"].as_f64();
        if force_quota.is_some()
            || interval.is_some_and(|s| {
                previous_at.is_none_or(|at| quotas::now() - at >= s)
                    || registry["active"][id] != previous["accountSelection"][id]
            })
        {
            scheduler.tick(root,&json!({"provider":id,"kind":"quota","origin":"local","force":true,"pricing":false}),false)?;
            refreshed = true;
        }
    }
    Ok(refreshed)
}

pub(crate) fn scan_remote_once(root: &Path, host: &str, names: &[String]) -> Result<Value> {
    let mut readings = Readings::default();
    let checkpoint = if has_codex(names) {
        readings.lock_codex(root)?;
        Some(json!({"checkpoint": remote_codex_checkpoints(root).remove(host), "force": true}))
    } else {
        None
    };
    let status = match crate::ssh::scan_host(host, names, checkpoint.as_ref()) {
        Ok(rows) => readings.host(host, rows)?,
        Err(message) => message,
    };
    let count = readings.records.len();
    readings.remote.insert(host.into(), json!(status));
    let registry = crate::profiles::registry(root).map_err(|e| e.to_string())?;
    readings.commit(root, false, &registry)?;
    Ok(json!({"destination":host, "status":status, "count":count}))
}

fn has_codex(names: &[String]) -> bool {
    names.iter().any(|name| name == "codex")
}

fn remote_codex_checkpoints(root: &Path) -> state::Object {
    if agent::codex_cursor::has_history(root) {
        store::read(root, crate::ssh::CODEX_CHECKPOINTS).unwrap_or_default()
    } else {
        state::Object::new()
    }
}
