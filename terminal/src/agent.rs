//! Local worker used by desktop adapters, the Terminal and SSH installations.
mod cache;
mod discovery;

pub(crate) fn enable_cache() {
    cache::enable();
}
mod primary;

use crate::{extended, providers, source_database, state, store};
use chrono::Utc;
use discovery::Context;
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::env;
use std::ffi::OsString;
use std::io::{self, Write};
use std::path::Path;

fn error(e: impl std::fmt::Display) -> String {
    e.to_string()
}
fn path_variable(id: &str) -> Option<&'static str> {
    Some(match id {
        "codex" => "CODEX_HOME",
        "claude" => "CLAUDE_CONFIG_DIR",
        "cursor" => "CURSOR_USER_DATA_DIR",
        "grok" => "GROK_HOME",
        "antigravity" => "ANTIGRAVITY_CLI_DIR",
        "opencode" => "OPENCODE_DB",
        "kimi" => "TOKEN_USAGE_KIMI_SOURCE_PATH",
        "zcode" => "ZCODE_SESSION_DB_PATH",
        _ => return None,
    })
}

pub(crate) fn is_primary(id: &str) -> bool {
    primary::IDS.contains(&id)
}

pub fn scan(request: &Value) -> Result<Value, String> {
    let home = Path::new(request["home"].as_str().ok_or("Missing scan home.")?);
    let default_data;
    let data = match request["dataDirectory"].as_str() {
        Some(path) => Path::new(path),
        None => {
            default_data = store::directory().map_err(error)?;
            &default_data
        }
    };
    let sources = request["sources"]
        .as_array()
        .ok_or("Missing scan sources.")?;
    let profiles = if request["includeManaged"] == true {
        store::read::<Value>(data, "accounts.json").map_err(error)?
    } else {
        Value::Null
    };
    let mut entries = BTreeMap::new();
    let since = request["recentSince"].as_i64();
    for spec in sources {
        let Some(id) = spec["id"].as_str().filter(|id| primary::IDS.contains(id)) else {
            continue;
        };
        let mut env = request["environment"].clone();
        if let Some(path) = spec["path"].as_str().filter(|s| !s.is_empty())
            && let Some(key) = path_variable(id)
        {
            env[key] = json!(path);
        }
        let ctx = Context {
            home,
            env: &env,
            data,
            native: request["native"] == true,
            recent: since.is_some(),
        };
        let read = spec["read"].as_bool().unwrap_or(true);
        let mut reading = primary::one(&ctx, id, since, read);
        if profiles.is_object() && read {
            primary::include_profiles(&ctx, id, &profiles, since, &mut reading);
        }
        let note = read.then(|| reading.source_note(id, &env)).flatten();
        let mut row = serde_json::to_value(reading).map_err(error)?;
        if let Some(note) = note {
            row["note"] = json!(note);
        }
        row["provider"] = json!(id);
        entries.insert(id.to_owned(), row);
    }
    if sources.iter().any(|s| {
        s["id"]
            .as_str()
            .is_some_and(|id| !primary::IDS.contains(&id))
    }) {
        for (name, reading) in extended::scan_logs(request).map_err(error)? {
            entries.insert(name, serde_json::to_value(reading).map_err(error)?);
        }
        if let Value::Object(rows) = source_database::scan_extended(request).map_err(error)? {
            entries.extend(rows);
        }
    }
    Ok(Value::Object(entries.into_iter().collect()))
}

pub(crate) fn inventory(home: &Path, env: &Value, data: &Path) -> Value {
    Context {
        home,
        env,
        data,
        native: false,
        recent: false,
    }
    .inventory()
}

