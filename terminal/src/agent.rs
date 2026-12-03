//! Local worker used by desktop adapters, the Terminal and SSH installations.
mod cache;
pub(crate) mod codex_cursor;
mod discovery;

pub(crate) fn enable_cache() {
    cache::enable();
}
mod primary;

use crate::{
    extended, providers, source_database, state, store,
    transcript::{Turn, Usage},
};
use chrono::Utc;
use discovery::Context;
use serde::{
    Serialize, Serializer as _,
    ser::{SerializeMap, SerializeSeq},
};
use serde_json::{Value, json};
use std::borrow::Cow;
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

#[derive(Default, Serialize)]
pub(crate) struct SourceReading {
    pub provider: String,
    pub files: usize,
    pub failures: usize,
    pub detected: bool,
    pub records: Vec<Usage>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub turns: Option<Vec<Turn>>,
    // Primary readers omit missing notes; extended readers expose them as null.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<Option<&'static str>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub quota: Option<Value>,
}

struct Scan<'a> {
    home: &'a Path,
    data: Cow<'a, Path>,
    environment: &'a Value,
    native: bool,
    since: Option<i64>,
    profiles: Value,
}

impl<'a> Scan<'a> {
    fn new(request: &'a Value) -> Result<Self, String> {
        let home = Path::new(request["home"].as_str().ok_or("Missing scan home.")?);
        let data = match request["dataDirectory"].as_str() {
            Some(path) => Cow::Borrowed(Path::new(path)),
            None => Cow::Owned(store::directory().map_err(error)?),
        };
        let profiles = if request["includeManaged"] == true {
            store::read::<Value>(&data, "accounts.json").map_err(error)?
        } else {
            Value::Null
        };
        Ok(Self {
            home,
            data,
            environment: &request["environment"],
            native: request["native"] == true,
            since: request["recentSince"].as_i64(),
            profiles,
        })
    }

    fn primary(
        &self,
        id: &str,
        spec: &Value,
        mut cursor: Option<&mut codex_cursor::Cursor>,
    ) -> SourceReading {
        let mut env = Cow::Borrowed(self.environment);
        if let Some(path) = spec["path"].as_str().filter(|s| !s.is_empty())
            && let Some(key) = path_variable(id)
        {
            env.to_mut()[key] = json!(path);
        }
        let ctx = Context {
            home: self.home,
            env: &env,
            data: &self.data,
            native: self.native,
            recent: self.since.is_some(),
        };
        let read = spec["read"].as_bool().unwrap_or(true);
        let mut reading = primary::one(&ctx, id, self.since, read, cursor.as_deref_mut());
        if self.profiles.is_object() && read {
            primary::include_profiles(&ctx, id, &self.profiles, self.since, &mut reading, cursor);
        }
        reading.note = if read {
            reading.source_note(&env).map(Some)
        } else {
            None
        };
        reading
    }
    fn provider(
        &self,
        id: &str,
        spec: Value,
        cursor: Option<&mut codex_cursor::Cursor>,
    ) -> Result<Option<SourceReading>, String> {
        if is_primary(id) {
            return Ok(Some(self.primary(id, &spec, cursor)));
        }
        // The SQLite reading takes precedence for sources shared with a log reader.
        let request = json!({"home":self.home, "environment":self.environment, "sources":[spec]});
        let database = source_database::scan_extended(&request)
            .map_err(error)?
            .remove(id);
        if database.is_some() {
            return Ok(database);
        }
        Ok(extended::scan_logs(&request).map_err(error)?.remove(id))
    }
}

pub fn scan(request: &Value) -> Result<Value, String> {
    scan_readings(request)?
        .into_iter()
        .map(|(key, row)| {
            serde_json::to_value(row)
                .map(|value| (key, value))
                .map_err(error)
        })
        .collect::<Result<_, _>>()
        .map(Value::Object)
}

pub(crate) fn scan_readings(request: &Value) -> Result<BTreeMap<String, SourceReading>, String> {
    scan_readings_with_cursor(request, None)
}

