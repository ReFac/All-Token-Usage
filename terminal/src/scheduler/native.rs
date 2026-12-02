//! A private line protocol lets the macOS UI provide Keychain grants only when a quota probe is due.
use super::{Result, Scheduler};
use crate::{desktop_rpc::quotas, source_hooks, state};
use serde_json::{Value, json};
use std::io::{self, BufRead, Write};
use std::path::Path;
use std::time::UNIX_EPOCH;

fn read(input: &mut impl BufRead) -> Result<Option<Value>> {
    use std::io::Read;
    let mut line = Vec::new();
    if input
        .take(128_001)
        .read_until(b'\n', &mut line)
        .map_err(|e| e.to_string())?
        == 0
    {
        return Ok(None);
    }
    if line.len() > 128_000 || line.last() != Some(&b'\n') {
        return Err("Invalid subscriber request.".into());
    }
    serde_json::from_slice(&line)
        .map(Some)
        .map_err(|_| "Invalid subscriber request.".into())
}
fn write(out: &mut impl Write, value: &Value) -> Result<()> {
    serde_json::to_writer(&mut *out, value).map_err(|e| e.to_string())?;
    out.write_all(b"\n")
        .and_then(|_| out.flush())
        .map_err(|e| e.to_string())
}
impl Scheduler {
    fn wake(&self, root: &Path, observed: &Value) -> Result<Value> {
        let config = state::settings(root).map_err(|e| e.to_string())?;
        let settings: crate::store::Settings =
            serde_json::from_value(config.clone()).map_err(|e| e.to_string())?;
        let mut delay = self
            .installation
            .map_or(900., |t| (900. - t.elapsed().as_secs_f64()).max(0.));
        for ((scope, id, kind), last) in &self.checked {
            let field = if *kind == "usage" {
                "usageSeconds"
            } else {
                "quotaSeconds"
            };
            let seconds = if scope == "local" {
                if !settings.visible(id) || *kind == "usage" && !settings.used(id, None) {
                    continue;
                }
                quotas::polling(&config, id)[field].as_f64()
            } else {
                let Some(host) = scope.strip_prefix("remote:") else {
                    continue;
                };
                if !settings.has_host(host)
                    || !settings.used(id, Some(host))
                    || observed["hostSettings"][host]["sources"][id]["preference"]["mode"]
                        == "removed"
                {
                    continue;
                }
                observed["hostSettings"][host]["polling"]
                    .get(id)
                    .map_or(Some(900.), |r| r[field].as_f64())
            };
            if let Some(seconds) = seconds {
                delay = delay.min((seconds - last.elapsed().as_secs_f64()).max(0.));
            }
        }
        for (host, last) in &self.metadata {
            if !settings.has_host(host) {
                continue;
            }
            let interval = observed["hostSettings"][host]["polling"]
                .as_object()
                .into_iter()
                .flatten()
                .filter(|(id, _)| super::PROVIDER_QUOTA.contains(&id.as_str()))
                .filter_map(|(_, r)| r["quotaSeconds"].as_f64().filter(|s| *s >= 15.))
                .fold(900., f64::min);
            delay = delay.min((interval - last.elapsed().as_secs_f64()).max(0.));
        }
        let hooks: state::Object = source_hooks::PROVIDERS
            .iter()
            .filter(|&&id| {
                config["hostCLISwitches"][format!("local/{id}")]["usageEnabled"] != false
                    && config["sourceOptions"][id]["mode"] != "removed"
                    && !quotas::polling(&config, id)["usageSeconds"].is_null()
            })
            .map(|&id| {
                // Compare the consumed stamp, not a later file write that may have landed during the scan.
                let stamp = self
                    .stamps
                    .get(id)
                    .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                    .map(|d| d.as_secs_f64())
                    .unwrap_or(0.);
                (id.to_owned(), json!(stamp))
            })
            .collect();
        Ok(json!({"interval":delay,"hooks":hooks}))
    }
}

pub(crate) fn serve(root: &Path) -> Result<()> {
    crate::agent::enable_cache();
    let mut scheduler = Scheduler::default();
    let mut input = io::stdin().lock();
    let mut output = io::stdout().lock();
    while let Some(params) = read(&mut input)? {
        if matches!(
            params["operation"].as_str(),
            Some("hostRefresh" | "hostPolling")
        ) {
            let edit = params["operation"] == "hostPolling";
            let mut arguments = params.clone();
            if !edit {
                arguments["refresh"] = json!(true);
            }
            let response = crate::desktop_rpc::hosts::fetch(root, &arguments, edit);
            let reply = match response {
                Ok(_) => json!({"result":{"interval":0,"hooks":{}}}),
                Err(e) => json!({"error":e}),
            };
            write(&mut output, &reply)?;
            continue;
        }
        let mut start = |accounts: &[&str]| {
            let keychain: Vec<_> = accounts
                .iter()
                .copied()
                .filter(|id| matches!(*id, "claude" | "cursor"))
                .collect();
            write(&mut output, &json!({"event":"started","keychain":keychain}))?;
            read(&mut input)?.ok_or_else(|| "The subscriber disconnected.".into())
        };
        let result = scheduler
            .tick_with(root, &params, true, &mut start)
            .and_then(|state| scheduler.wake(root, &state));
        write(
            &mut output,
            &match result {
                Ok(v) => json!({"result":v}),
                Err(e) => json!({"error":e}),
            },
        )?;
    }
    Ok(())
}
