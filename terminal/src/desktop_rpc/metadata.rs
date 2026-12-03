//! Present cached plan balances and host-scoped account observations in the desktop protocol.
use super::{
    PROVIDER_QUOTA, analytics, hosts,
    quotas::{self, array, date, now, quota},
};
use crate::{providers, state, store};
use ring::digest::{SHA256, digest};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet},
    path::{Path, PathBuf},
};
type Result<T> = std::result::Result<T, String>;

fn methods(id: &str) -> &'static [&'static str] {
    match id {
        "codex" | "claude" | "grok" | "opencode" | "kimi" => &["native", "apiKey"],
        "cursor" => &["apiKey"],
        "antigravity" => &["native", "geminiKey", "gcloud"],
        "devin" => &["native"],
        _ => &[],
    }
}
fn url(id: &str) -> Option<&'static str> {
    Some(match id {
        "codex" => "https://chatgpt.com/codex/settings/usage",
        "claude" => "https://claude.ai/settings/usage",
        "antigravity" => "https://antigravity.google/",
        "grok" => "https://grok.com/",
        "cursor" => "https://grok.com/dashboard",
        "opencode" => "https://opencode.ai/",
        "zcode" => "https://z.ai/subscribe",
        "kimi" => "https://www.kimi.ai/membership/pricing",
        "devin" => "https://app.devin.ai/",
        "minimax" => "https://platform.minimax.io/",
        "qoder" => "https://qoder.com/",
        "qoder-cn" => "https://qoder.com.cn/",
        _ => return None,
    })
}
fn read(root: &Path, file: &str) -> Result<Value> {
    store::read(root, file).map_err(|e| e.to_string())
}
fn first(values: &[&Value]) -> Value {
    values
        .iter()
        .find(|v| !v.is_null() && v.as_str() != Some(""))
        .map_or(Value::Null, |v| (*v).clone())
}

pub(crate) fn executable(id: &str) -> Option<PathBuf> {
    let names: &[&str] = match id {
        "cursor" => &["cursor-agent", "agent"],
        "antigravity" => &["agy", "antigravity"],
        "minimax" => &["mmx", "minimax-code", "minimax"],
        "kimi" => &["kimi", "kimi-code"],
        "qoder" | "qoder-cn" => &[],
        _ => std::slice::from_ref(&id),
    };
    let mut dirs: Vec<_> = std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default())
        .filter(|p| p.is_absolute())
        .collect();
    if let Ok(home) = store::home() {
        dirs.extend(
            [
                ".local/bin",
                "bin",
                ".grok/bin",
                ".cursor/bin",
                ".opencode/bin",
                ".bun/bin",
                ".gemini/bin",
                ".npm-global/bin",
            ]
            .map(|p| home.join(p)),
        );
    }
    #[cfg(target_os = "macos")]
    dirs.extend(["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"].map(PathBuf::from));
    #[cfg(windows)]
    {
        if let Some(base) = std::env::var_os("LOCALAPPDATA") {
            dirs.push(PathBuf::from(base).join("agy/bin"));
        }
        if let Some(base) = std::env::var_os("APPDATA") {
            dirs.push(PathBuf::from(base).join("npm"));
        }
    }
    #[cfg(windows)]
    let exts: Vec<String> = std::env::var("PATHEXT")
        .unwrap_or_else(|_| ".COM;.EXE;.BAT;.CMD".into())
        .split(';')
        .map(str::to_owned)
        .collect();
    #[cfg(not(windows))]
    let exts = [""];
    let valid = |path: &Path| {
        path.metadata().is_ok_and(|m| {
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                if m.permissions().mode() & 0o111 == 0 {
                    return false;
                }
            }
            m.is_file()
        })
    };
    for name in names {
        for dir in &dirs {
            for ext in &exts {
                let file = dir.join(format!("{name}{ext}"));
                if valid(&file) {
                    return Some(file);
                }
            }
        }
    }
    #[cfg(target_os = "macos")]
    {
        if id == "cursor"
            && let Ok(home) = store::home()
        {
            for (versions, binary) in [
                (".local/share/cursor-agent/versions", "cursor-agent"),
                (
                    "Library/Application Support/Zed/external_agents/registry/cursor",
                    "dist-package/cursor-agent",
                ),
            ] {
                if let Ok(files) = std::fs::read_dir(home.join(versions)) {
                    let mut candidates: Vec<_> = files
                        .flatten()
                        .filter(|entry| !entry.file_name().to_string_lossy().starts_with('.'))
                        .map(|v| v.path())
                        .collect();
                    candidates.sort_unstable_by(|a, b| b.cmp(a));
                    if let Some(file) = candidates
                        .into_iter()
                        .map(|v| v.join(binary))
                        .find(|v| valid(v))
                    {
                        return Some(file);
                    }
                }
            }
        }
        let bundles: &[&str] = match id {
            "codex" => &["Codex.app/Contents/Resources/codex"],
            "cursor" => &[
                "Grok Build.app/Contents/Resources/app/bin/cursor-agent",
                "Cursor.app/Contents/Resources/app/bin/cursor-agent",
            ],
            "antigravity" => &["Antigravity.app/Contents/Resources/app/bin/agy"],
            _ => &[],
        };
        for apps in store::home()
            .ok()
            .map(|h| h.join("Applications"))
            .into_iter()
            .chain([PathBuf::from("/Applications")])
        {
            if let Some(file) = bundles
                .iter()
                .map(|name| apps.join(name))
                .find(|p| valid(p))
            {
                return Some(file);
            }
        }
    }
    None
}

