pub(crate) mod analytics;
mod calendar;
pub(crate) mod hosts;
mod identity;
pub(crate) use identity::{
    CursorSession, cursor_fingerprint, native_accounts, selected_cursor_session,
};
mod metadata;
pub(crate) use metadata::{
    executable as provider_executable, local_host_metadata, profiles as profile_view,
};
pub(crate) mod quotas;
mod sources;
pub(crate) use sources::preference as source_preference;

use crate::{date_bound, providers, report, state};
pub(crate) use metadata::codex_rows as codex_view;
pub(crate) use quotas::stamp as stored_stamp;
use rust_decimal::Decimal;
use rust_decimal::prelude::ToPrimitive;
use serde_json::{Value, json};
use std::collections::HashSet;
use std::io::{self, BufRead, BufWriter, Write};
use std::path::Path;

const LIMIT: usize = 256_000;
pub(crate) const PROVIDER_QUOTA: &[&str] = &[
    "codex",
    "claude",
    "antigravity",
    "grok",
    "cursor",
    "opencode",
    "zcode",
    "kimi",
    "devin",
    "minimax",
    "qoder",
    "qoder-cn",
];
const THEME: &[&str] = &["dark", "light", "system"];
const PERIOD: &[&str] = &["today", "last24h", "week", "month", "all", "custom"];
const SECTIONS: &[&str] = &[
    "activitySummary",
    "usageSummary",
    "subscriptionQuota",
    "dailyActivity",
    "tokenDistribution",
    "providers",
    "dailyUsage",
    "byProject",
    "byModel",
    "cursorAccount",
    "modelCosts",
    "recentConversations",
];

type Validation<T> = Result<T, String>;