pub(crate) fn scan_readings_with_cursor(
    request: &Value,
    mut cursor: Option<&mut codex_cursor::Cursor>,
) -> Result<BTreeMap<String, SourceReading>, String> {
    let sources = request["sources"]
        .as_array()
        .ok_or("Missing scan sources.")?;
    let scan = Scan::new(request)?;
    let mut entries = BTreeMap::new();
    for spec in sources {
        if let Some(id) = spec["id"].as_str().filter(|id| is_primary(id)) {
            let checkpoint = if id == "codex" {
                cursor.as_deref_mut()
            } else {
                None
            };
            entries.insert(id.to_owned(), scan.primary(id, spec, checkpoint));
        }
    }
    if sources.iter().any(|s| {
        s["id"]
            .as_str()
            .is_some_and(|id| !primary::IDS.contains(&id))
    }) {
        entries.extend(extended::scan_logs(request).map_err(error)?);
        entries.extend(source_database::scan_extended(request).map_err(error)?);
    }
    Ok(entries)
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
    if command == "protocol" {
        let version = match flags {
            [] => "ATU-WORKER-1",
            ["skills"] => "ATU-SKILLS-2",
            _ => return Err("Run token-usage agent --help.".into()),
        };
        println!("{version}");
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
    let mut out = io::BufWriter::new(io::stdout().lock());
    if command == "inventory" {
        if !flags.is_empty() && flags != ["--provider", "cursor"] {
            return Err("Only Cursor IDE inventory is supported.".into());
        }
        let inventory = inventory(&home, &env, &data);
        if inventory["failures"].as_u64().unwrap_or_default() > 0 {
            return Err("Could not read the Cursor IDE inventory.".into());
        }
        serde_json::to_writer(&mut out, &inventory["inventory"]).map_err(error)?;
    } else {
        let names = match (command, flags) {
            ("batch" | "batch-delta", ids) if !ids.is_empty() => ids.to_vec(),
            ("scan", ["--provider", id]) => vec![*id],
            ("scan", []) => providers::ALL.iter().map(|p| p.0).collect(),
            ("live", [] | ["--sampling"]) => primary::IDS.to_vec(),
            _ => return Err("Run token-usage agent --help.".into()),
        };
        let settings = state::settings(&data).map_err(error)?;
        let mut specs = BTreeMap::new();
        for name in names {
            if !providers::ALL.iter().any(|p| p.0 == name) {
                return Err(format!("Unknown usage provider: {name}"));
            }
            let opts = &settings["sourceOptions"][name];
            let disabled = opts["mode"] == "removed"
                || (command == "live"
                    && settings["hostCLISwitches"][format!("local/{name}")]["usageEnabled"]
                        == false);
            specs.insert(
                name,
                (!disabled).then(|| json!({"id":name,"path":opts["path"]})),
            );
        }
        let sample_period = (command == "live" && flags == ["--sampling"])
            .then(|| crate::live::interval(&settings));
        let since = (command == "live").then(|| {
            let lookback = sample_period
                .map(crate::live::window)
                .unwrap_or(180)
                .max(180);
            Utc::now().timestamp() - lookback as i64
        });
        let req = json!({"home":home,"dataDirectory":data,"environment":env,"includeManaged":env::var_os("TOKEN_USAGE_SKIP_MANAGED").is_none(),"recentSince":since});
        let scanner = Scan::new(&req)?;
        if let Some(seconds) = sample_period {
            write!(&mut out, "{{\"intervalSeconds\":{seconds},\"records\":").map_err(error)?;
        }
        let mut encoder = serde_json::Serializer::new(&mut out);
        // Release each source after writing it. A mixed-provider scan only retains one source's records.
        if matches!(command, "batch" | "batch-delta") {
            let mut cursor = if command == "batch-delta" {
                use std::io::Read;
                let request: Value =
                    serde_json::from_reader(io::stdin().lock().take(8 * 1024 * 1024))
                        .map_err(error)?;
                let mut request = request;
                let force = request["force"] == true;
                let interval =
                    crate::desktop_rpc::quotas::polling_seconds(&settings, "codex", "usageSeconds")
                        .unwrap_or_else(crate::performance::poll_seconds);
                Some(codex_cursor::Cursor::from_checkpoint(
                    request["checkpoint"].take(),
                    force,
                    interval,
                ))
            } else {
                None
            };
            let mut map = encoder.serialize_map(None).map_err(error)?;
            for (name, spec) in specs {
                if let Some(spec) = spec {
                    let checkpoint = if name == "codex" {
                        cursor.as_mut()
                    } else {
                        None
                    };
                    if let Some(row) = scanner.provider(name, spec, checkpoint)? {
                        map.serialize_entry(name, &row).map_err(error)?;
                    }
                } else {
                    map.serialize_entry(name, &json!({"records":[],"failures":0}))
                        .map_err(error)?;
                }
            }
            if let Some(cursor) = cursor {
                map.serialize_entry("codexCheckpoint", &cursor.checkpoint()?)
                    .map_err(error)?;
            }
            SerializeMap::end(map).map_err(error)?;
        } else {
            let single = specs.values().filter(|spec| spec.is_some()).count() == 1;
            let mut rows = specs
                .into_iter()
                .filter_map(|(name, spec)| spec.map(|spec| scanner.provider(name, spec, None)));
            let first = rows.next().transpose()?.flatten();
            if command == "scan"
                && single
                && first
                    .as_ref()
                    .is_some_and(|row| row.records.is_empty() && row.failures > 0)
            {
                return Err("The configured usage source could not be read.".into());
            }
            let mut array = encoder.serialize_seq(None).map_err(error)?;
            for row in std::iter::once(Ok(first)).chain(rows) {
                if let Some(row) = row? {
                    for event in row.records.iter().filter(|event| {
                        command != "live"
                            || (event.tokens.output.is_some()
                                && !event.event.starts_with("cursor-dashboard:"))
                    }) {
                        array.serialize_element(event).map_err(error)?;
                    }
                }
            }
            SerializeSeq::end(array).map_err(error)?;
        }
        if sample_period.is_some() {
            out.write_all(b"}").map_err(error)?;
        }
    }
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
    let mut patch = crate::state::Object::new();
    {
        if let Some(pos) = flags.iter().position(|s| *s == "--polling-provider") {
            let provider = flags[pos + 1];
            let mut fields = json!({});
            for (flag, key) in [
                ("--usage-seconds", "usageSeconds"),
                ("--quota-seconds", "quotaSeconds"),
            ] {
                if let Some(pos) = flags.iter().position(|s| *s == flag) {
                    fields[key] = match flags[pos + 1] {
                        "default" => json!(crate::performance::poll_seconds()),
                        amount => amount
                            .parse::<u32>()
                            .map(|n| json!(n))
                            .unwrap_or(Value::Null),
                    };
                }
            }
            let mut polling = json!({});
            for (id, _) in providers::ALL {
                if provider != *id && provider != "all" {
                    continue;
                }
                let mut entry = fields.clone();
                if provider == "all" && !crate::desktop_rpc::PROVIDER_QUOTA.contains(id) {
                    entry.as_object_mut().unwrap().remove("quotaSeconds");
                }
                if entry.as_object().is_some_and(|o| !o.is_empty()) {
                    polling[*id] = entry;
                }
            }
            patch.insert("polling".into(), polling);
        }
    }
    if let Some(pos) = flags.iter().position(|s| *s == "--live-seconds") {
        patch.insert(
            "liveSpeedSeconds".into(),
            flags[pos + 1]
                .parse::<u64>()
                .map(|value| json!(value))
                .unwrap_or(Value::Null),
        );
    }
    if !patch.is_empty() {
        state::change_settings(root, |s| crate::desktop_rpc::apply(s, &patch))?;
    }
    let host = crate::desktop_rpc::local_host_metadata(root)?;
    let mut value = host.snapshot(root, false)?;
    if flags.contains(&"--refresh") || flags.contains(&"--force-quota") {
        let provider = flags
            .iter()
            .position(|v| *v == "--force-quota")
            .and_then(|index| flags.get(index + 1))
            .copied();
        if crate::scheduler::refresh_local_quotas(root, &value, provider).map_err(error)? {
            value = host.snapshot(root, true)?;
        }
    }
    serde_json::to_writer(io::stdout().lock(), &value).map_err(error)
}
