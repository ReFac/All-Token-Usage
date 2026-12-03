use super::{EXTENDED_IDS, columns, open, read_extended};
use crate::{agent::SourceReading, extended::InstallationDiscovery};
use serde_json::Value;
use std::collections::{BTreeMap, HashSet};
use std::ffi::OsStr;
use std::io;
use std::path::{Path, PathBuf};

pub(super) fn at(home: &Path, path: &str) -> PathBuf {
    home.join(
        path.strip_prefix("~/")
            .or_else(|| path.strip_prefix("~\\"))
            .unwrap_or(path),
    )
}
pub(super) struct Roots<'a> {
    pub home: &'a Path,
    pub env: &'a Value,
    pub platform: &'a str,
    pub data: PathBuf,
    pub desktop: PathBuf,
    local: PathBuf,
}
impl<'a> Roots<'a> {
    fn new(home: &'a Path, env: &'a Value, platform: &'a str) -> Self {
        let p = |key: &str, default: &str| {
            at(
                home,
                env[key]
                    .as_str()
                    .filter(|s| !s.is_empty())
                    .unwrap_or(default),
            )
        };
        Self {
            home,
            env,
            platform,
            data: p("XDG_DATA_HOME", ".local/share"),
            desktop: match platform {
                "win32" => p("APPDATA", "AppData/Roaming"),
                "darwin" => home.join("Library/Application Support"),
                _ => p("XDG_CONFIG_HOME", ".config"),
            },
            local: p("LOCALAPPDATA", "AppData/Local"),
        }
    }
    pub fn var(&self, key: &str) -> Option<&str> {
        self.env[key].as_str().filter(|s| !s.is_empty())
    }
    pub fn path(&self, key: &str, default: PathBuf) -> PathBuf {
        self.var(key).map(|s| at(self.home, s)).unwrap_or(default)
    }
}
pub(super) fn entries(path: &Path) -> Vec<PathBuf> {
    let mut list: Vec<_> = std::fs::read_dir(path)
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path())
        .collect();
    list.sort();
    list
}
pub(super) fn walk(root: &Path, depth: usize, mut found: impl FnMut(&Path)) {
    let mut queue = vec![(root.to_owned(), 0)];
    while let Some((dir, level)) = queue.pop() {
        for path in entries(&dir) {
            let Ok(meta) = std::fs::symlink_metadata(&path) else {
                continue;
            };
            if meta.is_dir() {
                if level < depth {
                    queue.push((path, level + 1));
                }
            } else if meta.is_file() || path.is_file() {
                found(&path);
            }
        }
    }
}
fn basename(path: &Path) -> &str {
    path.file_name().and_then(OsStr::to_str).unwrap_or("")
}
fn kiro_paths(root: &Path, out: &mut Vec<PathBuf>) {
    for file in entries(&root.join("cli")) {
        let stem = file.file_stem().and_then(OsStr::to_str).unwrap_or("");
        if file.extension() == Some(OsStr::new("json"))
            && stem.len() == 36
            && stem.bytes().enumerate().all(|(i, b)| {
                if [8, 13, 18, 23].contains(&i) {
                    b == b'-'
                } else {
                    b.is_ascii_hexdigit()
                }
            })
        {
            out.push(file);
        }
    }
    for parent in entries(root).into_iter().filter(|p| p.is_dir()) {
        for session in entries(&parent)
            .into_iter()
            .filter(|p| basename(p).starts_with("sess_"))
        {
            out.push(session.join("messages.jsonl"));
        }
    }
}
fn targets(roots: &Roots, name: &str, override_path: Option<&Path>) -> Vec<PathBuf> {
    let home = roots.home;
    let d = &roots.desktop;
    let data = &roots.data;
    if let Some(file) = override_path.filter(|p| p.is_file()) {
        return vec![file.to_owned()];
    }
    let mut files = Vec::new();
    if matches!(name, "kilocode" | "roocode") {
        if let Some(root) = override_path {
            walk(root, usize::MAX, |p| {
                if basename(p) == "ui_messages.json" {
                    files.push(p.to_owned());
                }
            });
            return files;
        }
        let ext = if name == "kilocode" {
            "kilocode.kilo-code"
        } else {
            "rooveterinaryinc.roo-cline"
        };
        let apps = if let Some(paths) = roots
            .var("TOKENTRACKER_KILOCODE_ROOTS")
            .filter(|_| name == "kilocode")
        {
            std::env::split_paths(paths)
                .filter(|p| !p.as_os_str().is_empty())
                .map(|p| at(home, &p.to_string_lossy()))
                .collect()
        } else {
            [
                "Code",
                "Code - Insiders",
                "Cursor",
                "CodeBuddy",
                "Windsurf",
                "VSCodium",
                "Trae",
                "Trae CN",
            ]
            .map(|s| d.join(s))
            .to_vec()
        };
        for app in apps {
            for task in entries(&app.join("User/globalStorage").join(ext).join("tasks")) {
                files.push(task.join("ui_messages.json"));
            }
        }
        return files;
    }
    if name == "copilot-chat" {
        let dirs = if let Some(root) = override_path {
            vec![root.to_owned()]
        } else {
            if let Some(path) = roots.var("COPILOT_OTEL_FILE_EXPORTER_PATH") {
                files.push(at(home, path));
            }
            vec![
                roots
                    .path("COPILOT_HOME", home.join(".copilot"))
                    .join("otel"),
                home.join(".copilot-otel"),
            ]
        };
        for dir in dirs {
            walk(&dir, usize::MAX, |p| {
                if p.extension() == Some(OsStr::new("jsonl")) {
                    files.push(p.to_owned());
                }
            });
        }
        return files;
    }
    if let Some(root) = override_path {
        for ext in ["db", "sqlite", "sqlite3"] {
            files.extend(
                entries(root)
                    .into_iter()
                    .filter(|p| p.extension() == Some(OsStr::new(ext))),
            );
        }
        if name == "kiro" {
            kiro_paths(root, &mut files);
        }
        return files;
    }
    match name {
        "hermes" => files.push(
            roots
                .path("HERMES_HOME", home.join(".hermes"))
                .join("state.db"),
        ),
        "opensquilla" => {
            if let Some(p) = roots.var("TOKENTRACKER_OPENSQUILLA_DB") {
                files.push(at(home, p));
            } else if let Some(p) = roots.var("OPENSQUILLA_GATEWAY_STATE_DIR") {
                files.push(at(home, p).join("sessions.db"));
            } else if let Some(p) = roots.var("OPENSQUILLA_STATE_DIR") {
                files.push(at(home, p).join("state/sessions.db"));
            } else if roots.var("OPENSQUILLA_HOME").is_some()
                || roots.var("OPENSQUILLA_PROFILE").is_some()
            {
                let profile = roots.var("OPENSQUILLA_PROFILE").unwrap_or("default");
                if profile.len() <= 64
                    && profile
                        .bytes()
                        .next()
                        .is_some_and(|c| c.is_ascii_alphanumeric())
                    && profile
                        .bytes()
                        .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
                {
                    files.push(
                        roots
                            .path("OPENSQUILLA_HOME", home.join(".opensquilla/profiles"))
                            .join(profile)
                            .join("state/sessions.db"),
                    );
                }
            } else {
                files.extend([
                    home.join(".opensquilla/state/sessions.db"),
                    d.join("@opensquilla/desktop-electron/opensquilla/state/sessions.db"),
                ]);
            }
        }
        "copilot" => {
            let base = roots.path("COPILOT_HOME", home.join(".copilot"));
            files.extend([
                roots.path(
                    "TOKENTRACKER_COPILOT_SESSION_STORE_DB",
                    base.join("session-store.db"),
                ),
                roots.path("TOKENTRACKER_COPILOT_APP_DB", base.join("data.db")),
            ]);
        }
        "kilo-cli" => files.push(roots.path(
            "KILO_DB",
            if roots.platform == "win32" { d } else { data }.join("kilo/kilo.db"),
        )),
        "mimo" => files.push(roots.path("TOKENTRACKER_MIMO_DB", data.join("mimocode/mimocode.db"))),
        "dumate" => walk(
            &roots.path(
                "TOKENTRACKER_DUMATE_HOME",
                d.join("qianfan-desktop-app/qianfan_desk_xdg"),
            ),
            usize::MAX,
            |p| {
                if p.ends_with("data/opencode/opencode.db") {
                    files.push(p.to_owned());
                }
            },
        ),
        "qoder" | "qoder-cn" => {
            let (prefix, app) = if name == "qoder" {
                ("QODER", "Qoder")
            } else {
                ("QODER_CN", "QoderCN")
            };
            files.push(
                roots.path(
                    &format!("{prefix}_DB_PATH"),
                    roots
                        .path(&format!("{prefix}_HOME"), d.join(app))
                        .join("SharedClientCache/cache/db/local.db"),
                ),
            );
        }
        "zed" => files.push(roots.path(
            "TOKENTRACKER_ZED_DB",
            match roots.platform {
                "win32" => roots.local.join("Zed/threads/threads.db"),
                "darwin" => d.join("Zed/threads/threads.db"),
                _ => data.join("zed/threads/threads.db"),
            },
        )),
        "goose" => {
            let path = roots
                .var("GOOSE_PATH_ROOT")
                .map(|p| at(home, p).join("data/sessions/sessions.db"))
                .unwrap_or_else(|| d.join("goose/sessions/sessions.db"));
            files.push(roots.path("TOKENTRACKER_GOOSE_DB", path));
            if roots.var("TOKENTRACKER_GOOSE_DB").is_none()
                && roots.var("GOOSE_PATH_ROOT").is_none()
            {
                files.extend([
                    data.join("goose/sessions/sessions.db"),
                    data.join("Block/goose/sessions/sessions.db"),
                ]);
            }
        }
        "unsloth" => files.push(
            roots.path(
                "TOKENTRACKER_UNSLOTH_DB",
                roots
                    .path("UNSLOTH_STUDIO_HOME", home.join(".unsloth/studio"))
                    .join("studio.db"),
            ),
        ),
        "anythingllm" => files.push(roots.path(
            "TOKENTRACKER_ANYTHINGLLM_DB",
            d.join("anythingllm-desktop/storage/anythingllm.db"),
        )),
        "devin" => {
            files.push(roots.path("TOKENTRACKER_DEVIN_DB", data.join("devin/cli/sessions.db")))
        }
        "claude-science" => {
            if let Some(p) = roots.var("CLAUDE_SCIENCE_DB_PATH") {
                files.push(at(home, p));
            } else {
                let root = roots.path("CLAUDE_SCIENCE_HOME", home.join(".claude-science"));
                for name in ["operon-cli.db", "operon.db"] {
                    files.push(root.join(name));
                    files.extend(
                        entries(&root.join("orgs"))
                            .into_iter()
                            .map(|p| p.join(name)),
                    );
                }
            }
        }
        "kiro" => {
            let root = match roots.platform {
                "win32" => &roots.local,
                "darwin" => d,
                _ => data,
            };
            files.extend([
                roots.path(
                    "KIRO_DB_PATH",
                    d.join("Kiro/User/globalStorage/kiro.kiroagent/dev_data/devdata.sqlite"),
                ),
                roots.path("KIRO_CLI_DB_PATH", root.join("kiro-cli/data.sqlite3")),
            ]);
            kiro_paths(
                &roots.path("KIRO_HOME", home.join(".kiro")).join("sessions"),
                &mut files,
            );
        }
        _ => {}
    }
    files
}
fn wsl_home(roots: &Roots) -> Option<PathBuf> {
    if let Some(p) = roots.var("TOKEN_USAGE_WSL_HOME") {
        return Path::new(p).is_absolute().then(|| p.into());
    }
    let distro = roots.var("TOKEN_USAGE_WSL_DISTRO")?;
    let user = roots.var("TOKEN_USAGE_WSL_USER")?;
    let valid = |s: &str, max: usize, distro: bool| {
        s.len() <= max
            && s.bytes()
                .next()
                .is_some_and(|c| c.is_ascii_alphanumeric() || (!distro && c == b'_'))
            && s.bytes().all(|c| {
                c.is_ascii_alphanumeric()
                    || matches!(c, b'.' | b'-' | b'_')
                    || (distro && c == b' ')
            })
    };
    if !valid(distro, 80, true) || !valid(user, 64, false) {
        return None;
    }
    Some(
        PathBuf::from(format!("//wsl$/{distro}")).join(if user == "root" {
            "root".into()
        } else {
            format!("home/{user}")
        }),
    )
}
fn files(roots: &Roots, name: &str, override_path: Option<&Path>) -> Vec<PathBuf> {
    let mut paths = targets(roots, name, override_path);
    if roots.platform == "win32"
        && override_path.is_none()
        && matches!(
            name,
            "devin"
                | "claude-science"
                | "kiro"
                | "hermes"
                | "opensquilla"
                | "copilot"
                | "copilot-chat"
                | "goose"
        )
        && let Some(wsl) = wsl_home(roots)
    {
        paths.extend(targets(
            &Roots::new(&wsl, &Value::Null, "linux"),
            name,
            None,
        ));
    }
    let mut seen = HashSet::new();
    paths.retain(|p| p.is_file() && p.canonicalize().is_ok_and(|k| seen.insert(k)));
    paths
}
pub fn scan_extended(data: &Value) -> io::Result<BTreeMap<String, SourceReading>> {
    let home = Path::new(
        data["home"]
            .as_str()
            .ok_or_else(|| io::Error::other("Missing home directory"))?,
    );
    let platform = data["platform"].as_str().unwrap_or(if cfg!(windows) {
        "win32"
    } else if cfg!(target_os = "macos") {
        "darwin"
    } else {
        "linux"
    });
    let roots = Roots::new(home, &data["environment"], platform);
    let mut discovery = InstallationDiscovery::new(home, roots.env);
    let mut result = BTreeMap::new();
    for spec in data["sources"]
        .as_array()
        .ok_or_else(|| io::Error::other("Missing source list"))?
    {
        let Some(name) = spec["id"].as_str() else {
            continue;
        };
        if matches!(name, "trae" | "trae-cn") {
            let name = if name == "trae" { "trae" } else { "trae-cn" };
            result.insert(
                name.into(),
                super::trae::scan(name, &roots, spec, &mut discovery),
            );
            continue;
        }
        if !EXTENDED_IDS.contains(&name) && name != "kiro" {
            continue;
        }
        let override_path = spec["path"]
            .as_str()
            .filter(|s| !s.is_empty())
            .map(|s| at(home, s));
        let reading = spec["read"].as_bool().unwrap_or(true);
        let installed_only = spec["installedOnly"].as_bool() == Some(true);
        let paths = if reading || !installed_only {
            files(&roots, name, override_path.as_deref())
        } else {
            vec![]
        };
        let mut seen = HashSet::new();
        let mut records = Vec::new();
        let mut failures = 0;
        if reading {
            for path in &paths {
                match read_extended(name, path) {
                    Ok(rows) => {
                        for row in rows {
                            if seen.insert((row.thread.clone(), row.event.clone())) {
                                records.push(row);
                            }
                        }
                    }
                    Err(_) => failures += 1,
                }
            }
        }
        if matches!(name, "zed" | "copilot") {
            let exact: HashSet<_> = records
                .iter()
                .filter(|r| {
                    r.source == Some("copilot-session-store")
                        || name == "zed" && r.event.starts_with("request:")
                })
                .map(|r| r.thread.clone())
                .collect();
            records.retain(|r| {
                !exact.contains(&r.thread)
                    || r.source != Some("copilot-legacy") && r.event != "thread-usage"
            });
        } else if name == "devin" {
            let mut requests = HashSet::new();
            records.retain(|r| requests.insert(r.event.clone()));
        } else if name == "copilot-chat"
            && records.iter().any(|r| r.source == Some("copilot-cli-otel"))
        {
            let mut measured = HashSet::new();
            for path in files(&roots, "copilot", None) {
                if let Ok(db) = open(&path)
                    && columns(&db, "assistant_usage_events")
                        .is_ok_and(|c| c.contains("session_id"))
                    && let Ok(mut stmt) =
                        db.prepare("SELECT DISTINCT session_id FROM assistant_usage_events")
                    && let Ok(ids) = stmt.query_map([], |r| r.get::<_, String>(0))
                {
                    measured.extend(ids.flatten());
                }
            }
            records.retain(|row| {
                row.source != Some("copilot-cli-otel") || !measured.contains(&row.thread)
            });
        }
        let n = if reading { paths.len() } else { 0 };
        let note = if n == 0 || !records.is_empty() {
            None
        } else if name == "kiro" {
            Some(
                "Kiro usage does not report exact token counts with conversation identifiers in this version.",
            )
        } else {
            Some("Rows without a vendor conversation ID are omitted from conversation usage.")
        };
        let config = name == "kiro"
            && override_path
                .clone()
                .unwrap_or_else(|| roots.path("KIRO_HOME", home.join(".kiro")))
                .join("settings")
                .exists();
        let quota = (matches!(name, "qoder" | "qoder-cn") && spec["quota"] == true).then(|| {
            super::quota::read(&roots, name, override_path.as_deref()).unwrap_or_default()
        });
        result.insert(
            name.into(),
            SourceReading {
                provider: name.into(),
                detected: !paths.is_empty() || config || discovery.has(name),
                files: n,
                failures,
                records,
                note: Some(note),
                quota,
                turns: None,
            },
        );
    }
    Ok(result)
}