pub fn serve(root: &Path) -> io::Result<()> {
    crate::agent::enable_cache();
    let mut stdin = io::stdin().lock();
    let mut stdout = BufWriter::new(io::stdout().lock());
    let mut data = analytics::Data::default();
    let mut live = crate::live::Monitor::default();
    let mut reviews = crate::codex_account::Reviews::default();
    let mut scheduler = crate::scheduler::Scheduler::default();
    let mut buffer = Vec::new();
    while read_line(&mut stdin, &mut buffer, LIMIT)? {
        let request = serde_json::from_slice::<Value>(&buffer);
        let id = request
            .as_ref()
            .ok()
            .and_then(|value| value.get("id"))
            .filter(|id| {
                id.as_u64().is_some_and(|n| n < (1 << 53))
                    || id
                        .as_str()
                        .is_some_and(|id| (1..=100).contains(&id.chars().count()))
            });
        let reply = if buffer.len() > LIMIT {
            json!({"id": null, "error": "The desktop request is too large."})
        } else if let (Ok(request), Some(id)) = (&request, id) {
            let params = request.get("params").and_then(Value::as_object);
            if request.get("params").is_some() && params.is_none() {
                json!({"id": id, "error": "parameters must be an object."})
            } else if request["method"] == "refresh" {
                let result=scheduler.tick(root,&request["params"],false).and_then(|state|{
                    Ok(json!({"scannedAt":quotas::date(&state["scannedAt"]),"remoteStatus":state.get("remoteStatus").cloned().unwrap_or_else(||json!({})), "revision":analytics::file_revisions(root)?}))
                });
                match result {
                    Ok(v) => json!({"id":id,"result":v}),
                    Err(err) => json!({"id":id,"error":report::safe(&err)}),
                }
            } else if request["method"] == "settings" {
                let response = if let Some(patch) = params.and_then(|value| value.get("patch")) {
                    object(patch, "settings patch")
                        .and_then(|patch| state::change_settings(root, |store| apply(store, patch)))
                } else {
                    state::settings(root).map_err(|error| error.to_string())
                };
                match response {
                    Ok(result) => json!({"id": id, "result": result}),
                    Err(error) => json!({"id": id, "error": report::safe(&error)}),
                }
            } else if request["method"] == "accounts"
                && matches!(
                    request["params"]["action"].as_str(),
                    Some("planStatus" | "planConfigure")
                )
            {
                match crate::plans::request(root, &request["params"], false) {
                    Ok(result) => json!({"id":id,"result":result}),
                    Err(error) => json!({"id":id,"error":report::safe(&error.to_string())}),
                }
            } else if request["method"] == "accounts"
                && matches!(
                    request["params"]["action"].as_str(),
                    None | Some("add" | "remove" | "list" | "use" | "alias")
                )
            {
                match crate::profiles::desktop(root, &request["params"]) {
                    Ok(result) => json!({"id":id,"result":result}),
                    Err(error) => json!({"id":id,"error":report::safe(&error.to_string())}),
                }
            } else if request["method"] == "accounts" && request["params"]["action"] == "login" {
                match crate::profiles::desktop_login(root, &request["params"]) {
                    Ok(result) => json!({"id":id,"result":result}),
                    Err(error) => json!({"id":id,"error":report::safe(&error.to_string())}),
                }
            } else if request["method"] == "reset" {
                match reviews.handle(root, &request["params"], false) {
                    Ok(result) => json!({"id":id,"result":result}),
                    Err(error) => json!({"id":id,"error":report::safe(&error.to_string())}),
                }
            } else if request["method"] == "liveSpeed" {
                match live.read(root, &mut data, &request["params"]) {
                    Ok(result) => json!({"id":id,"result":result}),
                    Err(error) => json!({"id":id,"error":report::safe(&error.to_string())}),
                }
            } else if request["method"] == "skills" {
                let result = serde_json::from_value(request["params"].clone())
                    .map_err(|error| -> Box<dyn std::error::Error> { error.into() })
                    .and_then(|input| crate::skills::request(root, input));
                match result {
                    Ok(result) => json!({"id": id, "result": result}),
                    Err(error) => json!({"id": id, "error": report::safe(&error.to_string())}),
                }
            } else if matches!(
                request["method"].as_str(),
                Some(
                    "conversations"
                        | "tray"
                        | "snapshot"
                        | "trayStatus"
                        | "sources"
                        | "hostSettings"
                        | "remotePolling"
                        | "ssh"
                        | "cursor"
                        | "accounts"
                        | "quota"
                        | "transfer"
                        | "pricing"
                )
            ) {
                let params =
                    params.map_or_else(|| json!({}), |fields| Value::Object(fields.clone()));
                let result = read_desktop(root, &mut data, &mut scheduler, request, &params);
                match result {
                    Ok(value) => json!({"id":id, "result":value}),
                    Err(error) => json!({"id":id, "error":report::safe(&error)}),
                }
            } else {
                json!({"id":id, "error":"Unknown desktop operation."})
            }
        } else {
            json!({"id": null, "error": "Invalid desktop request identity."})
        };
        serde_json::to_writer(&mut stdout, &reply)?;
        stdout.write_all(b"\n")?;
        stdout.flush()?;
    }
    Ok(())
}

pub(crate) fn store_revision(root: &Path) -> Validation<Value> {
    analytics::file_revisions(root)
}
pub(crate) fn cli_sources(root: &Path) -> Validation<Value> {
    let mut data = analytics::Data::default();
    data.update(root)?;
    sources::list(root, &data)
}

pub(crate) fn cached_quotas(
    root: &Path,
    config: &Value,
    provider: Option<&str>,
) -> Validation<Value> {
    let settings: crate::store::Settings =
        serde_json::from_value(config.clone()).map_err(|e| e.to_string())?;
    let order = settings.provider_order().collect::<Vec<_>>();
    metadata::snapshot(
        root,
        config,
        &json!({"provider":provider}),
        metadata::SourceView {
            counts: &analytics::Counts::new(),
            sources: json!([]),
            order: &order,
            revision: "",
        },
        metadata::View::Quota,
    )
}

