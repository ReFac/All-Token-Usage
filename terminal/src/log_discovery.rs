#[path = "log_catalog.rs"]
pub(super) mod catalog;
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::ffi::OsStr;
use std::fs::{self, File};
use std::io::{BufReader, Read};
use std::path::{Path, PathBuf};

pub(super) fn at(home: &Path, value: &str) -> PathBuf {
    home.join(
        value
            .strip_prefix("~/")
            .or_else(|| value.strip_prefix("~\\"))
            .unwrap_or(value),
    )
}

pub(super) fn variable<'a>(env: &'a Value, name: &str) -> Option<&'a str> {
    env[name].as_str().filter(|value| !value.is_empty())
}

fn executable(path: &Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        path.metadata()
            .is_ok_and(|metadata| metadata.is_file() && metadata.permissions().mode() & 0o111 != 0)
    }
    #[cfg(not(unix))]
    path.is_file()
}

fn entries(dir: &Path) -> impl Iterator<Item = fs::DirEntry> {
    fs::read_dir(dir).into_iter().flatten().flatten()
}

fn manifest(dir: &Path) -> Value {
    File::open(dir.join("package.json"))
        .ok()
        .and_then(|file| serde_json::from_reader(BufReader::new(file.take(128 * 1024))).ok())
        .unwrap_or(Value::Null)
}

pub struct InstallationDiscovery<'a> {
    home: &'a Path,
    paths: Vec<PathBuf>,
    applications: Option<HashMap<String, Vec<PathBuf>>>,
    extensions: Option<HashSet<String>>,
    #[cfg(windows)]
    env: &'a Value,
}

impl<'a> InstallationDiscovery<'a> {
    pub fn new(home: &'a Path, env: &'a Value) -> Self {
        let mut paths: Vec<_> =
            std::env::split_paths(OsStr::new(variable(env, "PATH").unwrap_or("")))
                .filter(|p| p.is_absolute())
                .collect();
        paths.extend([".local/bin", ".bun/bin", ".npm-global/bin", "bin"].map(|s| home.join(s)));
        #[cfg(target_os = "macos")]
        paths.extend(["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"].map(PathBuf::from));
        #[cfg(windows)]
        paths.push(at(home, variable(env, "APPDATA").unwrap_or("AppData/Roaming")).join("npm"));
        let mut seen = HashSet::new();
        paths.retain(|p| seen.insert(p.clone()));
        Self {
            home,
            paths,
            applications: None,
            extensions: None,
            #[cfg(windows)]
            env,
        }
    }

    fn command(&self, name: &str) -> Option<PathBuf> {
        for path in &self.paths {
            #[cfg(windows)]
            {
                let extensions = variable(self.env, "PATHEXT").unwrap_or(".COM;.EXE;.BAT;.CMD");
                for suffix in extensions.split(';').filter(|v| {
                    v.starts_with('.') && v.chars().skip(1).all(|c| c.is_ascii_alphanumeric())
                }) {
                    let candidate = path.join(format!("{name}{suffix}"));
                    if executable(&candidate) {
                        return Some(candidate);
                    }
                }
            }
            #[cfg(not(windows))]
            {
                let candidate = path.join(name);
                if executable(&candidate) {
                    return Some(candidate);
                }
            }
        }
        None
    }

    fn every_code(&self) -> bool {
        for command in ["code", "coder"] {
            let Some(path) = self.command(command) else {
                continue;
            };
            if let Some(dir) = path.parent()
                && manifest(&dir.join("node_modules/@just-every/code"))["name"]
                    == "@just-every/code"
            {
                return true;
            }
            if let Ok(path) = fs::canonicalize(path) {
                for parent in path.ancestors().skip(1).take(4) {
                    if parent.ends_with("@just-every/code")
                        && manifest(parent)["name"] == "@just-every/code"
                    {
                        return true;
                    }
                }
            }
        }
        false
    }

