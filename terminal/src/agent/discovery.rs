use crate::extended;
use chrono::{DateTime, Datelike, Days};
use serde_json::Value;
use std::collections::{BTreeSet, HashMap};
use std::fs::{self, File};
use std::io::BufReader;
use std::path::{Component, Path, PathBuf};
use std::time::UNIX_EPOCH;

pub(super) struct Context<'a> {
    pub home: &'a Path,
    pub env: &'a Value,
    pub data: &'a Path,
    pub native: bool,
    pub recent: bool,
}

pub(super) struct Files {
    pub format: &'static str,
    pub paths: BTreeSet<PathBuf>,
    pub priority: u8,
}

pub(super) fn matches(root: &Path, patterns: &[&str]) -> BTreeSet<PathBuf> {
    let mut out = BTreeSet::new();
    for pat in patterns {
        extended::collect_files(root, &pat.split('/').collect::<Vec<_>>(), &mut out);
    }
    out
}

fn codex_rollout(path: &Path) -> bool {
    path.file_name()
        .and_then(|name| name.to_str())
        .is_some_and(|name| name.starts_with("rollout-"))
        && matches!(
            path.extension().and_then(|ext| ext.to_str()),
            Some("jsonl" | "zst")
        )
}

// A dated prefix such as 2025/12 only yields older sessions if all of its days
// precede the cutoff. Unknown layouts still use normal recursive discovery.
fn codex_day_end(path: &Path) -> Option<(i32, u32, u32)> {
    let mut parts = path.iter();
    let number = |part: &std::ffi::OsStr, digits| {
        let part = part.to_str()?;
        (part.len() == digits && part.bytes().all(|b| b.is_ascii_digit()))
            .then(|| part.parse::<u32>().ok())
            .flatten()
    };
    let year = number(parts.next()?, 4)? as i32;
    let month = parts.next().map_or(Some(12), |m| number(m, 2))?;
    let day = parts.next().map_or(Some(31), |d| number(d, 2))?;
    (year > 0 && (1..=12).contains(&month) && (1..=31).contains(&day)).then_some((year, month, day))
}

fn collect_codex(
    root: &Path,
    dir: &Path,
    cutoff: Option<(i32, u32, u32)>,
    modified_since: Option<i64>,
    files: &mut BTreeSet<PathBuf>,
) -> bool {
    let Ok(entries) = fs::read_dir(dir) else {
        return false;
    };
    let mut detected = false;
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(kind) = entry.file_type() else {
            continue;
        };
        if kind.is_dir() {
            if !cutoff.is_some_and(|cutoff| {
                path.strip_prefix(root)
                    .ok()
                    .and_then(codex_day_end)
                    .is_some_and(|end| end < cutoff)
            }) {
                detected |= collect_codex(root, &path, cutoff, modified_since, files);
            }
        } else if codex_rollout(&path) && (kind.is_file() || path.is_file()) {
            detected = true;
            if modified_since.is_none_or(|since| {
                fs::metadata(&path)
                    .and_then(|metadata| metadata.modified())
                    .ok()
                    .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
                    .is_some_and(|stamp| stamp.as_secs() as i64 >= since)
            }) {
                files.insert(path);
            }
        }
    }
    detected
}

fn codex_state_database(home: &Path) -> Option<PathBuf> {
    matches(home, &["state_*.sqlite"])
        .into_iter()
        .filter_map(|path| {
            let version = path
                .file_stem()?
                .to_str()?
                .strip_prefix("state_")?
                .parse::<u64>()
                .ok()?;
            Some((version, path))
        })
        .max()
        .map(|(_, path)| path)
}

