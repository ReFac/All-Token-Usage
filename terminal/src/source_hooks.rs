//! Manage user-enabled lifecycle notifications and their existing ownership receipts.
mod files;
mod formats;
use crate::{state::Object, store};
use files::Change;
use ring::digest::{SHA256, digest};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
};

pub type Result<T> = std::result::Result<T, String>;
pub const PROVIDERS: &[&str] = &[
    "claude",
    "codex",
    "acode",
    "gemini",
    "opencode",
    "openclaw",
    "every-code",
    "codebuddy",
    "workbuddy",
    "workbuddy-ai",
    "grok",
    "omp",
];
const ID: &str = "clis-token-usage";
const MARKER: &str = "Managed by clis-token-usage";
#[derive(Deserialize)]
pub struct Request {
    home: PathBuf,
    #[serde(default)]
    environment: HashMap<String, String>,
    id: String,
    hook: String,
    #[serde(default)]
    launcher: Option<Vec<String>>,
    path: Option<PathBuf>,
}
impl Request {
    fn path(&self, raw: &Path) -> PathBuf {
        let raw = raw.to_string_lossy();
        if raw == "~" {
            self.home.clone()
        } else if let Some(rest) = raw.strip_prefix("~/").or_else(|| raw.strip_prefix("~\\")) {
            self.home.join(rest)
        } else {
            self.home.join(Path::new(raw.as_ref()))
        }
    }
    fn env_path(&self, key: &str, default: impl AsRef<Path>) -> PathBuf {
        self.environment
            .get(key)
            .filter(|x| !x.is_empty())
            .map_or_else(
                || self.path(default.as_ref()),
                |value| self.path(Path::new(value)),
            )
    }
    fn folder(&self, root: PathBuf, source: Option<&str>) -> PathBuf {
        let Some(path) = self.path.as_deref().map(|p| self.path(p)) else {
            return root;
        };
        if !path.is_dir()
            && (path.exists()
                || matches!(
                    path.extension().and_then(|e| e.to_str()),
                    Some("json" | "jsonl" | "toml" | "log" | "db" | "sqlite" | "js" | "ts")
                ))
        {
            return root;
        }
        if source.is_some() && path.file_name().and_then(|n| n.to_str()) == source {
            path.parent().unwrap_or(&path).into()
        } else {
            path
        }
    }
    fn settings_path(&self) -> PathBuf {
        let id = self.id.as_str();
        let specified = self.path.as_deref().map(|p| self.path(p));
        let direct = |file: &str| {
            specified
                .as_ref()
                .filter(|p| p.file_name().is_some_and(|n| n == file) && !p.is_dir())
                .cloned()
        };
        let json_file = "settings.json";
        let toml_file = "config.toml";
        let (root, file, source) = match id {
            "claude" => (
                self.env_path("CLAUDE_CONFIG_DIR", ".claude"),
                json_file,
                "projects",
            ),
            "gemini" => {
                let default = self.env_path("GEMINI_CLI_HOME", &self.home).join(".gemini");
                (self.env_path("GEMINI_HOME", default), json_file, "tmp")
            }
            "codebuddy" => (
                self.env_path(
                    "CODEBUDDY_CONFIG_DIR",
                    self.env_path("CODEBUDDY_HOME", ".codebuddy"),
                ),
                json_file,
                "projects",
            ),
            "workbuddy" => (
                self.env_path("WORKBUDDY_HOME", ".workbuddy"),
                json_file,
                "projects",
            ),
            "workbuddy-ai" => (
                self.env_path("WORKBUDDY_AI_HOME", ".workbuddy-ai"),
                json_file,
                "projects",
            ),
            "codex" => (self.env_path("CODEX_HOME", ".codex"), toml_file, "sessions"),
            "acode" => (
                self.env_path("TOKENTRACKER_ACODE_HOME", ".acode"),
                toml_file,
                "sessions",
            ),
            "every-code" => (self.env_path("CODE_HOME", ".code"), toml_file, "sessions"),
            "grok" => {
                let file = format!("99-{ID}.json");
                let root = self.folder(self.env_path("GROK_HOME", ".grok"), Some("sessions"));
                return direct(&file).unwrap_or_else(|| {
                    if root.ends_with("hooks") {
                        root.join(&file)
                    } else {
                        root.join("hooks").join(&file)
                    }
                });
            }
            "opencode" => {
                let file = format!("{ID}.js");
                let root = self.folder(
                    self.env_path(
                        "OPENCODE_CONFIG_DIR",
                        self.env_path("XDG_CONFIG_HOME", ".config").join("opencode"),
                    ),
                    None,
                );
                return direct(&file).unwrap_or_else(|| {
                    if root.ends_with("plugin") || root.ends_with("plugins") {
                        return root.join(&file);
                    }
                    let alt = root.join("plugin");
                    let current = root.join("plugins");
                    if alt.join(&file).exists() || alt.is_dir() && !current.exists() {
                        alt.join(&file)
                    } else {
                        current.join(&file)
                    }
                });
            }
            "omp" => {
                let file = format!("{ID}-notify.ts");
                let mut default = self
                    .env_path("OMP_HOME", self.env_path("PI_CONFIG_DIR", ".omp"))
                    .join("agent");
                if !self.home.join(".pi").is_dir() {
                    default = self.env_path("PI_CODING_AGENT_DIR", &default);
                }
                let root = self.folder(
                    self.env_path(
                        "TOKENTRACKER_OMP_AGENT_DIR",
                        self.env_path("OMP_CODING_AGENT_DIR", default),
                    ),
                    Some("sessions"),
                );
                return direct(&file).unwrap_or_else(|| {
                    if root.ends_with("extensions") {
                        root.join(&file)
                    } else {
                        root.join("extensions").join(&file)
                    }
                });
            }
            _ => {
                let root = self.env_path("OPENCLAW_STATE_DIR", ".openclaw");
                return if self.path.is_some() {
                    direct("openclaw.json")
                        .unwrap_or_else(|| self.folder(root, None).join("openclaw.json"))
                } else {
                    self.env_path("OPENCLAW_CONFIG_PATH", root.join("openclaw.json"))
                };
            }
        };
        direct(file).unwrap_or_else(|| self.folder(root, Some(source)).join(file))
    }
    fn data_root(&self) -> PathBuf {
        #[cfg(target_os = "macos")]
        let default = self
            .home
            .join("Library/Application Support/CLI Token Usage");
        #[cfg(target_os = "windows")]
        let default = self
            .env_path("LOCALAPPDATA", &self.home)
            .join("CLI Token Usage");
        #[cfg(not(any(target_os = "macos", target_os = "windows")))]
        let default = self
            .env_path("XDG_DATA_HOME", ".local/share")
            .join("cli-token-usage");
        self.env_path("TOKEN_USAGE_DATA_DIR", default)
    }
}

