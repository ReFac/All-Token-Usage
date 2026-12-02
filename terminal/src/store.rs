use chrono::{DateTime, SecondsFormat, Utc};
use rust_decimal::Decimal;
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use std::collections::{BTreeMap, HashMap};
use std::{
    env,
    fs::File,
    io,
    io::BufReader,
    path::{Path, PathBuf},
};

const FOUNDATION_EPOCH: f64 = 978_307_200.0;
pub type Stamp = DateTime<Utc>;

pub fn directory() -> io::Result<PathBuf> {
    if let Some(path) = env::var_os("TOKEN_USAGE_DATA_DIR").filter(|value| !value.is_empty()) {
        let path = PathBuf::from(path);
        if let Ok(relative) = path.strip_prefix("~") {
            return Ok(home()?.join(relative));
        }
        return Ok(path);
    }
    if cfg!(target_os = "windows") {
        Ok(env::var_os("LOCALAPPDATA")
            .map(PathBuf::from)
            .unwrap_or(home()?)
            .join("CLI Token Usage"))
    } else if cfg!(target_os = "macos") {
        Ok(home()?.join("Library/Application Support/CLI Token Usage"))
    } else {
        Ok(env::var_os("XDG_DATA_HOME")
            .map(PathBuf::from)
            .unwrap_or(home()?.join(".local/share"))
            .join("cli-token-usage"))
    }
}

pub(crate) fn home() -> io::Result<PathBuf> {
    if cfg!(target_os = "macos")
        && let Some(path) = env::var_os("CFFIXED_USER_HOME").filter(|value| !value.is_empty())
    {
        return Ok(PathBuf::from(path));
    }
    env::home_dir().ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::NotFound,
            "Could not locate the home directory.",
        )
    })
}

pub fn read<T: DeserializeOwned + Default>(root: &Path, name: &str) -> io::Result<T> {
    let file = match File::open(root.join(name)) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(T::default()),
        Err(error) => return Err(error),
    };
    serde_json::from_reader(BufReader::new(file))
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, format!("{name}: {error}")))
}

fn storage_date<'de, D: serde::Deserializer<'de>>(decoder: D) -> Result<Option<Stamp>, D::Error> {
    #[derive(Deserialize)]
    #[serde(untagged)]
    enum Date {
        Seconds(f64),
        Text(String),
    }
    Ok(match Option::<Date>::deserialize(decoder)? {
        Some(Date::Text(value)) => DateTime::parse_from_rfc3339(&value)
            .ok()
            .map(|value| value.to_utc()),
        Some(Date::Seconds(value)) => {
            // The shared cache stores seconds since 2001. Keep microseconds before adding the epoch.
            let seconds = value.floor();
            let micros = ((value - seconds) * 1_000_000.0).round() as i64;
            DateTime::from_timestamp(
                (seconds + FOUNDATION_EPOCH) as i64 + micros / 1_000_000,
                (micros % 1_000_000) as u32 * 1_000,
            )
        }
        None => None,
    })
}

pub fn wire_date(date: Stamp, native: bool, export: bool) -> String {
    let format = if native {
        if export {
            SecondsFormat::Millis
        } else {
            SecondsFormat::Secs
        }
    } else if date.timestamp_subsec_micros() == 0 {
        SecondsFormat::Secs
    } else {
        SecondsFormat::Micros
    };
    date.to_rfc3339_opts(format, true)
}

#[derive(Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Settings {
    language: String,
    provider_order: Option<Vec<String>>,
    source_options: Option<HashMap<String, SourceOption>>,
    #[serde(rename = "hostCLISwitches")]
    host_cli_switches: Option<HashMap<String, HostSwitch>>,
    remote_hosts: Vec<RemoteHost>,
    pub model_usage_columns: Option<Vec<String>>,
}

#[derive(Deserialize)]
struct SourceOption {
    mode: Option<String>,
}

#[derive(Deserialize)]
struct RemoteHost {
    destination: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct HostSwitch {
    usage_enabled: Option<bool>,
}

impl Settings {
    pub fn chinese(&self, native: bool) -> bool {
        self.language == "simplifiedChinese"
            || self.language == "system"
                && (env::var("LANG")
                    .unwrap_or_default()
                    .to_lowercase()
                    .starts_with("zh_cn")
                    || native
                        && env::var("LC_ALL")
                            .unwrap_or_default()
                            .to_lowercase()
                            .starts_with("zh_cn"))
    }