fn indexed_codex_paths(home: &Path, roots: &[PathBuf], cutoff: i64, files: &mut BTreeSet<PathBuf>) {
    let Some(db) =
        codex_state_database(home).and_then(|path| crate::source_database::open(&path).ok())
    else {
        return;
    };
    let roots: Vec<_> = roots
        .iter()
        .filter_map(|root| Some((root, fs::canonicalize(root).ok()?)))
        .collect();
    for (column, after) in [
        ("updated_at_ms", cutoff.saturating_mul(1_000)),
        ("updated_at", cutoff),
    ] {
        let Ok(mut statement) = db.prepare(&format!(
            "SELECT rollout_path FROM threads WHERE {column} >= ?1"
        )) else {
            continue;
        };
        let Ok(rows) = statement.query_map([after], |row| row.get::<_, String>(0)) else {
            continue;
        };
        for path in rows.flatten() {
            let path = Path::new(&path);
            if !codex_rollout(path) || path.components().any(|part| part == Component::ParentDir) {
                continue;
            }
            let path = if path.is_absolute() {
                path.to_owned()
            } else {
                home.join(path)
            };
            if !roots
                .iter()
                .any(|(root, canonical)| path.starts_with(root) || path.starts_with(canonical))
            {
                continue;
            }
            let Ok(canonical) = fs::canonicalize(path) else {
                continue;
            };
            if let Some(path) = roots.iter().find_map(|(root, full)| {
                canonical
                    .strip_prefix(full)
                    .ok()
                    .map(|relative| root.join(relative))
            }) && path.is_file()
            {
                files.insert(path);
            }
        }
        // Older schemas only expose seconds; a modern one is indexed by milliseconds.
        break;
    }
}