    fn extensions(&mut self) -> &HashSet<String> {
        self.extensions.get_or_insert_with(|| {
            let mut found = HashSet::new();
            for dir in [
                ".vscode",
                ".vscode-insiders",
                ".vscode-server",
                ".cursor",
                ".windsurf",
                ".vscode-oss",
            ] {
                for child in entries(&self.home.join(dir).join("extensions")) {
                    let label = child.file_name().to_string_lossy().to_lowercase();
                    if [
                        "github.copilot-chat",
                        "kilocode.kilo-code",
                        "rooveterinaryinc.roo-cline",
                    ]
                    .iter()
                    .any(|id| {
                        label == *id
                            || label
                                .strip_prefix(id)
                                .is_some_and(|rest| rest.starts_with('-'))
                    }) {
                        let metadata = manifest(&child.path());
                        if let (Some(publisher), Some(name)) =
                            (metadata["publisher"].as_str(), metadata["name"].as_str())
                        {
                            let id = format!("{publisher}.{name}").to_lowercase();
                            if label == id
                                || label
                                    .strip_prefix(&id)
                                    .is_some_and(|rest| rest.starts_with('-'))
                            {
                                found.insert(id);
                            }
                        }
                    }
                }
            }
            found
        })
    }

    fn applications(&mut self) -> &HashMap<String, Vec<PathBuf>> {
        self.applications.get_or_insert_with(|| {
            #[cfg(target_os = "macos")]
            let folders = vec![
                self.home.join("Applications"),
                PathBuf::from("/Applications"),
            ];
            #[cfg(windows)]
            let folders = {
                let mut folders = vec![
                    at(
                        self.home,
                        variable(self.env, "LOCALAPPDATA").unwrap_or("AppData/Local"),
                    )
                    .join("Programs"),
                ];
                folders.extend(
                    ["ProgramFiles", "ProgramFiles(x86)"]
                        .into_iter()
                        .filter_map(|key| variable(self.env, key))
                        .map(PathBuf::from)
                        .filter(|p| p.is_absolute()),
                );
                folders
            };
            #[cfg(not(any(windows, target_os = "macos")))]
            let folders: Vec<PathBuf> = Vec::new();
            let mut apps = HashMap::<String, Vec<PathBuf>>::new();
            for dir in folders {
                for child in entries(&dir) {
                    apps.entry(child.file_name().to_string_lossy().to_lowercase())
                        .or_default()
                        .push(child.path());
                }
            }
            apps
        })
    }

    pub fn has(&mut self, name: &str) -> bool {
        if name == "every-code" {
            return self.every_code();
        }
        if catalog::commands(name)
            .iter()
            .any(|cmd| self.command(cmd).is_some())
        {
            return true;
        }
        let extension = match name {
            "copilot-chat" => Some("github.copilot-chat"),
            "kilocode" => Some("kilocode.kilo-code"),
            "roocode" => Some("rooveterinaryinc.roo-cline"),
            _ => None,
        };
        if extension.is_some_and(|id| self.extensions().contains(id)) {
            return true;
        }
        catalog::app_names(name).iter().any(|label| {
            let key = if cfg!(target_os = "macos") {
                format!("{label}.app")
            } else {
                (*label).to_owned()
            }
            .to_lowercase();
            self.applications()
                .get(&key)
                .is_some_and(|apps| apps.iter().any(|app| installed_app(app, label)))
        })
    }
}

#[cfg(target_os = "macos")]
fn installed_app(path: &Path, _: &str) -> bool {
    let contents = path.join("Contents");
    let Some(metadata) = File::open(contents.join("Info.plist"))
        .ok()
        .filter(|f| f.metadata().is_ok_and(|m| m.len() <= 128 * 1024))
        .and_then(|f| plist::Value::from_reader(BufReader::new(f)).ok())
    else {
        return false;
    };
    metadata
        .as_dictionary()
        .and_then(|dict| dict.get("CFBundleExecutable"))
        .and_then(plist::Value::as_string)
        .is_some_and(|name| {
            !name.is_empty()
                && !matches!(name, "." | "..")
                && !name.contains(['/', '\\'])
                && executable(&contents.join("MacOS").join(name))
        })
}

#[cfg(windows)]
fn installed_app(path: &Path, label: &str) -> bool {
    entries(path).any(|file| {
        file.file_name()
            .to_string_lossy()
            .eq_ignore_ascii_case(&format!("{label}.exe"))
            && file.path().is_file()
    })
}

#[cfg(not(any(windows, target_os = "macos")))]
fn installed_app(_: &Path, _: &str) -> bool {
    false
}
