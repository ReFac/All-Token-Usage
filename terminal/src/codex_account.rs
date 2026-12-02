//! Read the quota and account over the installed Codex app-server's local stdio protocol.
use crate::{
    Result,
    transcript::{count, stamp},
};
use ring::digest::{SHA256, digest};
use serde_json::{Value, json};
use std::collections::HashSet;
use std::ffi::OsStr;
use std::io::{BufRead, BufReader, Read, Write};
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::time::{Duration, Instant};

fn digest_hex(value: &str) -> String {
    digest(&SHA256, value.as_bytes())
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}
fn text(value: &Value) -> Option<&str> {
    value
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty() && !s.chars().any(char::is_control))
}
fn token(value: &Value) -> Option<&str> {
    text(value).filter(|s| !s.chars().any(char::is_whitespace))
}
fn number(value: &Value) -> Option<f64> {
    value
        .as_f64()
        .or_else(|| value.as_str()?.parse::<f64>().ok())
        .filter(|n| n.is_finite())
}
fn reference_date(raw: &Value) -> Option<f64> {
    let time = stamp(raw).or_else(|| stamp(&json!(number(raw)?)))?;
    Some(time.timestamp_micros() as f64 / 1e6 - 978_307_200.0)
}
fn plan(raw: &str) -> String {
    let lower = raw.to_lowercase();
    match lower.strip_prefix("unified_").unwrap_or(&lower) {
        "free_tier" => "Free".into(),
        "pro_lite" | "prolite" => "Pro Lite".into(),
        "pro_plus" | "pro+" => "Pro+".into(),
        "team" | "teams" => "Teams".into(),
        other => other
            .split(['_', ' '])
            .filter(|w| !w.is_empty())
            .map(|word| {
                let mut chars = word.chars();
                let first = chars.next().unwrap();
                first.to_uppercase().collect::<String>() + chars.as_str()
            })
            .collect::<Vec<_>>()
            .join(" "),
    }
}
pub fn summary(limits: &Value, identity: &Value) -> Value {
    let account = &identity["account"];
    let catalog = &limits["rateLimitsByLimitId"];
    let legacy = &limits["rateLimits"];
    let buckets = catalog
        .as_object()
        .into_iter()
        .flatten()
        .map(|(name, b)| (name.as_str(), b))
        .chain(
            legacy
                .as_object()
                .map(|_| (text(&legacy["limitId"]).unwrap_or("codex"), legacy)),
        );
    let mut seen = HashSet::new();
    let mut windows = Vec::new();
    for (name, bucket) in buckets {
        for role in ["primary", "secondary"] {
            let row = &bucket[role];
            let Some(used) = number(&row["usedPercent"]).filter(|n| *n >= 0.0) else {
                continue;
            };
            let duration = count(&row["windowDurationMins"]);
            let period = match duration {
                Some(300) => "Five-hour limit".to_owned(),
                Some(1440) => "Daily limit".to_owned(),
                Some(10080) => "Weekly limit".to_owned(),
                Some(43200) => "Monthly limit".to_owned(),
                Some(n) if n > 0 => format!("{n}-minute limit"),
                _ if role == "primary" => "Primary limit".to_owned(),
                _ => "Secondary limit".to_owned(),
            };
            let label = if name == "codex" {
                period
            } else {
                format!("{} · {period}", text(&bucket["limitName"]).unwrap_or(name))
            };
            if seen.insert(label.clone()) {
                windows.push(json!({"name":label,"usedPercent":used.min(100.0),"resetsAt":reference_date(&row["resetsAt"]),"durationMinutes":duration}));
            }
        }
    }
    let email = token(&account["email"]);
    let metered = token(&limits["accountId"]);
    let id = token(&account["chatgptAccountId"]);
    let user = token(&identity["userId"])
        .map(str::to_owned)
        .or_else(|| email.map(str::to_lowercase));
    let fingerprint = metered
        .or(id)
        .zip(user)
        .filter(|_| {
            account["type"] == "chatgpt" && !(metered.is_some() && id.is_some() && id != metered)
        })
        .map(|(w, u)| digest_hex(&format!("{}:{w}{}:{u}", w.len(), u.len())));
    let host_key = fingerprint
        .as_ref()
        .map(|f| digest_hex(&format!("host-settings:{f}")))
        .or_else(|| {
            email
                .filter(|s| {
                    account["type"] == "chatgpt" && s.contains('@') && s.chars().count() <= 160
                })
                .map(|v| digest_hex(&format!("login:{}", v.to_lowercase())))
        });
    let masked = email
        .and_then(|s| s.chars().next())
        .filter(|c| c.is_alphanumeric())
        .map(|c| format!("{c}•••@•••"));
    let name = text(&account["displayName"])
        .filter(|s| s.chars().count() <= 160)
        .or_else(|| {
            email?
                .split('@')
                .next()
                .filter(|s| !s.is_empty() && s.chars().count() <= 160)
        });
    let credits = &limits["rateLimitResetCredits"];
    let details=credits["credits"].as_array().map(|v|v.iter().filter(|r| r["status"]=="available").map(|r| {
        let expiry=reference_date(&r["expiresAt"]);
        json!({"title":text(&r["title"]), "grantedAt":reference_date(&r["grantedAt"]), "expiresAt":expiry,
            "expiryReported":expiry.is_some()||r.get("expiresAt")==Some(&Value::Null)})
    }).collect::<Vec<_>>());
    let tier = [
        &account["planType"],
        &legacy["planType"],
        &catalog["codex"]["planType"],
    ]
    .into_iter()
    .find_map(text);
    json!({"windows":windows,"plan":tier.map(plan),"credits":count(&credits["availableCount"]),"resetCredits":details,
        "ordinaryUsageAllowed":limits["ordinaryUsageAllowed"].as_bool(), "maskedLogin":masked,"loginName":name,
        "fingerprint":fingerprint,"authenticated":identity.is_object().then(||account.is_object()),"hostIdentityKey":host_key})
}
pub fn read(executable: &OsStr) -> Result<Value> {
    exchange(&mut Command::new(executable), None)
}