fn read_desktop(
    root: &Path,
    data: &mut analytics::Data,
    scheduler: &mut crate::scheduler::Scheduler,
    request: &Value,
    params: &Value,
) -> Validation<Value> {
    match request["method"].as_str() {
        Some("accounts") => return Err("Invalid account action.".into()),
        Some("quota") => {
            if let Some(id) = params.get("provider").filter(|v| !v.is_null()) {
                choice(id, PROVIDER_QUOTA, "quota provider")?;
            }
            if params
                .get("refresh")
                .map(|v| boolean(v, "quota refresh"))
                .transpose()?
                .unwrap_or(false)
            {
                scheduler.tick(root,&json!({"provider":params["provider"],"kind":"quota","origin":"local","force":true}),false)?;
            }
            let config = state::settings(root).map_err(|e| e.to_string())?;
            let settings: crate::store::Settings =
                serde_json::from_value(config.clone()).map_err(|e| e.to_string())?;
            let order = settings.provider_order().collect::<Vec<_>>();
            return metadata::snapshot(
                root,
                &config,
                params,
                metadata::SourceView {
                    counts: &analytics::Counts::new(),
                    sources: json!([]),
                    order: &order,
                    revision: "",
                },
                metadata::View::Quota,
            );
        }
        Some(action @ ("hostSettings" | "remotePolling")) => {
            return hosts::fetch(root, params, action == "remotePolling");
        }
        Some("sources") => match params
            .get("action")
            .and_then(Value::as_str)
            .unwrap_or("list")
        {
            "list" => {
                data.update(root)?;
                return sources::list(root, data);
            }
            "cursorHook" => {
                if params["provider"] != "cursor" {
                    return Err("This hook is available for Cursor.".into());
                }
                let enabled =
                    crate::extended::cursor_setting(params["value"].as_str().unwrap_or("status"))
                        .map_err(|e| e.to_string())?;
                return Ok(json!({"enabled":enabled}));
            }
            "hook" => {
                let provider = params["provider"]
                    .as_str()
                    .filter(|id| providers::ALL.iter().any(|(item, _)| item == id))
                    .ok_or("Invalid provider.")?;
                let action = params
                    .get("value")
                    .map(|v| choice(v, &["status", "enable", "disable"], "hook action"))
                    .transpose()?
                    .unwrap_or("status");
                return crate::source_hooks::local(root, provider, action);
            }
            action => {
                let path = params
                    .get("path")
                    .or_else(|| params.get("value"))
                    .filter(|v| !v.is_null())
                    .map(|v| v.as_str().ok_or("Invalid source path."))
                    .transpose()?;
                return Ok(
                    json!({"settings":source_preference(root,params["provider"].as_str().ok_or("Invalid provider.")?,action,path)?}),
                );
            }
        },
        Some("cursor") => {
            let action = params
                .get("action")
                .map(|v| choice(v, &["list", "refresh"], "Cursor usage action"))
                .transpose()?
                .unwrap_or("list");
            let imported = params
                .get("imported")
                .map(|v| boolean(v, "Cursor export"))
                .transpose()?
                .unwrap_or(false);
            return crate::cursor_billing::report_for(root, action == "list", imported, None);
        }
        Some("ssh") => {
            if params["action"] == "scan" && params["host"].is_null() {
                let state = scheduler.tick(
                    root,
                    &json!({"kind":"usage","provider":params["provider"],"pricing":false}),
                    false,
                )?;
                return Ok(
                    json!({"scannedAt":quotas::date(&state["scannedAt"]),"remoteStatus":state.get("remoteStatus").cloned().unwrap_or_else(||json!({})), "revision":analytics::file_revisions(root)?}),
                );
            }
            return crate::ssh::desktop(root, params);
        }
        Some("transfer") => {
            if params["action"] == "export" {
                data.update(root)?;
                return data.export(params);
            }
            if params["action"] != "import" {
                return Err("Invalid transfer action.".into());
            }
            let path =
                sources::absolute_path(params["path"].as_str().ok_or("Choose an import file.")?)?;
            let provider = params
                .get("provider")
                .filter(|v| !v.is_null())
                .map(|v| v.as_str().ok_or("Invalid provider."))
                .transpose()?;
            return crate::import::file(root, &path, provider, false)
                .map_err(|err| err.to_string());
        }
        Some("pricing") => {
            let action = params
                .get("action")
                .map(|v| choice(v, &["list", "refresh"], "pricing action"))
                .transpose()?
                .unwrap_or("list");
            return crate::price_catalog::catalog(root, action == "refresh")
                .map_err(|e| e.to_string());
        }
        _ => {}
    }
    if request["method"] == "trayStatus" {
        let settings = state::settings(root).map_err(|error| error.to_string())?;
        let label = settings["menuBarOptions"]["label"].as_str();
        let value = if settings["showMenuBar"] == false || label == Some("iconOnly") {
            Value::Null
        } else if matches!(label, Some("tokensToday" | "spendToday" | "spendTotal")) {
            data.update(root)?;
            data.read("trayLabel", &Value::Null)?
        } else {
            let remote = settings["hostViewOrigins"]["menuPlans"]
                .as_str()
                .is_some_and(|s| s != "local");
            let sources = if remote {
                data.update(root)?;
                sources::list(root, data)?
            } else {
                json!([])
            };
            return metadata::snapshot(
                root,
                &settings,
                params,
                metadata::SourceView {
                    counts: data.counts(),
                    sources,
                    order: &[],
                    revision: "",
                },
                metadata::View::Tray,
            );
        };
        return Ok(json!({"settings":settings,"trayLabel":value}));
    }
    data.update(root)?;
    match request["method"].as_str() {
        Some("conversations") => data.read("conversations", params),
        Some("tray") => data.read("tray", params),
        _ => {
            let content = params
                .get("content")
                .map(|value| {
                    choice(
                        value,
                        &["analytics", "speed", "management"],
                        "snapshot content",
                    )
                })
                .transpose()?
                .unwrap_or("analytics");
            let mut fields = if content == "management" {
                json!({})
            } else {
                data.read(
                    if content == "speed" {
                        "speed"
                    } else {
                        "analytics"
                    },
                    params,
                )?
            };
            let order: Vec<_> = data.settings().provider_order().collect();
            let mut metadata = metadata::snapshot(
                root,
                data.config(),
                params,
                metadata::SourceView {
                    counts: data.counts(),
                    sources: sources::list(root, data)?,
                    order: &order,
                    revision: &data.revision(),
                },
                metadata::View::Dashboard,
            )?;
            let fields = fields
                .as_object_mut()
                .ok_or("Invalid analytics response.")?;
            if let Some(Value::Array(values)) = fields.remove("providerUsage") {
                let mut usage: std::collections::HashMap<_, _> = values
                    .into_iter()
                    .filter_map(|mut row| {
                        Some((row["provider"].as_str()?.to_owned(), row["usage"].take()))
                    })
                    .collect();
                if let Some(providers) = metadata["providers"].as_array_mut() {
                    for provider in providers {
                        if let Some(value) =
                            provider["id"].as_str().and_then(|name| usage.remove(name))
                        {
                            provider["usage"] = value;
                        }
                    }
                }
            }
            if matches!(
                data.config()["menuBarOptions"]["label"].as_str(),
                Some("tokensToday" | "spendToday" | "spendTotal")
            ) {
                metadata["trayLabel"] = data.read("trayLabel", &Value::Null)?;
            }
            metadata
                .as_object_mut()
                .ok_or("Invalid provider metadata.")?
                .append(fields);
            Ok(metadata)
        }
    }
}