pub(super) fn safe_profile_id(s: &str) -> bool {
    s.len() == 36 && s.bytes().all(|c| c.is_ascii_hexdigit() || c == b'-')
}
pub fn profiles(root: &Path, registry: &Value, config: &Value) -> Result<Value> {
    let secrets = root.join("Credentials");
    #[derive(serde::Deserialize, Default)]
    struct Presence(#[serde(default)] HashMap<String, serde::de::IgnoredAny>);
    let keys: Presence =
        store::read(&secrets, "profile-api-keys.json").map_err(|e| e.to_string())?;
    let gemini: Presence = store::read(&secrets, "gemini.json").map_err(|e| e.to_string())?;
    let mut profiles = vec![];
    for mut row in array(&registry["profiles"])
        .iter()
        .filter(|v| v.is_object())
        .cloned()
    {
        let (Some(id), Some(provider)) = (row["id"].as_str(), row["provider"].as_str()) else {
            continue;
        };
        let has = keys.0.contains_key(id)
            || gemini.0.contains_key(id)
            || provider == "codex"
                && safe_profile_id(id)
                && root
                    .join("Account Homes/codex")
                    .join(id)
                    .join("auth.json")
                    .is_file();
        let alias = if provider == "codex" {
            &config["codexAccountAliases"][id]
        } else {
            &config["quotaAccountAliases"][provider][id]
        };
        let signed = has || array(&registry["signedIn"]).contains(&row["id"]);
        let active = registry["active"][provider] == id;
        row["label"] = first(&[alias, &row["name"]]);
        row["isActive"] = json!(active);
        row["hasCredential"] = json!(has);
        row["isSignedIn"] = json!(signed);
        profiles.push(row);
    }
    Ok(
        json!({"profiles":profiles,"active":registry.get("active").cloned().unwrap_or_else(||json!({}))}),
    )
}
pub(crate) fn codex_rows(state: &Value, registry: &Value, config: &Value) -> Vec<Value> {
    let profiles = array(&registry["profiles"])
        .iter()
        .filter(|r| r["provider"] == "codex");
    let known: HashMap<_, _> = array(&state["codexAccounts"])
        .iter()
        .map(|row| (row["profileID"].as_str().unwrap_or("default"), row))
        .collect();
    std::iter::once(("default",Value::Null)).chain(profiles.filter_map(|row|Some((row["id"].as_str()?,row["name"].clone())))).map(|(id,name)|{
        let obs=known.get(id).copied().unwrap_or(&Value::Null);
        let label=first(&[&config["codexAccountAliases"][id],&name,&obs["maskedLogin"],&json!("System default")]);
        let status=obs.get("status").filter(|v|v.is_object()).cloned().unwrap_or_else(||json!({"provider":"codex","windows":[],"message":"Codex quota has not been checked yet."}));
        let mut row=json!({"id":id,"label":label,"status":status,"isSelected":registry["active"]["codex"].as_str().unwrap_or("default")==id});
        for field in ["availableCredits","ordinaryUsageAllowed","hostIdentityKey"]{if !obs[field].is_null(){row[field]=obs[field].clone();}}
        if row["hostIdentityKey"].is_null() && let Some(fp)=obs["accountFingerprint"].as_str(){
            row["hostIdentityKey"]=json!(digest(&SHA256,format!("host-settings:{fp}").as_bytes()).as_ref().iter().map(|b|format!("{b:02x}")).collect::<String>());
        }
        row
    }).collect()
}

fn cursor_report(report: &Value) -> Value {
    if !report.is_object() {
        return Value::Null;
    }
    let mut result = report.clone();
    result["fetchedAt"] = date(&result["fetchedAt"]);
    result["startAt"] = date(&result["startAt"]);
    if let Some(rows) = result["buckets"].as_array_mut() {
        for r in rows {
            r["day"] = date(&r["day"]);
        }
    }
    result
}

struct Local<'a> {
    state: &'a Value,
    registry: &'a Value,
    config: &'a Value,
    known: HashSet<&'a str>,
    sources: &'a Value,
    codex: &'a [Value],
}
impl Local<'_> {
    fn reading(&self, identities: &Value, quotas: &[Value]) -> Result<Value> {
        let mut rows = vec![];
        for q in quotas {
            let Some(id) = q["provider"].as_str() else {
                continue;
            };
            if !self.known.contains(id) || self.config["sourceOptions"][id]["mode"] == "removed" {
                continue;
            }
            let selected = &self.registry["active"][id];
            for (profile, key) in std::iter::once((&Value::Null, "default")).chain(
                array(&self.registry["profiles"])
                    .iter()
                    .filter(|r| r["provider"] == id)
                    .filter_map(|r| Some((r, r["id"].as_str()?))),
            ) {
                let identity = &identities["host"][id][key];
                let mut hash = identity[0].clone();
                let mut label = identity[1].clone();
                let profile_id = &profile["id"];
                let is_selected = selected == profile_id;
                let mut status;
                if id == "codex" {
                    let Some(c) = self.codex.iter().find(|v| v["id"] == key) else {
                        continue;
                    };
                    status = c["status"].clone();
                    if status["checkedAt"].is_null() && is_selected {
                        let mut fields = q.as_object().cloned().unwrap_or_default();
                        fields.extend(status.as_object().cloned().unwrap_or_default());
                        status = fields.into();
                        if array(&status["windows"]).is_empty() {
                            status["windows"] = q["windows"].clone();
                        }
                    }
                    hash = first(&[&c["hostIdentityKey"], &hash]);
                    if c["label"] != "System default" {
                        label = c["label"].clone();
                    }
                } else {
                    if key == "default" && !selected.is_null() && hash.is_null() {
                        continue;
                    }
                    label = first(&[
                        &self.config["quotaAccountAliases"][id][key],
                        &profile["name"],
                        &label,
                    ]);
                    if id == "antigravity" && is_selected {
                        hash = first(&[&q["hostIdentityKey"], &hash]);
                    }
                    status = if is_selected {
                        q.clone()
                    } else {
                        json!({"provider":id,"windows":[],"executablePath":q["executablePath"]})
                    };
                }
                rows.push(json!({"provider":id,"profileID":profile_id,"identityKey":hash,"label":label,"isSelected":is_selected,"status":status}));
            }
        }
        let polling: state::Object = providers::ALL
            .iter()
            .filter(|(id, _)| self.known.contains(id) || self.config["polling"].get(id).is_some())
            .map(|(id, _)| ((*id).into(), quotas::polling(self.config, id)))
            .collect();
        let sources: state::Object = array(self.sources)
            .iter()
            .filter_map(|r| Some((r["provider"].as_str()?.to_owned(), r.clone())))
            .collect();
        hosts::clean(&json!({
            "accounts":rows,"sources":sources,"polling":polling,"checkedAt":now(),
            "defaultPollingSeconds": crate::performance::poll_seconds(),
            "defaultLiveSpeedSeconds": crate::performance::live_seconds(),
            "liveSpeedSeconds": self.config["liveSpeedSeconds"]
        }))
    }
    fn views(
        &self,
        identities: &Value,
        quotas: &[Value],
        counts: &analytics::Counts,
    ) -> Result<Value> {
        let mut views = vec![json!({"origin":"local","reading":self.reading(identities,quotas)?})];
        let inventory = array(&self.state["inventory"]);
        for host in array(&self.config["remoteHosts"])
            .iter()
            .filter_map(|h| h["destination"].as_str())
        {
            let reading = &self.state["hostSettings"][host];
            let mut sources = reading["sources"].as_object().cloned().unwrap_or_default();
            let mut evidence = counts.get(host).cloned().unwrap_or_default();
            for row in inventory.iter().filter(|r| r["origin"] == host) {
                if let Some(id) = row["provider"].as_str() {
                    evidence.entry(id.into()).or_insert(0);
                }
            }
            for (id, count) in evidence {
                let mut source = json!({"files":0,"failures":0,"preference":{"mode":"automatic"}});
                source.as_object_mut().unwrap().extend(
                    sources
                        .remove(&id)
                        .and_then(|v| v.as_object().cloned())
                        .unwrap_or_default(),
                );
                source["events"] = json!(source["events"].as_u64().unwrap_or(0).max(count as u64));
                source["provider"] = json!(id);
                source["detected"] = json!(true);
                sources.insert(id, source);
            }
            views.push(json!({"origin":format!("remote:{host}"),"reading":reading,"error":self.state["hostSettingsStatus"][host],"sources":sources}));
        }
        Ok(json!(views))
    }
}