    pub fn hosts(&self) -> impl Iterator<Item = &str> {
        self.remote_hosts.iter().map(|h| h.destination.as_str())
    }

    pub fn has_host(&self, host: &str) -> bool {
        self.remote_hosts
            .iter()
            .any(|entry| entry.destination == host)
    }

    pub fn used(&self, provider: &str, origin: Option<&str>) -> bool {
        let Some(switches) = &self.host_cli_switches else {
            return true;
        };
        let host = origin.map_or_else(|| "local".into(), |host| format!("remote:{host}"));
        switches
            .get(&format!("{host}/{provider}"))
            .and_then(|entry| entry.usage_enabled)
            != Some(false)
    }

    pub fn visible(&self, provider: &str) -> bool {
        self.source_options
            .as_ref()
            .and_then(|options| options.get(provider))
            .and_then(|option| option.mode.as_deref())
            != Some("removed")
    }

    pub fn provider_order(&self) -> impl Iterator<Item = &str> {
        let mut seen = std::collections::HashSet::new();
        self.provider_order
            .iter()
            .flatten()
            .map(String::as_str)
            .chain(crate::providers::ALL.iter().map(|(id, _)| *id))
            .filter(move |id| seen.insert(*id))
    }
}

#[derive(Clone, Default, Deserialize, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Tokens {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub input: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub output: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub total: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cached_input: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cache_write: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reasoning: Option<u64>,
}

impl Tokens {
    pub fn measures(&self) -> [Option<u64>; 8] {
        [
            self.total.or_else(|| self.input?.checked_add(self.output?)),
            self.input,
            self.output,
            self.cached_input,
            self.input
                .zip(self.cached_input)
                .and_then(|(input, hit)| input.checked_sub(hit)),
            self.cache_write,
            self.cached_input
                .zip(self.cache_write)
                .and_then(|(hit, write)| hit.checked_add(write)),
            self.reasoning,
        ]
    }

    pub fn positive(&self) -> bool {
        [
            self.total,
            self.input,
            self.output,
            self.cached_input,
            self.cache_write,
            self.reasoning,
        ]
        .into_iter()
        .flatten()
        .any(|value| value > 0)
    }
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Record {
    #[serde(flatten)]
    pub location: Conversation,
    #[serde(rename = "eventID")]
    pub event_id: String,
    pub tokens: Tokens,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model_vendor: Option<String>,
    #[serde(
        default,
        rename = "timestamp",
        deserialize_with = "storage_date",
        skip_serializing
    )]
    pub stamp: Option<Stamp>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub parent_title: Option<String>,
    #[serde(rename = "agentID", skip_serializing_if = "Option::is_none")]
    pub agent_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub is_automatic_review: Option<bool>,
    #[serde(
        default,
        with = "rust_decimal::serde::float_option",
        rename = "reportedCostUSD",
        skip_serializing_if = "Option::is_none"
    )]
    pub reported_cost_usd: Option<Decimal>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cache_write_long: Option<u64>,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Conversation {
    pub provider: String,
    #[serde(rename = "conversationID")]
    pub id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub origin: Option<String>,
    #[serde(
        rename = "parentConversationID",
        skip_serializing_if = "Option::is_none"
    )]
    pub parent: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub project: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
}

pub type Records = BTreeMap<String, Record>;

#[derive(Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Observations {
    pub inventory: Option<Vec<Inventory>>,
    host_settings: Option<HashMap<String, HostSettings>>,
}

#[derive(Deserialize)]
struct HostSettings {
    #[serde(default)]
    sources: HashMap<String, HostedSource>,
}

#[derive(Deserialize)]
struct HostedSource {
    preference: SourceOption,
}

impl Observations {
    pub fn removed_remotely(&self, host: &str, provider: &str) -> bool {
        self.host_settings
            .as_ref()
            .and_then(|hosts| hosts.get(host))
            .and_then(|host| host.sources.get(provider))
            .and_then(|entry| entry.preference.mode.as_deref())
            == Some("removed")
    }
}
#[derive(Deserialize)]
pub struct Inventory {
    #[serde(default, rename = "timestamp", deserialize_with = "storage_date")]
    pub stamp: Option<Stamp>,
    #[serde(flatten)]
    pub location: Conversation,
}