fn read_line(reader: &mut impl BufRead, buffer: &mut Vec<u8>, limit: usize) -> io::Result<bool> {
    buffer.clear();
    let mut seen = false;
    loop {
        let chunk = reader.fill_buf()?;
        if chunk.is_empty() {
            return Ok(seen);
        }
        seen = true;
        let end = chunk.iter().position(|byte| *byte == b'\n');
        let length = end.map_or(chunk.len(), |index| index + 1);
        let retained = length.min((limit + 1).saturating_sub(buffer.len()));
        buffer.extend_from_slice(&chunk[..retained]);
        reader.consume(length);
        if end.is_some() {
            return Ok(true);
        }
    }
}

fn invalid(name: &str) -> String {
    format!("Invalid {name}.")
}

fn object<'a>(value: &'a Value, name: &str) -> Validation<&'a state::Object> {
    value
        .as_object()
        .ok_or_else(|| format!("{name} must be an object."))
}

fn choice<'a>(value: &'a Value, choices: &[&str], name: &str) -> Validation<&'a str> {
    value
        .as_str()
        .filter(|value| choices.contains(value))
        .ok_or_else(|| invalid(name))
}

fn boolean(value: &Value, name: &str) -> Validation<bool> {
    value
        .as_bool()
        .ok_or_else(|| format!("{name} must be a boolean."))
}

fn integers(value: &Value, min: u64, max: u64, name: &str) -> Validation<u64> {
    value
        .as_u64()
        .filter(|number| (min..=max).contains(number))
        .ok_or_else(|| format!("{name} must be between {min} and {max}."))
}