fn valid_argv(argv: &[String]) -> Result<()> {
    if argv.is_empty()
        || argv
            .iter()
            .any(|a| a.is_empty() || a.contains(['\0', '\r', '\n']))
    {
        return Err("The hook launcher must be a nonempty command and argument list.".into());
    }
    if cfg!(windows)
        && Path::new(&argv[0])
            .extension()
            .and_then(|s| s.to_str())
            .is_some_and(|s| s.eq_ignore_ascii_case("bat") || s.eq_ignore_ascii_case("cmd"))
    {
        return Err("A Windows hook requires an executable launcher.".into());
    }
    Ok(())
}

pub fn request(req: Request) -> Result<Value> {
    let name = &req.id;
    if !["status", "enable", "disable", "notify"].contains(&req.hook.as_str()) {
        return Err("Unsupported source hook action.".into());
    }
    if !PROVIDERS.contains(&name.as_str()) {
        if req.hook == "notify" {
            return Err("Unsupported source hook.".into());
        }
        return Ok(
            json!({"provider":name,"enabled":false,"status":"unsupported","message":"This source uses passive collection."}),
        );
    }
    if req.hook == "notify" {
        files::signal(
            &req.data_root()
                .join("HookNotifications")
                .join(format!("{name}.stamp")),
        )?;
        return Ok(json!({}));
    }
    let path = req.settings_path();
    let mut response = json!({"provider":name,"path":path});
    let update = || -> Result<(bool, Option<&'static str>)> {
        let absolute = std::path::absolute(&path).map_err(|e| e.to_string())?;
        #[cfg(unix)]
        let bytes = {
            use std::os::unix::ffi::OsStrExt;
            absolute.as_os_str().as_bytes()
        };
        #[cfg(not(unix))]
        let key = absolute.to_string_lossy();
        #[cfg(not(unix))]
        let bytes = key.as_bytes();
        let hash = digest(&SHA256, bytes);
        let key: String = hash.as_ref()[..12]
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        let directory = req.data_root().join("HookOwners");
        let _lock = if req.hook == "status" {
            None
        } else {
            Some(files::lock(&directory)?)
        };
        let owner = directory.join(format!("{name}-{key}.json"));
        let original = files::read(&owner)?;
        let mut receipt = files::object(original.as_deref())?;
        let old: Option<Vec<String>> = receipt
            .get("launcher")
            .map(|v| serde_json::from_value(v.clone()))
            .transpose()
            .map_err(|_| "Invalid hook ownership receipt.")?;
        if let Some(argv) = old.as_deref() {
            valid_argv(argv)?;
        }
        let argv = if req.hook == "enable" {
            let argv = req.launcher.as_deref().ok_or("Missing hook launcher.")?;
            valid_argv(argv)?;
            Some(argv)
        } else {
            None
        };
        let (enabled, warning, mut changes) =
            formats::plan(name, &path, &req.hook, old.as_deref(), argv, &mut receipt)?;
        if req.hook != "status" {
            let updated = argv.map(|args| {
                receipt.insert("launcher".into(), json!(args));
                files::dump(&receipt)
            });
            let receipt_change = Change::new(&owner, original, updated);
            if req.hook == "enable" {
                changes.insert(0, receipt_change)
            } else {
                changes.push(receipt_change)
            }
            files::commit(&changes)?;
        }
        Ok((enabled, warning))
    };
    match update() {
        Ok((enabled, warning)) => {
            response["enabled"] = json!(enabled);
            response["status"] = json!(if enabled { "enabled" } else { "disabled" });
            if let Some(warning) = warning {
                response["message"] = json!(warning);
            }
        }
        Err(error) => {
            response["enabled"] = json!(false);
            response["status"] = json!("conflict");
            response["message"] = json!(error);
        }
    }
    Ok(response)
}