#[derive(Clone, Copy, PartialEq)]
pub enum View {
    Dashboard,
    Tray,
    LocalHost,
    Quota,
}

pub struct SourceView<'a> {
    pub counts: &'a analytics::Counts,
    pub sources: Value,
    pub order: &'a [&'a str],
    pub revision: &'a str,
}

pub fn snapshot(
    root: &Path,
    config: &Value,
    params: &Value,
    input: SourceView<'_>,
    view: View,
) -> Result<Value> {
    let SourceView {
        counts,
        sources,
        order,
        revision,
    } = input;
    let state = read(root, "observations.json")?;
    let registry = read(root, "accounts.json")?;
    let codex = codex_rows(&state, &registry, config);
    let menu_origin = config["hostViewOrigins"]["menuPlans"]
        .as_str()
        .unwrap_or("local");
    let origin = super::origin(params.get("origin").unwrap_or(&json!("all")))?.to_owned();
    let hosts: Vec<_> = array(&config["remoteHosts"])
        .iter()
        .filter_map(|r| r["destination"].as_str())
        .map(|host| json!({"destination":host,"status":state["remoteStatus"][host]}))
        .collect();
    let wants = params
        .get("hostViews")
        .map(|v| v.as_bool().ok_or("Invalid host views option."))
        .transpose()?
        .unwrap_or(false);
    let dashboard = view == View::Dashboard
        && params.get("content").is_none_or(|v| v == "analytics")
        && origin != "local"
        && !hosts.is_empty();
    let need_views = view == View::LocalHost
        || view != View::Quota && (wants || dashboard || menu_origin != "local");
    let mut known: HashSet<&str> = array(&sources)
        .iter()
        .filter(|s| s["detected"] == true || s["events"].as_u64().is_some_and(|n| n > 0))
        .filter_map(|s| s["provider"].as_str())
        .collect();
    known.extend(
        array(&registry["profiles"])
            .iter()
            .filter_map(|r| r["provider"].as_str()),
    );
    for &id in PROVIDER_QUOTA {
        let row = &state["accounts"][id];
        if !array(&row["windows"]).is_empty() || row["executablePath"].is_string() {
            known.insert(id);
        }
    }
    // Presence alone marks the provider configured. Ignore credential values.
    if need_views {
        let plans: HashMap<String, serde::de::IgnoredAny> =
            store::read(&root.join("Credentials"), "plans.json").map_err(|e| e.to_string())?;
        for (key, id) in [
            ("glm", "zcode"),
            ("cursor", "cursor"),
            ("opencode", "opencode"),
            ("minimax", "minimax"),
            ("kimi", "kimi"),
        ] {
            if plans.contains_key(key) {
                known.insert(id);
            }
        }
    }
    let need_cursor = params["provider"] == "cursor"
        || state["cursorAccountUsage"].is_object()
        || !array(&state["accounts"]["cursor"]["windows"]).is_empty();
    let mut wanted = state::Object::new();
    if need_views {
        for id in ["codex", "antigravity", "claude", "cursor"] {
            if !known.contains(id) || config["sourceOptions"][id]["mode"] == "removed" {
                continue;
            }
            let ids: Vec<_> = std::iter::once("default")
                .chain(
                    array(&registry["profiles"])
                        .iter()
                        .filter(|p| p["provider"] == id)
                        .filter_map(|p| p["id"].as_str()),
                )
                .filter(|key| {
                    // Stored fingerprints take precedence and already identify these accounts across hosts.
                    match id {
                        "codex" => !codex
                            .iter()
                            .any(|c| c["id"] == *key && c["hostIdentityKey"].is_string()),
                        "antigravity" if *key == "default" => {
                            !state["accounts"][id]["hostIdentityKey"].is_string()
                        }
                        _ => true,
                    }
                })
                .collect();
            if !ids.is_empty() {
                wanted.insert(id.into(), json!(ids));
            }
        }
    }
    let identities = if need_cursor || !wanted.is_empty() {
        super::identity::read(root, &registry, need_cursor, &wanted)?
    } else {
        Value::Null
    };
    let cursor = identities["cursorFingerprint"].as_str();
    let mut all = vec![];
    let mut filtered = vec![];
    for &id in PROVIDER_QUOTA {
        let status = &state["accounts"][id];
        let valid = status.is_object()
            && registry["active"][id] == state["accountSelection"][id]
            && (id != "cursor"
                || array(&status["windows"]).is_empty()
                || cursor.is_some() && cursor == state["cursorQuotaCredential"].as_str());
        let mut row = if valid {
            status.clone()
        } else {
            json!({"message":"Account quota has not been checked."})
        };
        row["provider"] = json!(id);
        if !row["windows"].is_array() {
            row["windows"] = json!([]);
        }
        row["executablePath"] = json!(executable(id));
        let row = quota(row, config);
        if config["sourceOptions"][id]["mode"] != "removed" && quotas::visible(config, "local", id)
        {
            filtered.push(row.clone());
        }
        all.push(row);
    }
    let local = Local {
        state: &state,
        registry: &registry,
        config,
        known,
        sources: &sources,
        codex: &codex,
    };
    if view == View::LocalHost {
        return local.reading(&identities, &all);
    }
    let views = if need_views {
        local.views(&identities, &all, counts)?
    } else {
        Value::Null
    };
    let menu = quotas::accounts(&views, config, menu_origin, true);
    let codex: Vec<_> = codex
        .into_iter()
        .map(|mut row| {
            row.as_object_mut().unwrap().remove("hostIdentityKey");
            row["status"] = quota(row["status"].take(), config);
            row
        })
        .collect();
    if view == View::Quota {
        if let Some(id) = params["provider"].as_str() {
            all.retain(|r| r["provider"] == id);
        }
        return Ok(
            json!({"quotas":all,"planQuota":quotas::allowance(config,order,&all),"codexAccounts":if params["provider"].is_null()||params["provider"]=="codex"{codex}else{vec![]}}),
        );
    }
    let (label, ids) = quotas::status_lines(config, &filtered, &codex, &menu);
    if view == View::Tray {
        return Ok(json!({"settings":config,"trayLabel":label}));
    }
    let providers:Vec<_>=order.iter().copied().map(|id|json!({
        "id":id,"name":providers::title(id),"usage":null,"quota":filtered.iter().find(|q|q["provider"]==id),"supportsUsage":id!="minimax","supportsQuota":PROVIDER_QUOTA.contains(&id),
        "managed":!methods(id).is_empty(),"statusQuotaName":quotas::label(id),"methods":methods(id),"inlineMethods":match id{
            "antigravity"=>vec!["geminiKey"],"codex"|"claude"|"grok"|"cursor"=>vec!["apiKey"],_=>vec![]},"accountURL":url(id)
    })).collect();
    let valid_cursor = cursor.is_some() && cursor == state["cursorAccountCredential"].as_str();
    Ok(json!({
        "revision":revision,"settings":config,"quotas":filtered,"providers":providers,
        "planQuota":if origin.starts_with("remote:"){json!([])}else{quotas::allowance(config,order,&filtered)},
        "sources":sources,"hosts":hosts,"profiles":profiles(root,&registry,config)?,
        "hostViews":if wants{views.clone()}else{json!([])},
        "hostedAccounts":quotas::accounts(&views,config,config["hostViewOrigins"]["settings"].as_str().unwrap_or("local"),false),
        "menuAccounts":menu,"dashboardAccounts":if dashboard{quotas::accounts(&views,config,&origin,true)}else{Value::Null},
        "codexAccounts":codex,"trayLabel":label,"statusQuotaProviderIDs":ids,"scannedAt":date(&state["scannedAt"]),
        "cursorUsage":if valid_cursor{cursor_report(&state["cursorAccountUsage"])}else{Value::Null},
        "cursorMessage":if valid_cursor{&state["cursorAccountUsageMessage"]}else{&identities["cursorMessage"]},
        "cursorImportedUsage":cursor_report(&state["cursorImportedUsage"])
    }))
}