fn id_list(value: &Value, choices: &[&str], name: &str) -> Validation<Value> {
    if !value.is_null() {
        let fields = value
            .as_array()
            .filter(|fields| fields.len() <= choices.len())
            .ok_or_else(|| invalid(name))?;
        let mut seen = HashSet::new();
        for field in fields {
            if !seen.insert(choice(field, choices, name)?) {
                return Err(format!("{name} must be distinct."));
            }
        }
    }
    Ok(value.clone())
}

pub(crate) fn origin(value: &Value) -> Validation<&str> {
    use std::sync::LazyLock;
    static HOST: LazyLock<regex::Regex> = LazyLock::new(|| {
        regex::Regex::new(
            r"^(?:[A-Za-z0-9_.-]+@)?(?:[A-Za-z0-9][A-Za-z0-9_.-]*|\[[0-9a-fA-F:]+\])$",
        )
        .unwrap()
    });
    value
        .as_str()
        .filter(|value| {
            matches!(*value, "all" | "local")
                || value
                    .strip_prefix("remote:")
                    .is_some_and(|address| address.len() <= 255 && HOST.is_match(address))
        })
        .ok_or_else(|| invalid("host"))
}

fn set_calendar(store: &mut state::Object, key: &str, value: &Value) -> Validation<()> {
    integers(value, 3, 12, "Activity calendar months")?;
    if key == "calendarMonths"
        && !store
            .get("menuCalendarMonths")
            .and_then(Value::as_u64)
            .is_some_and(|value| (3..=12).contains(&value))
    {
        let prior = store
            .get(key)
            .and_then(Value::as_u64)
            .filter(|value| (3..=12).contains(value))
            .unwrap_or(5);
        if value.as_u64() != Some(prior) {
            store.insert("menuCalendarMonths".into(), json!(prior));
        }
    }
    store.insert(key.into(), value.clone());
    Ok(())
}

pub(crate) fn apply(store: &mut state::Object, patch: &state::Object) -> Validation<()> {
    let providers: Vec<_> = providers::ALL.iter().map(|(id, _)| *id).collect();
    for (field, value) in patch {
        let edited = match field.as_str() {
            "showMenuBar"
            | "showDock"
            | "refreshPricesAutomatically"
            | "installUpdatesAutomatically" => json!(boolean(value, field)?),
            "language" => json!(choice(
                value,
                &["english", "simplifiedChinese", "system"],
                field
            )?),
            "theme" | "menuTheme" | "sidebarTheme" | "widgetTheme" => {
                json!(choice(value, THEME, "theme")?)
            }
            "surfaceAppearance" => {
                let mut fields = state::merged(store, field, state::Object::new());
                for (surface, material) in object(value, "materials")? {
                    choice(
                        &json!(surface),
                        &["app", "menu", "widgets", "sidebar"],
                        "surface",
                    )?;
                    fields.insert(
                        surface.clone(),
                        json!(choice(
                            material,
                            &["standard", "glass", "clearGlass"],
                            "material"
                        )?),
                    );
                }
                Value::Object(fields)
            }
            "logoStyle" => json!(choice(value, &["official", "monochrome"], field)?),
            "appIcon" => json!(choice(value, &["dark", "light"], field)?),
            "calendarMonths" | "menuCalendarMonths" => {
                set_calendar(store, field, value)?;
                continue;
            }
            "modelUsageColumns" => id_list(value, report::MODEL_SORT, "model columns")?,
            "providerOrder" => id_list(value, &providers, "provider order")?,
            "claudeSwitchPreference" => json!(choice(value, &["ask", "nextLaunch"], field)?),
            "menuBarOptions" => Value::Object(menu(store, value, &providers)?),
            "liveSpeedSeconds" => {
                json!(integers(&seconds(value)?, 15, 60, "Live output interval")?)
            }
            "polling" => Value::Object(polling(store, value, &providers)?),
            "dashboardOptions" => Value::Object(layout(store, value)?),
            "dashboardFilters" => Value::Object(filters(store, value)?),
            "hostViewOrigins" | "quotaAccountHostPreferences" => {
                Value::Object(host_views(store, field, value)?)
            }
            "hostCLISwitches" => host_switches(store, value, &providers)?,
            "updateManifestURL" => {
                if !value.is_null() {
                    let address = value
                        .as_str()
                        .filter(|value| {
                            value.len() <= 4_096 && !value.chars().any(char::is_control)
                        })
                        .and_then(|raw| url::Url::parse(raw).ok())
                        .ok_or("Use an HTTPS update URL.")?;
                    if address.scheme() != "https"
                        || address.host().is_none()
                        || !address.username().is_empty()
                        || address.password().is_some()
                    {
                        return Err("Use an HTTPS update URL.".into());
                    }
                }
                value.clone()
            }
            _ => return Err("Unknown desktop setting.".into()),
        };
        store.insert(field.clone(), edited);
    }
    Ok(())
}

