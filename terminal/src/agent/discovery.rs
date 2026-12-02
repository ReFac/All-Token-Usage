use crate::extended;
use serde_json::Value;
use std::collections::{BTreeSet, HashMap};
use std::fs::{self, File};
use std::io::BufReader;
use std::path::{Path, PathBuf};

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
    pub fn groups(&self, provider: &str) -> Vec<Files> {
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
                let home = self.path("CODEX_HOME", ".codex");
                let patterns = ["**/rollout-*.jsonl", "**/rollout-*.zst"];
                let mut files = matches(&home.join("sessions"), &patterns);
                if !self.recent {
                    files.extend(matches(&home.join("archived_sessions"), &patterns));
                }
                add("codex", files, 0);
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
                let mut files = BTreeSet::new();
                for path in [
                    self.home.join(".cursor"),
                    self.path("CURSOR_CONFIG_DIR", ".cursor"),
                ] {
                    files.extend(matches(
                        &path.join("projects"),
                        &["*/agent-tools/*.txt", "*/agent-transcripts/**/*.jsonl"],
                    ));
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
        let db = matches(&root, &["state_*.sqlite"])
            .into_iter()
            .filter_map(|path| {
                let ver = path
                    .file_stem()?
                    .to_str()?
                    .strip_prefix("state_")?
                    .parse::<u64>()
                    .ok()?;
                Some((ver, path))
            })
            .max()
            .map(|(_, p)| p);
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