fn exchange(command: &mut Command, reviewed: Option<(&str, uuid::Uuid)>) -> Result<Value> {
    let mut child = command
        .args(["app-server", "--listen", "stdio://"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let stdin = child.stdin.take().ok_or("Missing provider input.")?;
    let stdout = child.stdout.take().ok_or("Missing provider output.")?;
    // Bound both memory and time, including providers that keep a partially written line open.
    let (tx, rx) = mpsc::sync_channel(4);
    std::thread::spawn(move || {
        let mut input = BufReader::new(stdout.take(1_048_577));
        let mut bytes = Vec::new();
        while matches!(input.read_until(b'\n',&mut bytes),Ok(n) if n>0 && n<=1_048_576) {
            if let Ok(row) = serde_json::from_slice::<Value>(&bytes)
                && row["id"].as_u64().is_some_and(|id| (1..=4).contains(&id))
                && tx.send(row).is_err()
            {
                break;
            }
            bytes.clear();
        }
    });
    let result = (|| -> Result<Value> {
        let deadline =
            Instant::now() + Duration::from_secs(if reviewed.is_some() { 22 } else { 12 });
        let mut stdin = stdin;
        let mut send = |v: &Value| -> Result<()> {
            serde_json::to_writer(&mut stdin, v)?;
            stdin.write_all(b"\n")?;
            stdin.flush()?;
            Ok(())
        };
        send(
            &json!({"id":1,"method":"initialize","params":{"clientInfo":{"name":"cli-token-usage","version":env!("CARGO_PKG_VERSION")}}}),
        )?;
        let (mut initialized, mut limits, mut identity) = (false, None, None);
        while let Ok(row) = rx.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
            match row["id"].as_u64() {
                Some(1) if !initialized && row.get("result").is_some() => {
                    initialized = true;
                    send(&json!({"method":"initialized"}))?;
                    send(&json!({"id":2,"method":"account/rateLimits/read"}))?;
                    send(&json!({"id":3,"method":"account/read","params":{"refreshToken":false}}))?;
                }
                Some(2) if initialized && limits.is_none() => limits = Some(row["result"].clone()),
                Some(3) if initialized && identity.is_none() => {
                    identity = Some(row["result"].clone())
                }
                _ => {}
            }
            if limits.is_some() && identity.is_some() || Instant::now() >= deadline {
                break;
            }
        }
        if limits.as_ref().is_none_or(|v| !v.is_object())
            && identity.as_ref().is_none_or(|v| !v.is_object())
        {
            return Err("The provider did not return account quota.".into());
        }
        let account = summary(
            limits.as_ref().unwrap_or(&Value::Null),
            identity.as_ref().unwrap_or(&Value::Null),
        );
        let Some((fingerprint, key)) = reviewed else {
            return Ok(account);
        };
        if account["fingerprint"].as_str() != Some(fingerprint) {
            return Err("The active Codex account changed. Review the reset again.".into());
        }
        if account["credits"].as_u64().unwrap_or(0) == 0 {
            return Err("Codex no longer reports an available reset credit.".into());
        }
        send(
            &json!({"id":4,"method":"account/rateLimitResetCredit/consume","params":{"idempotencyKey":key.to_string()}}),
        )?;
        while let Ok(row) = rx.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
            if row["id"] != 4 {
                continue;
            }
            if let Some(result @ ("reset" | "nothingToReset" | "noCredit" | "alreadyRedeemed")) =
                row["result"]["outcome"].as_str()
            {
                return Ok(json!(result));
            }
            break;
        }
        Err(
            "Codex did not confirm the reset outcome. Refresh the account before trying again."
                .into(),
        )
    })();
    let _ = child.kill();
    let _ = child.wait();
    result
}