fn menu(store: &state::Object, patch: &Value, providers: &[&str]) -> Validation<state::Object> {
    let mut menu = state::merged(store, "menuBarOptions", state::menu_defaults());
    for (field, value) in object(patch, "menu options")? {
        let value = match field.as_str() {
            "label" => json!(choice(
                value,
                &[
                    "iconOnly",
                    "tokensToday",
                    "spendToday",
                    "spendTotal",
                    "quota"
                ],
                field
            )?),
            "density" => json!(choice(value, &["compact", "detailed"], field)?),
            "measure" => json!(choice(value, &["used", "remaining"], field)?),
            "quotaWindowPreference" => json!(choice(value, &["fiveHour", "other"], field)?),
            "order" => json!(choice(
                value,
                &["configured", "mostUsed", "nearestReset", "name"],
                field
            )?),
            "menuTab" => json!(choice(value, &["plans", "tokens"], field)?),
            "tokenTrend" => json!(choice(
                value,
                &["day", "last24h", "week", "month", "total"],
                field
            )?),
            "textLayout" => json!(choice(value, &["single", "double"], field)?),
            "showPlanQuota" => {
                let enabled = boolean(value, field)?;
                let old = menu.get(field).and_then(Value::as_bool).unwrap_or(true);
                if old != enabled && menu.get("showStatusQuota").is_none_or(Value::is_null) {
                    menu.insert("showStatusQuota".into(), json!(old));
                }
                json!(enabled)
            }
            "showStatusQuota" | "showMultipleAccountLabels" | "showLiveSpeed" => {
                json!(boolean(value, field)?)
            }
            "customOrder" | "visibleProviders" => id_list(value, providers, field)?,
            "statusQuotaProviders" => id_list(value, PROVIDER_QUOTA, field)?,
            "tokenHost" => json!(origin(value)?),
            "tokenDisplay" => {
                let keys = ["cards", "heatmap", "trend", "models"];
                let mut sections = state::merged(
                    &menu,
                    field,
                    keys.into_iter()
                        .map(|name| (name.into(), json!(true)))
                        .collect(),
                );
                for (section, visible) in object(value, "menu token sections")? {
                    choice(&json!(section), &keys, "menu section")?;
                    sections.insert(section.clone(), json!(boolean(visible, section)?));
                }
                Value::Object(sections)
            }
            _ => return Err("Unknown menu option.".into()),
        };
        menu.insert(field.clone(), value);
    }
    Ok(menu)
}