pub fn local(root: &Path, provider: &str, action: &str) -> Result<Value> {
    if action == "enable" && std::env::var_os("APPIMAGE").is_some() {
        return Err("Install the Ubuntu DEB to use persistent provider hooks.".into());
    }
    if action == "notify" {
        if !PROVIDERS.contains(&provider) {
            return Err("Unsupported source hook.".into());
        }
        files::signal(
            &root
                .join("HookNotifications")
                .join(format!("{provider}.stamp")),
        )?;
        return Ok(json!({}));
    }
    let mut environment: HashMap<_, _> = std::env::vars_os()
        .filter_map(|(k, v)| Some((k.into_string().ok()?, v.into_string().ok()?)))
        .collect();
    environment.insert(
        "TOKEN_USAGE_DATA_DIR".into(),
        root.to_string_lossy().into_owned(),
    );
    let path = crate::state::settings(root).map_err(|e| e.to_string())?["sourceOptions"][provider]
        ["path"]
        .as_str()
        .map(PathBuf::from);
    let program = std::env::current_exe().map_err(|e| e.to_string())?;
    request(Request {
        home: store::home().map_err(|e| e.to_string())?,
        environment,
        id: provider.into(),
        hook: action.into(),
        path,
        launcher: Some(vec![
            program.to_string_lossy().into_owned(),
            "sources".into(),
            "notify".into(),
            provider.into(),
        ]),
    })
}

pub fn cli(root: &Path, args: &[std::ffi::OsString], native: bool) -> Result<()> {
    let name = args
        .get(1)
        .and_then(|s| s.to_str())
        .and_then(crate::providers::identify)
        .ok_or("Specify a supported provider.")?;
    if args[0] == "notify" {
        local(root, name, "notify")?;
        println!("{{}}");
        return Ok(());
    }
    let mut options = args[2..].iter().filter(|s| *s != "--json");
    let action = options
        .next()
        .and_then(|s| s.to_str())
        .filter(|s| matches!(*s, "status" | "enable" | "disable"))
        .ok_or("Choose status, enable or disable.")?;
    if options.next().is_some() {
        return Err("Unexpected source hook arguments.".into());
    }
    let value = local(root, name, action)?;
    let status = value["status"].as_str().unwrap_or_default();
    if args.iter().any(|s| s == "--json") {
        println!("{value}");
    } else if let Some(message) = value["message"].as_str() {
        if native {
            println!("{status} · {message}");
        } else {
            println!("{message}");
        }
    } else {
        println!("{status}");
    }
    Ok(())
}