fn probe(root: &std::path::Path, profile: Option<&Value>, exe: Option<&std::path::Path>) -> Value {
    let checked = chrono::Utc::now().timestamp_millis() as f64 / 1000. - 978307200.;
    let mut status =
        json!({"provider":"codex","windows":[],"checkedAt":checked,"executablePath":exe});
    let mut row = json!({"label":"System default","isSelected":false,"profileID":profile.and_then(|r|r["id"].as_str())});
    let result = (|| -> Result<Value> {
        let mut command = Command::new(exe.ok_or("CLI executable not found.")?);
        if let Some(profile) = profile {
            if profile["loginMethod"] != "native" {
                return Err(
                    "Account subscription quota is unavailable for this API or cloud credential."
                        .into(),
                );
            }
            let scope = crate::profiles::scoped(root, profile)
                .map_err(|_| "The selected account configuration is unavailable.")?;
            crate::profiles::apply_env(&mut command, &scope);
        }
        exchange(&mut command, None).map_err(|_| {
            "The provider did not return account quota. Check your sign-in or API key.".into()
        })
    })();
    match result {
        Ok(account) => {
            status["windows"] = account["windows"].clone();
            status["planName"] = account["plan"].clone();
            if status["windows"].as_array().is_none_or(Vec::is_empty) {
                status["message"] = json!("The provider returned no quota windows.");
            }
            for (key, field) in [
                ("availableCredits", "credits"),
                ("ordinaryUsageAllowed", "ordinaryUsageAllowed"),
                ("resetCredits", "resetCredits"),
                ("maskedLogin", "maskedLogin"),
                ("accountFingerprint", "fingerprint"),
                ("authenticated", "authenticated"),
                ("loginName", "loginName"),
                ("hostIdentityKey", "hostIdentityKey"),
            ] {
                if !account[field].is_null() {
                    row[key] = account[field].clone();
                }
            }
        }
        Err(e) => status["message"] = json!(e.to_string()),
    }
    row["status"] = status;
    row
}