fn seconds(value: &Value) -> Validation<Value> {
    let Some(text) = value.as_str() else {
        return Ok(value.clone());
    };
    let text = text.trim().to_ascii_lowercase();
    if text == "off" {
        return Ok(Value::Null);
    }
    if text == "default" {
        return Ok(json!(900));
    }
    static QUOTED: std::sync::LazyLock<regex::Regex> = std::sync::LazyLock::new(|| {
        regex::Regex::new(r#"^([0-9]+)\s*["'“”″＂‘’′＇]\s*([0-9]+)["'“”″＂‘’′＇]?$"#).unwrap()
    });
    static MINUTES: std::sync::LazyLock<regex::Regex> = std::sync::LazyLock::new(|| {
        regex::Regex::new(r"^(?:[0-9]+(?:\.[0-9]+)?|\.[0-9]+)$").unwrap()
    });
    let seconds = if let Some(parts) = QUOTED.captures(&text) {
        parts[1]
            .parse::<u64>()
            .ok()
            .zip(parts[2].parse::<u64>().ok())
            .filter(|(_, seconds)| *seconds < 60)
            .and_then(|(minutes, seconds)| minutes.checked_mul(60)?.checked_add(seconds))
            .map(Decimal::from)
    } else if MINUTES.is_match(&text) {
        Decimal::from_str_exact(&text)
            .ok()
            .and_then(|value| value.checked_mul(Decimal::from(60)))
    } else {
        None
    };
    seconds
        .filter(|seconds| (Decimal::from(15)..=Decimal::from(86_400)).contains(seconds))
        .and_then(|seconds| {
            seconds
                .round_dp_with_strategy(0, rust_decimal::RoundingStrategy::MidpointAwayFromZero)
                .to_u64()
        })
        .map(|seconds| json!(seconds))
        .ok_or_else(|| invalid("polling interval"))
}

fn polling(store: &state::Object, patch: &Value, providers: &[&str]) -> Validation<state::Object> {
    let mut polling = state::merged(store, "polling", state::Object::new());
    for (provider, value) in object(patch, "polling")? {
        let targets = if provider == "all" {
            providers
        } else {
            if !providers.contains(&provider.as_str()) {
                return Err(invalid("provider"));
            }
            std::slice::from_ref(
                &providers[providers.iter().position(|id| *id == provider).unwrap()],
            )
        };
        for &provider in targets {
            let initial = if polling.contains_key(provider) {
                Value::Null
            } else {
                json!(900)
            };
            let mut fields = state::merged(
                &polling,
                provider,
                [
                    ("usageSeconds".into(), initial.clone()),
                    ("quotaSeconds".into(), initial.clone()),
                ]
                .into_iter()
                .collect(),
            );
            for (field, value) in object(value, "polling interval")? {
                choice(
                    &json!(field),
                    &["usageSeconds", "quotaSeconds"],
                    "polling kind",
                )?;
                let amount = seconds(value)?;
                if !amount.is_null() {
                    integers(&amount, 15, 86_400, "Polling seconds")?;
                }
                fields.insert(field.clone(), amount);
            }
            polling.insert(provider.into(), Value::Object(fields));
        }
    }
    Ok(polling)
}

fn layout(store: &state::Object, patch: &Value) -> Validation<state::Object> {
    let mut layout = state::merged(
        store,
        "dashboardOptions",
        [("enabled".into(), json!(false))].into_iter().collect(),
    );
    for (field, value) in object(patch, "dashboard options")? {
        let edited = match field.as_str() {
            "enabled" => json!(boolean(value, field)?),
            "overall" | "provider" => {
                let mut section = state::merged(&layout, field, json!({
                    "sectionOrder": [], "hiddenSections": [], "density": "comfortable", "columns": "automatic"
                }).as_object().unwrap().clone());
                for (key, change) in object(value, "dashboard layout")? {
                    let edited = match key.as_str() {
                        "sectionOrder" | "hiddenSections" => {
                            if change.is_null() {
                                json!([])
                            } else {
                                id_list(change, SECTIONS, key)?
                            }
                        }
                        "density" => json!(choice(change, &["compact", "comfortable"], key)?),
                        "columns" => {
                            json!(choice(change, &["automatic", "single", "double"], key)?)
                        }
                        "sectionWidths" => {
                            let mut widths = state::merged(&section, key, state::Object::new());
                            for (id, width) in object(change, "section widths")? {
                                if !SECTIONS.contains(&id.as_str()) {
                                    return Err(invalid("dashboard section"));
                                }
                                if width.is_null() {
                                    widths.remove(id);
                                } else {
                                    widths.insert(
                                        id.clone(),
                                        json!(choice(width, &["half", "full"], "section width")?),
                                    );
                                }
                            }
                            Value::Object(widths)
                        }
                        _ => return Err("Invalid dashboard layout field.".into()),
                    };
                    section.insert(key.clone(), edited);
                }
                Value::Object(section)
            }
            _ => return Err("Unknown dashboard option.".into()),
        };
        layout.insert(field.clone(), edited);
    }
    Ok(layout)
}

fn filters(store: &state::Object, patch: &Value) -> Validation<state::Object> {
    let patch = object(patch, "dashboard filters")?;
    if patch.keys().any(|key| {
        !["window", "period", "origin", "from", "until", "customRange"].contains(&key.as_str())
    }) {
        return Err(invalid("dashboard filter"));
    }
    let mut filters = state::merged(
        store,
        "dashboardFilters",
        [
            ("window".into(), json!("all")),
            ("origin".into(), json!("all")),
        ]
        .into_iter()
        .collect(),
    );
    if let Some(period) = patch.get("window").or_else(|| patch.get("period")) {
        filters.insert("window".into(), json!(choice(period, PERIOD, "period")?));
    }
    if let Some(host) = patch.get("origin") {
        filters.insert("origin".into(), json!(origin(host)?));
    }
    if patch.contains_key("from") || patch.contains_key("until") {
        let bound = |key| {
            patch
                .get(key)
                .and_then(Value::as_str)
                .ok_or_else(|| "Choose both dates for a custom range.".to_owned())
                .and_then(|raw| date_bound(raw).map_err(|error| error.to_string()))
        };
        let start = bound("from")?;
        let end = bound("until")?;
        if start >= end {
            return Err("The start date must precede the end date.".into());
        }
        let seconds = (start.timestamp_millis() - 978_307_200_000) as f64 / 1_000.0;
        filters.insert("customRange".into(), json!({"start": seconds, "duration": (end - start).num_milliseconds() as f64 / 1_000.0}));
    }
    if let Some(period) = patch.get("customRange") {
        if period.is_null() {
            filters.remove("customRange");
        } else {
            object(period, "custom range")?;
            let start = period["start"]
                .as_f64()
                .filter(|value| (-3_100_000_000.0..=253_000_000_000.0).contains(value));
            let duration = period["duration"]
                .as_f64()
                .filter(|value| *value > 0.0 && *value <= 3_153_600_000.0);
            if start.is_none() || duration.is_none() {
                return Err(invalid("custom range"));
            }
            filters.insert(
                "customRange".into(),
                json!({"start": period["start"], "duration": period["duration"]}),
            );
        }
    }
    Ok(filters)
}

fn host_views(store: &state::Object, kind: &str, patch: &Value) -> Validation<state::Object> {
    let mut fields = state::merged(store, kind, state::Object::new());
    let hosts = store.get("remoteHosts").and_then(Value::as_array);
    for (field, value) in object(patch, kind)? {
        let host = origin(value)?;
        if let Some(destination) = host.strip_prefix("remote:")
            && !hosts.is_some_and(|rows| rows.iter().any(|row| row["destination"] == destination))
        {
            return Err("Choose a configured SSH host.".into());
        }
        if kind == "hostViewOrigins" {
            choice(
                &json!(field),
                &["settings", "menuPlans", "widgets"],
                "host selection surface",
            )?;
        } else {
            let valid = field.split_once(':').is_some_and(|(provider, id)| {
                provider
                    .bytes()
                    .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-')
                    && !provider.is_empty()
                    && id.len() == 64
                    && id
                        .bytes()
                        .all(|byte| byte.is_ascii_hexdigit() && !byte.is_ascii_uppercase())
            });
            if !valid || host == "all" {
                return Err("Choose a configured host for this account.".into());
            }
        }
        fields.insert(field.clone(), value.clone());
    }
    Ok(fields)
}

fn host_switches(store: &state::Object, patch: &Value, providers: &[&str]) -> Validation<Value> {
    let mut saved = state::merged(store, "hostCLISwitches", state::Object::new());
    for (address, changes) in object(patch, "host CLI switches")? {
        let (host, provider) = address
            .split_once('/')
            .ok_or_else(|| invalid("host CLI switch"))?;
        if origin(&json!(host))? == "all" || !providers.contains(&provider) {
            return Err(invalid("specific host and provider"));
        }
        let mut fields = state::merged(&saved, address, state::Object::new());
        for (field, enabled) in object(changes, "CLI switches")? {
            choice(
                &json!(field),
                &["usageEnabled", "quotaVisible"],
                "CLI switch",
            )?;
            if boolean(enabled, field)? {
                fields.remove(field);
            } else {
                fields.insert(field.clone(), json!(false));
            }
        }
        if fields.is_empty() {
            saved.remove(address);
        } else {
            saved.insert(address.clone(), Value::Object(fields));
        }
    }
    Ok(if saved.is_empty() {
        Value::Null
    } else {
        Value::Object(saved)
    })
}