pub(crate) fn process_environment() -> Value {
    // Pass location/policy selectors to readers. Provider credentials are never serialized into worker requests.
    let values = env::vars_os()
        .filter_map(|(k, v)| {
            let k = k.into_string().ok()?;
            if k.ends_with("_HOME")
                || k.ends_with("_DIR")
                || k.ends_with("_PATH")
                || k.ends_with("_DB")
                || k == "PATH"
                || k == "PATHEXT"
                || matches!(
                    k.as_str(),
                    "APPDATA"
                        | "LOCALAPPDATA"
                        | "TOKENTRACKER_DEEPAI_CODE_USERDATA"
                        | "TOKENTRACKER_KILOCODE_ROOTS"
                        | "QODER_LOG_ROOT"
                        | "QODER_CN_LOG_ROOT"
                        | "GOOSE_PATH_ROOT"
                        | "OPENSQUILLA_PROFILE"
                        | "TOKENTRACKER_TRAE_CN_USAGE"
                        | "TOKEN_USAGE_READ_DOTENV"
                        | "TOKENTRACKER_DISABLE_ANTIGRAVITY_QUOTA"
                )
            {
                Some((k, Value::String(v.into_string().ok()?)))
            } else {
                None
            }
        })
        .collect();
    Value::Object(values)
}

pub fn cli(args: &[OsString]) -> Result<(), String> {
    let args = args
        .iter()
        .map(|s| s.to_str().ok_or("Invalid worker argument."))
        .collect::<Result<Vec<_>, _>>()?;
    let (command, flags) = args
        .split_first()
        .map(|(a, b)| (*a, b))
        .unwrap_or(("help", &[]));
    if ["help", "--help", "-h"].contains(&command)
        || flags.contains(&"--help")
        || flags.contains(&"-h")
    {
        let mut topics = vec![OsString::from("help"), OsString::from("agent")];
        if command == "help" {
            topics.extend(flags.iter().map(OsString::from));
        } else if command != "--help" && command != "-h" {
            topics.push(OsString::from(command));
        }
        let settings = store::directory()
            .ok()
            .and_then(|root| store::read::<store::Settings>(&root, "settings.json").ok())
            .unwrap_or_default();
        return crate::help::display(&topics, settings.chinese(cfg!(target_os = "macos")))
            .map_err(error);
    }
    if command == "protocol" && flags.is_empty() {
        println!("ATU-WORKER-1");
        return Ok(());
    }
    if command == "protocol" && flags == ["skills"] {
        println!("ATU-SKILLS-2");
        return Ok(());
    }
    let data = store::directory().map_err(error)?;
    if command == "skills" && flags.is_empty() {
        use std::io::Read;
        let request = serde_json::from_reader(io::stdin().lock().take(256_000)).map_err(error)?;
        let response = match crate::skills::local_request(&data, request) {
            Ok(result) => json!({"result":result}),
            Err(err) => json!({"error":crate::report::safe(&err.to_string())}),
        };
        return serde_json::to_writer(io::stdout().lock(), &response).map_err(error);
    }
    if command == "metadata" {
        return metadata(&data, flags);
    }
    let home = store::home().map_err(error)?;
    let env = process_environment();
    let output = if command == "inventory" {
        if !flags.is_empty() && flags != ["--provider", "cursor"] {
            return Err("Only Cursor IDE inventory is supported.".into());
        }
        let ctx = Context {
            home: &home,
            env: &env,
            data: &data,
            native: false,
            recent: false,
        };
        let mut inventory = ctx.inventory();
        if inventory["failures"].as_u64().unwrap_or_default() > 0 {
            return Err("Could not read the Cursor IDE inventory.".into());
        }
        inventory["inventory"].take()
    } else {
        let names = match (command, flags) {
            ("batch", ids) if !ids.is_empty() => ids.to_vec(),
            ("scan", ["--provider", id]) => vec![*id],
            ("scan", []) => providers::ALL.iter().map(|p| p.0).collect(),
            ("live", []) => primary::IDS.to_vec(),
            _ => return Err("Run token-usage agent --help.".into()),
        };
        let settings = state::settings(&data).map_err(error)?;
        let mut specs = Vec::new();
        let mut output = json!({});
        for name in names {
            if !providers::ALL.iter().any(|p| p.0 == name) {
                return Err(format!("Unknown usage provider: {name}"));
            }
            let opts = &settings["sourceOptions"][name];
            if opts["mode"] == "removed"
                || (command == "live"
                    && settings["hostCLISwitches"][format!("local/{name}")]["usageEnabled"]
                        == false)
            {
                output[name] = json!({"records":[],"failures":0});
                continue;
            }
            specs.push(json!({"id":name,"path":opts["path"]}));
        }
        let since = (command == "live").then(|| Utc::now().timestamp() - 180);
        let req = json!({"home":home,"dataDirectory":data,"environment":env,"sources":specs,"includeManaged":env::var_os("TOKEN_USAGE_SKIP_MANAGED").is_none(),"recentSince":since});
        if let Value::Object(rows) = scan(&req)? {
            output.as_object_mut().unwrap().extend(rows);
        }
        if command == "batch" {
            output
        } else {
            let mut all = Vec::new();
            for row in output.as_object_mut().unwrap().values_mut() {
                if let Value::Array(events) = row["records"].take() {
                    all.extend(events.into_iter().filter(|event| {
                        command != "live"
                            || (!event["tokens"]["output"].is_null()
                                && !event["eventID"]
                                    .as_str()
                                    .unwrap_or("")
                                    .starts_with("cursor-dashboard:"))
                    }));
                }
                if command == "scan"
                    && specs.len() == 1
                    && row["failures"].as_u64().unwrap_or_default() > 0
                    && all.is_empty()
                {
                    return Err("The configured usage source could not be read.".into());
                }
            }
            Value::Array(all)
        }
    };
    let mut out = io::BufWriter::new(io::stdout().lock());
    serde_json::to_writer(&mut out, &output).map_err(error)?;
    out.flush().map_err(error)
}