pub fn quota_rows(root: &std::path::Path, refresh: bool) -> Result<Vec<Value>> {
    use crate::{desktop_rpc, profiles, state, store};
    let registry = profiles::registry(root)?;
    if refresh {
        let executable = desktop_rpc::provider_executable("codex");
        let jobs: Vec<_> = std::iter::once(None)
            .chain(
                registry["profiles"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .filter(|p| p["provider"] == "codex")
                    .map(Some),
            )
            .collect();
        let mut readings = Vec::new();
        for chunk in jobs.chunks(4) {
            let extra = std::thread::scope(|s| {
                let jobs: Vec<_> = chunk
                    .iter()
                    .map(|p| s.spawn(|| probe(root, *p, executable.as_deref())))
                    .collect();
                jobs.into_iter()
                    .map(|j| j.join().expect("Failed to join account reader"))
                    .collect::<Vec<_>>()
            });
            readings.extend(extra);
        }
        state::update(root, "observations.json", Default::default(), |obs| {
            let current = profiles::registry(root).map_err(|e| e.to_string())?;
            let mut known: std::collections::BTreeMap<String, Value> = obs
                .get("codexAccounts")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .map(|r| {
                    (
                        r["profileID"].as_str().unwrap_or("default").into(),
                        r.clone(),
                    )
                })
                .collect();
            for row in readings {
                let id = row["profileID"].as_str().unwrap_or("default").to_owned();
                if known.get(&id).is_none_or(|old| {
                    old["status"]["checkedAt"].as_f64().unwrap_or(0.)
                        <= row["status"]["checkedAt"].as_f64().unwrap_or(0.)
                }) {
                    known.insert(id, row);
                }
            }
            known.retain(|id, _| {
                id == "default"
                    || current["profiles"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .any(|p| p["provider"] == "codex" && p["id"] == id.as_str())
            });
            obs.insert(
                "codexAccounts".into(),
                json!(known.into_values().collect::<Vec<_>>()),
            );
            for field in ["accounts", "sources", "remoteStatus"] {
                obs.entry(field).or_insert_with(|| json!({}));
            }
            Ok(true)
        })?;
    }
    Ok(desktop_rpc::codex_view(
        &store::read(root, "observations.json")?,
        &profiles::registry(root)?,
        &state::settings(root)?,
    ))
}

pub fn cli(root: &std::path::Path, args: &[std::ffi::OsString], native: bool) -> Result<()> {
    use std::io::{self, IsTerminal};
    let zh = crate::store::read::<crate::store::Settings>(root, "settings.json")?.chinese(native);
    if args.get(1).is_none_or(|a| a != "codex") {
        return Err("This command requires a Codex account.".into());
    }
    if args.first().is_some_and(|s| s == "quotas") {
        if args[2..].iter().any(|s| s != "--cached" && s != "--json") {
            return Err("Run token-usage help account quotas.".into());
        }
        let mut rows = quota_rows(root, !args.iter().any(|s| s == "--cached"))?;
        for row in &mut rows {
            if let Some(obj) = row.as_object_mut() {
                obj.remove("hostIdentityKey");
            }
            if let Some(status) = row["status"].as_object_mut() {
                if let Some(v) = status.get_mut("checkedAt")
                    && let Some(t) = crate::desktop_rpc::stored_stamp(v)
                {
                    *v = json!(crate::store::wire_date(t, native, true));
                }
                if let Some(windows) = status.get_mut("windows").and_then(Value::as_array_mut) {
                    for w in windows {
                        if let Some(t) = crate::desktop_rpc::stored_stamp(&w["resetsAt"]) {
                            w["resetsAt"] = json!(crate::store::wire_date(t, native, true));
                        }
                    }
                }
            }
        }
        if args.iter().any(|s| s == "--json") {
            crate::write_json(io::stdout().lock(), &rows)?;
        } else {
            for row in rows {
                println!(
                    "{} · {} {}",
                    row["label"].as_str().unwrap_or(""),
                    if zh { "重置额度" } else { "Reset credits" },
                    row["availableCredits"]
                        .as_u64()
                        .map_or("—".into(), |v| v.to_string())
                );
                if let Some(plan) = row["status"]["planName"].as_str() {
                    println!("  {plan}");
                }
                for window in row["status"]["windows"].as_array().into_iter().flatten() {
                    println!(
                        "  {} · {}% {}  {}",
                        window["name"].as_str().unwrap_or(""),
                        100. - window["usedPercent"].as_f64().unwrap_or_default(),
                        if zh { "剩余" } else { "remaining" },
                        window["resetsAt"].as_str().unwrap_or("")
                    );
                }
                if let Some(msg) = row["status"]["message"].as_str() {
                    println!("  {msg}");
                }
            }
        }
        return Ok(());
    }
    if args.len() != 3 {
        return Err("Choose a Codex profile or default.".into());
    }
    if !io::stdin().is_terminal() || !io::stderr().is_terminal() {
        return Err("Reset requires two confirmations in an interactive terminal.".into());
    }
    let selector = args[2].to_str().ok_or("Invalid profile name.")?;
    let mut reviews = Reviews::default();
    let info = reviews.handle(
        root,
        &json!({"action":"prepare","profile":selector}),
        native,
    )?;
    let label = info["label"].as_str().ok_or("Invalid account label.")?;
    let credits = info["availableCredits"]
        .as_u64()
        .ok_or("Invalid credit balance.")?;
    for (step, prompt) in (if zh {
        [
            format!("请确认账户 {label}，可用重置额度 {credits}。输入 yes 继续。"),
            format!("现在为 {label} 使用一份重置额度？输入 yes 确认使用。"),
        ]
    } else {
        [
            format!("Review {label} with {credits} reset credits. Type yes to continue."),
            format!("Use one reset credit for {label} now? Type yes to redeem."),
        ]
    })
    .into_iter()
    .enumerate()
    {
        eprint!("{prompt} ");
        io::stderr().flush()?;
        let mut line = String::new();
        io::stdin().read_line(&mut line)?;
        if line.trim() != "yes" {
            return Ok(());
        }
        if step == 0 {
            reviews.handle(
                root,
                &json!({"action":"confirm","reviewID":info["reviewID"]}),
                native,
            )?;
        }
    }
    let reply = reviews.handle(
        root,
        &json!({"action":"redeem","reviewID":info["reviewID"]}),
        native,
    )?;
    if let Some(message) = reply["message"].as_str() {
        println!("{message}");
    }
    Ok(())
}

struct Review {
    profile: String,
    fingerprint: String,
    until: Instant,
    confirmed: bool,
}
#[derive(Default)]
pub struct Reviews(std::collections::HashMap<uuid::Uuid, Review>);
impl Reviews {
    pub fn handle(&mut self, root: &std::path::Path, p: &Value, native: bool) -> Result<Value> {
        self.0.retain(|_, r| r.until > Instant::now());
        let action = p["action"].as_str().ok_or("Invalid reset action.")?;
        if action == "prepare" {
            let selector = p
                .get("profile")
                .and_then(Value::as_str)
                .unwrap_or("default");
            let row = crate::profiles::selected(root, "codex", Some(selector))?;
            let exe = crate::desktop_rpc::provider_executable("codex")
                .ok_or("Install Codex before resetting quota.")?;
            let initial = probe(root, row.as_ref(), Some(&exe));
            let credits = initial["availableCredits"].as_u64().unwrap_or(0);
            let fingerprint = initial["accountFingerprint"]
                .as_str()
                .filter(|_| credits > 0)
                .ok_or("Codex did not report a verified account with an available reset credit.")?;
            let id = row
                .as_ref()
                .and_then(|v| v["id"].as_str())
                .unwrap_or("default");
            let config = crate::state::settings(root)?;
            let label = config["codexAccountAliases"][id]
                .as_str()
                .or(row.as_ref().and_then(|r| r["name"].as_str()))
                .or(initial["maskedLogin"].as_str())
                .unwrap_or("System default");
            self.0.retain(|_, r| r.profile != id);
            let key = uuid::Uuid::new_v4();
            self.0.insert(
                key,
                Review {
                    profile: id.into(),
                    fingerprint: fingerprint.into(),
                    until: Instant::now() + Duration::from_secs(180),
                    confirmed: false,
                },
            );
            let mut reply = json!({"reviewID":key.to_string(),"profile":id,"label":label,"availableCredits":credits,"expiresIn":180});
            if native {
                reply["account"] = initial;
            }
            return Ok(reply);
        }
        let id = uuid::Uuid::try_parse(p["reviewID"].as_str().ok_or("Invalid reset review.")?)?;
        if action == "cancel" {
            self.0.remove(&id);
            return Ok(json!({"cancelled":true}));
        }
        let review = self
            .0
            .get_mut(&id)
            .ok_or("Start a new review before resetting Codex quota.")?;
        if action == "confirm" && !review.confirmed {
            review.confirmed = true;
            return Ok(json!({"confirmed":true,"reviewID":id.to_string()}));
        }
        if action != "redeem" || !review.confirmed {
            return Err("Confirm the account in both steps before redeeming a credit.".into());
        }
        let review = self.0.remove(&id).unwrap();
        let profile = crate::profiles::selected(root, "codex", Some(&review.profile))?;
        let mut command = Command::new(
            crate::desktop_rpc::provider_executable("codex")
                .ok_or("Install Codex before resetting quota.")?,
        );
        if let Some(profile) = &profile {
            crate::profiles::apply_env(&mut command, &crate::profiles::scoped(root, profile)?);
        }
        let outcome = exchange(&mut command, Some((&review.fingerprint, id)))?;
        let zh =
            crate::store::read::<crate::store::Settings>(root, "settings.json")?.chinese(native);
        let text = match (outcome.as_str(), zh) {
            (Some("reset"), true) => "已使用一份重置额度，符合条件的配额已重置。",
            (Some("reset"), false) => "A reset credit was used and eligible limits were reset.",
            (Some("nothingToReset"), true) => "Codex 未报告可重置的配额周期。",
            (Some("nothingToReset"), false) => "Codex reported no eligible quota window to reset.",
            (Some("noCredit"), true) => "Codex 未报告可用的重置额度。",
            (Some("noCredit"), false) => "Codex reported no available reset credit.",
            (_, true) => "Codex 已完成此重置操作。",
            (_, false) => "Codex already completed this reset attempt.",
        };
        let _ = quota_rows(root, true);
        Ok(json!({"outcome":outcome,"message":text}))
    }
}

/// A single native confirmation dialog owns this process, and closing the dialog drops its review.
pub fn serve_review(root: &std::path::Path) -> Result<()> {
    use std::io;
    let (tx, rx) = mpsc::sync_channel(1);
    std::thread::spawn(move || {
        let mut input = io::stdin().lock();
        loop {
            let mut line = Vec::new();
            match (&mut input).take(16_385).read_until(b'\n', &mut line) {
                Ok(n) if (1..=16_384).contains(&n) && line.ends_with(b"\n") => {
                    if tx.send(line).is_err() {
                        break;
                    }
                }
                _ => break,
            }
        }
    });
    let mut reviews = Reviews::default();
    while let Ok(bytes) = rx.recv_timeout(Duration::from_secs(180)) {
        let p: Value = serde_json::from_slice(&bytes)?;
        let reply = match reviews.handle(root, &p, true) {
            Ok(v) => json!({"result":v}),
            Err(e) => json!({"error":e.to_string()}),
        };
        let mut out = io::stdout().lock();
        serde_json::to_writer(&mut out, &reply)?;
        out.write_all(b"\n")?;
        out.flush()?;
        if matches!(p["action"].as_str(), Some("cancel" | "redeem")) {
            break;
        }
    }
    Ok(())
}