impl Context<'_> {
    pub fn inventory(&self) -> Value {
        extended::cursor_inventory(&self.cursor_data().join("User/globalStorage"))
    }
    pub fn path(&self, key: &str, default: &str) -> PathBuf {
        self.env[key]
            .as_str()
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .map(|p| {
                if let Ok(rest) = p.strip_prefix("~") {
                    self.home.join(rest)
                } else if p.is_absolute() {
                    p
                } else {
                    self.home.join(p)
                }
            })
            .unwrap_or_else(|| self.home.join(default))
    }
    fn cursor_data(&self) -> PathBuf {
        if self.env["CURSOR_USER_DATA_DIR"]
            .as_str()
            .is_some_and(|s| !s.is_empty())
        {
            return self.path("CURSOR_USER_DATA_DIR", "");
        }
        if cfg!(target_os = "macos") {
            self.home.join("Library/Application Support/Cursor")
        } else if cfg!(windows) {
            self.path("APPDATA", "AppData/Roaming").join("Cursor")
        } else {
            self.path("XDG_CONFIG_HOME", ".config").join("Cursor")
        }
    }
    fn captures(&self, provider: &str) -> PathBuf {
        let default = if cfg!(target_os = "macos") {
            "Library/Application Support/CLI Token Usage/Captures"
        } else {
            ".local/share/cli-token-usage/captures"
        };
        if cfg!(windows) && self.env["TOKEN_USAGE_CAPTURE_DIR"].is_null() {
            self.path("LOCALAPPDATA", "AppData/Local")
                .join("CLI Token Usage/Captures")
                .join(provider)
        } else {
            self.path("TOKEN_USAGE_CAPTURE_DIR", default).join(provider)
        }
    }
    pub fn antigravity_roots(&self) -> Vec<PathBuf> {
        let mut roots = vec![self.path("ANTIGRAVITY_CLI_DIR", ".gemini/antigravity-cli")];
        for sub in ["antigravity", "antigravity-ide", "antigravity-insiders"] {
            roots.push(self.home.join(".gemini").join(sub));
        }
        let t3 = self
            .path("TOKENTRACKER_T3_HOME", ".t3")
            .join("userdata/providers/antigravity");
        if let Ok(dirs) = fs::read_dir(t3) {
            roots.extend(
                dirs.flatten()
                    .map(|e| e.path().join("antigravity-acp"))
                    .filter(|p| p.is_dir()),
            );
        }
        roots
            .into_iter()
            .filter_map(|root| fs::canonicalize(root).ok())
            .collect::<BTreeSet<_>>()
            .into_iter()
            .collect()
    }
    pub fn opencode_home(&self) -> PathBuf {
        self.path("XDG_DATA_HOME", ".local/share").join("opencode")
    }
    pub fn codex_paths(&self, cutoff: Option<i64>) -> BTreeSet<PathBuf> {
        let home = self.path("CODEX_HOME", ".codex");
        let mut roots = vec![home.join("sessions")];
        if !self.recent {
            roots.push(home.join("archived_sessions"));
        }
        let mut files = BTreeSet::new();
        let day = cutoff
            .and_then(|cutoff| DateTime::from_timestamp(cutoff, 0))
            // Codex names directories in its local timezone rather than UTC.
            .and_then(|date| date.date_naive().checked_sub_days(Days::new(1)))
            .map(|day| (day.year(), day.month(), day.day()));
        collect_codex(&roots[0], &roots[0], day, None, &mut files);
        if cutoff.is_none()
            && let Some(root) = roots.get(1)
        {
            collect_codex(root, root, None, None, &mut files);
        }
        if let Some(cutoff) = cutoff {
            indexed_codex_paths(&home, &roots, cutoff, &mut files);
        }
        files
    }
    pub fn groups(&self, provider: &str, since: Option<i64>) -> Vec<Files> {
        let mut groups = Vec::new();
        let mut add = |format, paths: BTreeSet<PathBuf>, priority| {
            if !paths.is_empty() {
                groups.push(Files {
                    format,
                    paths,
                    priority,
                });
            }
        };
        let native = self.native;
        match provider {
            "codex" => {
                if let Some(since) = since {
                    let root = self.path("CODEX_HOME", ".codex").join("sessions");
                    let mut paths = BTreeSet::new();
                    // A live append can update an old rollout far from today's directory,
                    // including on installs which do not maintain Codex's SQLite index.
                    if collect_codex(&root, &root, None, Some(since), &mut paths) {
                        groups.push(Files {
                            format: "codex",
                            paths,
                            priority: 0,
                        });
                    }
                } else {
                    add("codex", self.codex_paths(None), 0);
                }
            }
            "claude" => add(
                "claude",
                matches(
                    &self.path("CLAUDE_CONFIG_DIR", ".claude").join("projects"),
                    &["**/*.jsonl"],
                ),
                0,
            ),
            "grok" => {
                let root = self.path("GROK_HOME", ".grok").join("sessions");
                add(
                    if native {
                        "grok-ledger-native"
                    } else {
                        "grok-ledger"
                    },
                    matches(&root, &["**/usage.json"]),
                    3,
                );
                add(
                    if native {
                        "grok-updates-native"
                    } else {
                        "grok-updates"
                    },
                    matches(&root, &["**/updates.jsonl"]),
                    2,
                );
                add(
                    if native {
                        "grok-capture-native"
                    } else {
                        "grok-capture"
                    },
                    matches(
                        &self.captures("Grok"),
                        &["**/*.ndjson", "**/*.json", "**/*.jsonl"],
                    ),
                    1,
                );
            }
            "cursor" => {
                let patterns = ["*/agent-tools/*.txt", "*/agent-transcripts/**/*.jsonl"];
                let root = self.home.join(".cursor");
                let override_root = self.path("CURSOR_CONFIG_DIR", ".cursor");
                let mut files = matches(&root.join("projects"), &patterns);
                if override_root != root {
                    files.extend(matches(&override_root.join("projects"), &patterns));
                }
                files.extend(matches(
                    &self.captures("Cursor"),
                    &["**/*.jsonl", "**/*.ndjson", "**/*.json"],
                ));
                add(if native { "cursor-native" } else { "cursor" }, files, 0);
                add(
                    "cursor-hook-log",
                    matches(
                        &self.cursor_data().join("logs"),
                        &["**/cursor.hooks.workspaceId-*.log"],
                    ),
                    0,
                );
                add(
                    "cursor-hook-file",
                    matches(&self.data.join("CursorHooks"), &["*.json"]),
                    0,
                );
            }
            "kimi" => {
                let files = if self.env["TOKEN_USAGE_KIMI_SOURCE_PATH"]
                    .as_str()
                    .is_some_and(|s| !s.is_empty())
                {
                    let root = self.path("TOKEN_USAGE_KIMI_SOURCE_PATH", "");
                    if root.is_file() && root.file_name().is_some_and(|n| n == "wire.jsonl") {
                        BTreeSet::from([root])
                    } else {
                        matches(&root, &["**/wire.jsonl"])
                    }
                } else {
                    let mut list = matches(
                        &self.path("KIMI_CODE_HOME", ".kimi-code").join("sessions"),
                        &["*/*/agents/*/wire.jsonl"],
                    );
                    list.extend(matches(
                        &self.path("KIMI_SHARE_DIR", ".kimi").join("sessions"),
                        &["*/*/wire.jsonl", "*/*/subagents/*/wire.jsonl"],
                    ));
                    list
                };
                add(if native { "kimi-native" } else { "kimi" }, files, 0);
            }
            "opencode" => {
                let home = self.opencode_home();
                let dbs = match self.env["OPENCODE_DB"].as_str().filter(|s| !s.is_empty()) {
                    Some(":memory:") => BTreeSet::new(),
                    Some(path) => [home.join(path)]
                        .into_iter()
                        .filter(|p| p.is_file())
                        .collect(),
                    None => matches(&home, &["opencode.db", "opencode-*.db"]),
                };
                add(
                    if native {
                        "opencode-native"
                    } else {
                        "opencode"
                    },
                    dbs,
                    0,
                );
                add(
                    "opencode-message",
                    matches(&home.join("storage/message"), &["**/*.json"]),
                    0,
                );
            }
            "zcode" => {
                let db = self.path("ZCODE_SESSION_DB_PATH", ".zcode/cli/db/db.sqlite");
                add(
                    if native { "zcode-native" } else { "zcode" },
                    [db].into_iter().filter(|p| p.is_file()).collect(),
                    2,
                );
                add(
                    if native { "zcode-native" } else { "zcode" },
                    matches(
                        &self.home.join(".zcode/cli/rollout"),
                        &["**/model-io-*.jsonl"],
                    ),
                    1,
                );
            }
            "antigravity" => {
                let format = if native {
                    "antigravity-native"
                } else {
                    "antigravity"
                };
                let mut databases = BTreeSet::new();
                let mut logs = BTreeSet::new();
                for root in self.antigravity_roots() {
                    databases.extend(matches(&root.join("conversations"), &["**/*.db"]));
                    logs.extend(matches(
                        &root.join("brain"),
                        &[
                            "*/.system_generated/logs/transcript.jsonl",
                            "*/.system_generated/logs/transcript_full.jsonl",
                            "*/transcript.jsonl",
                        ],
                    ));
                }
                add(format, databases, 0);
                add(format, logs, 0);
            }
            _ => {}
        }
        groups
    }
    pub fn codex_index(&self) -> extended::CodexHistory {
        let root = self.path("CODEX_HOME", ".codex");
        let db = codex_state_database(&root);
        extended::codex_history(
            &serde_json::json!({"titleFile":root.join("session_index.jsonl"),"database":db}),
        )
        .unwrap_or_default()
    }
    pub fn opencode_index(&self) -> HashMap<String, Value> {
        let mut index = HashMap::new();
        for path in matches(
            &self.opencode_home().join("storage/session"),
            &["**/*.json"],
        ) {
            if let Ok(f) = File::open(path)
                && let Ok(value) = serde_json::from_reader::<_, Value>(BufReader::new(f))
                && let Some(id) = value["id"].as_str()
            {
                index.insert(id.to_owned(), value);
            }
        }
        index
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recent_codex_discovery_keeps_new_files_and_indexed_old_sessions() {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path().join("alternate Codex home");
        let fixture = |path: &str| {
            let path = home.join(path);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(&path, b"metadata only").unwrap();
            path
        };
        let recent = fixture("sessions/2025/12/03/rollout-recent.jsonl");
        let resumed = fixture("sessions/2025/10/01/rollout-resumed.jsonl");
        let dormant = fixture("sessions/2025/10/01/rollout-dormant.jsonl");
        File::options()
            .write(true)
            .open(&dormant)
            .unwrap()
            .set_times(
                fs::FileTimes::new()
                    .set_modified(UNIX_EPOCH + std::time::Duration::from_secs(1_759_257_600)),
            )
            .unwrap();
        let undated = fixture("sessions/migrated/rollout-legacy.jsonl");
        let archive = fixture("archived_sessions/rollout-archive.jsonl.zst");
        let outside = fixture("other/rollout-outside.jsonl");
        let db = rusqlite::Connection::open(home.join("state_5.sqlite")).unwrap();
        db.execute(
            "CREATE TABLE threads(rollout_path TEXT, updated_at_ms INTEGER)",
            [],
        )
        .unwrap();
        for path in [&resumed, &archive, &outside] {
            db.execute(
                "INSERT INTO threads VALUES (?1, ?2)",
                rusqlite::params![path.to_str(), 1_764_720_100_000_i64],
            )
            .unwrap();
        }
        let env = serde_json::json!({"CODEX_HOME":home});
        let ctx = Context {
            home: tmp.path(),
            env: &env,
            data: tmp.path(),
            native: false,
            recent: false,
        };
        let expected = BTreeSet::from([recent, resumed, undated]);
        let cut = Some(1_764_720_000);
        let live = Context {
            recent: true,
            ..ctx
        };
        assert_eq!(live.codex_paths(cut), expected);
        assert_eq!(live.groups("codex", cut)[0].paths, expected);
        let mut expected = expected;
        expected.insert(archive);
        assert_eq!(ctx.codex_paths(cut), expected);
        expected.insert(dormant);
        assert_eq!(ctx.codex_paths(None), expected);
    }
}