/// Reuse a host's usage and installation discovery while its quotas are being refreshed.
pub(crate) struct LocalHostMetadata {
    config: Value,
    sources: Value,
    usage: analytics::Revision,
    settings: analytics::Revision,
}

impl LocalHostMetadata {
    pub(crate) fn snapshot(&self, root: &Path, after_refresh: bool) -> Result<Value> {
        // A quota refresh can also import Cursor usage, and settings may be changed separately.
        if after_refresh
            && (self.usage != analytics::revision(root, "usage.json")?
                || self.settings != analytics::revision(root, "settings.json")?)
        {
            return local_host_metadata(root)?.snapshot(root, false);
        }
        snapshot(
            root,
            &self.config,
            &json!({"origin":"local"}),
            SourceView {
                counts: &analytics::Counts::new(),
                sources: self.sources.clone(),
                order: &[],
                revision: "",
            },
            View::LocalHost,
        )
    }
}

pub(crate) fn local_host_metadata(root: &Path) -> Result<LocalHostMetadata> {
    #[derive(Default)]
    struct LocalProviders(HashSet<String>);
    impl<'de> serde::Deserialize<'de> for LocalProviders {
        fn deserialize<D: serde::Deserializer<'de>>(
            input: D,
        ) -> std::result::Result<Self, D::Error> {
            #[derive(serde::Deserialize)]
            struct Entry {
                provider: Option<String>,
                origin: Option<String>,
            }
            struct Reader;
            impl<'de> serde::de::Visitor<'de> for Reader {
                type Value = LocalProviders;
                fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                    f.write_str("a usage record map")
                }
                fn visit_map<A: serde::de::MapAccess<'de>>(
                    self,
                    mut map: A,
                ) -> std::result::Result<Self::Value, A::Error> {
                    let mut ids = LocalProviders::default();
                    while let Some((_, row)) = map.next_entry::<serde::de::IgnoredAny, Entry>()? {
                        if row.origin.is_none()
                            && let Some(id) = row.provider
                        {
                            ids.0.insert(id);
                        }
                    }
                    Ok(ids)
                }
            }
            input.deserialize_map(Reader)
        }
    }
    let usage = analytics::revision(root, "usage.json")?;
    let settings = analytics::revision(root, "settings.json")?;
    let config = state::settings(root).map_err(|e| e.to_string())?;
    let state = read(root, "observations.json")?;
    let mut providers = store::read::<LocalProviders>(root, "usage.json")
        .map_err(|e| e.to_string())?
        .0;
    providers.extend(
        array(&state["inventory"])
            .iter()
            .filter(|r| r["origin"].is_null())
            .filter_map(|r| r["provider"].as_str().map(str::to_owned)),
    );
    let home = store::home().map_err(|e| e.to_string())?;
    let environment = crate::agent::process_environment();
    let mut installed = crate::extended::InstallationDiscovery::new(&home, &environment);
    let mut sources = vec![];
    for &(id, _) in crate::providers::ALL {
        let saved = &state["sources"][id];
        let path = PROVIDER_QUOTA
            .contains(&id)
            .then(|| executable(id))
            .flatten();
        let detected = saved["detected"] == true
            || saved["files"].as_u64().unwrap_or(0) > 0
            || saved["events"].as_u64().unwrap_or(0) > 0
            || providers.contains(id)
            || path.is_some()
            || installed.has(id);
        if detected || config["sourceOptions"][id].is_object() {
            let mut s = saved.as_object().cloned().unwrap_or_default();
            s.extend(json!({"provider":id,"detected":detected,"executablePath":path,"preference":config["sourceOptions"][id]}).as_object().unwrap().clone());
            sources.push(Value::Object(s));
        }
    }
    Ok(LocalHostMetadata {
        config,
        sources: Value::Array(sources),
        usage,
        settings,
    })
}