fn metadata(root: &Path, flags: &[&str]) -> Result<(), String> {
    let args: Vec<_> = std::iter::once("metadata")
        .chain(flags.iter().copied())
        .map(str::to_owned)
        .collect();
    if !crate::ssh::valid_args(&args) {
        return Err("Invalid remote metadata options.".into());
    }
    {
        if let Some(pos) = flags.iter().position(|s| *s == "--polling-provider") {
            let provider = flags[pos + 1];
            let mut fields = json!({});
            for (flag, key) in [
                ("--usage-seconds", "usageSeconds"),
                ("--quota-seconds", "quotaSeconds"),
            ] {
                if let Some(pos) = flags.iter().position(|s| *s == flag) {
                    fields[key] = flags[pos + 1]
                        .parse::<u32>()
                        .map(|n| json!(n))
                        .unwrap_or(Value::Null);
                }
            }
            let mut polling = json!({});
            for (id, _) in providers::ALL {
                if provider != *id && provider != "all" {
                    continue;
                }
                let mut entry = fields.clone();
                if provider == "all"
                    && ![
                        "codex",
                        "claude",
                        "cursor",
                        "grok",
                        "antigravity",
                        "kimi",
                        "zcode",
                        "opencode",
                        "minimax",
                        "devin",
                        "qoder",
                        "qoder-cn",
                    ]
                    .contains(id)
                {
                    entry.as_object_mut().unwrap().remove("quotaSeconds");
                }
                if entry.as_object().is_some_and(|o| !o.is_empty()) {
                    polling[*id] = entry;
                }
            }
            let patch = json!({"polling":polling});
            state::change_settings(root, |s| {
                crate::desktop_rpc::apply(s, patch.as_object().unwrap())
            })?;
        }
    }
    if flags.contains(&"--refresh") || flags.contains(&"--force-quota") {
        let provider = flags
            .iter()
            .position(|v| *v == "--force-quota")
            .and_then(|index| flags.get(index + 1))
            .copied();
        crate::scheduler::refresh_local_quotas(root, provider).map_err(error)?;
    }
    let value = crate::desktop_rpc::local_host_metadata(root)?;
    serde_json::to_writer(io::stdout().lock(), &value).map_err(error)
}
