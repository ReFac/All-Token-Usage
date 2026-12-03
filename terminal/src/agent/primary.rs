use super::{SourceReading as Reading, codex_cursor::Cursor, discovery::Context};
use crate::{extended, transcript::Usage};
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::Path;
use std::time::UNIX_EPOCH;

pub(super) const IDS: &[&str] = &[
    "codex",
    "claude",
    "cursor",
    "grok",
    "antigravity",
    "kimi",
    "opencode",
    "zcode",
    "minimax",
];

impl Reading {
    pub fn source_note(&self, env: &Value) -> Option<&'static str> {
        Some(match self.provider.as_str() {
            "antigravity" => {
                "Reads Antigravity app, CLI, and IDE conversation databases and transcripts. Legacy encrypted .pb files without a transcript do not expose token counts."
            }
            "zcode" => {
                "Reads the local usage database and falls back to retained request logs for conversations without database usage."
            }
            "grok" => {
                "Reads Grok Build's saved usage and completed session turns. Some older versions did not save model usage."
            }
            "opencode" if env["OPENCODE_DB"] == ":memory:" => {
                "OpenCode is using an in-memory database. Its usage is unavailable from local storage."
            }
            "kimi" if self.records.iter().any(|r| r.model.is_none()) => {
                "Some legacy Kimi logs omit the model name. Their token usage is attributed to Unknown model."
            }
            "cursor" if self.records.iter().any(|r| r.source == Some("ide")) => {
                "Reads Cursor desktop turn totals from local hooks. Subagent usage and unresolved routed models may be unavailable."
            }
            "cursor" if !self.records.is_empty() => {
                "Reads Cursor CLI structured results. Interactive history does not expose token counts. Auto-routed usage can lack a resolved model."
            }
            "cursor" if self.files > 0 => {
                "Cursor files were found without recorded token counts. Capture a headless CLI run or import a recorded file."
            }
            "cursor" => {
                "No Cursor usage files were found. Capture a headless CLI run or import a recorded file."
            }
            _ => return None,
        })
    }
}

fn changed(path: &Path, since: i64) -> bool {
    let recent = |path: &Path| {
        fs::metadata(path)
            .ok()
            .and_then(|m| m.modified().ok())
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .is_some_and(|d| d.as_secs() as i64 >= since)
    };
    if recent(path) {
        return true;
    }
    if matches!(
        path.extension().and_then(|s| s.to_str()),
        Some("sqlite" | "db" | "vscdb")
    ) {
        let mut wal = path.as_os_str().to_os_string();
        wal.push("-wal");
        return recent(Path::new(&wal));
    }
    false
}

fn parent<'a>(id: &'a str, links: &'a HashMap<String, String>) -> &'a str {
    let mut node = id;
    let mut seen = HashSet::new();
    while let Some(next) = links.get(node) {
        if !seen.insert(node) {
            break;
        }
        node = next;
    }
    node
}

struct Labels {
    codex: Option<extended::CodexHistory>,
    opencode: Option<HashMap<String, Value>>,
    antigravity: Option<HashMap<String, extended::Summary>>,
    cursor: Option<HashMap<String, Option<String>>>,
}

impl Labels {
    fn for_reads(ctx: &Context, provider: &str, has_messages: bool) -> Self {
        let cursor = (provider == "cursor").then(|| {
            ctx.inventory()["inventory"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|r| {
                    Some((
                        r["conversationID"].as_str()?.to_owned(),
                        r["parentConversationID"].as_str().map(str::to_owned),
                    ))
                })
                .collect()
        });
        Self {
            codex: (provider == "codex").then(|| ctx.codex_index()),
            opencode: (provider == "opencode" && has_messages).then(|| ctx.opencode_index()),
            antigravity: (provider == "antigravity")
                .then(|| extended::antigravity_summaries(&ctx.antigravity_roots())),
            cursor,
        }
    }
    fn label(&self, row: &mut Usage, format: &str) -> bool {
        if let Some(index) = &self.codex {
            if let Some(title) = index.titles.get(&row.thread) {
                row.title = Some(title.clone());
            }
            if let Some(id) = index.parents.get(&row.thread).or(row.parent.as_ref()) {
                let root = parent(id, &index.parents);
                if root != row.thread {
                    row.parent_title = index.titles.get(root).cloned().or(row.parent_title.take());
                    row.parent = Some(root.to_owned());
                }
            }
        }
        if let Some(index) = &self.opencode
            && format == "opencode-message"
            && let Some(session) = index.get(&row.thread)
        {
            row.title = session["title"]
                .as_str()
                .map(str::to_owned)
                .or(row.title.take());
            row.project = session["directory"]
                .as_str()
                .map(str::to_owned)
                .or(row.project.take());
            if let Some(id) = session["parentID"]
                .as_str()
                .filter(|s| !s.is_empty() && *s != row.thread)
            {
                row.parent = Some(id.to_owned());
                row.parent_title = index
                    .get(id)
                    .and_then(|p| p["title"].as_str())
                    .map(str::to_owned);
            }
        }
        if let Some(index) = &self.antigravity
            && let Some(summary) = index.get(&row.thread)
        {
            row.title = summary.title.clone().or(row.title.take());
            row.project = summary.project.clone().or(row.project.take());
            if let Some(id) = &summary.parent {
                row.parent_title = index
                    .get(id)
                    .and_then(|s| s.title.clone())
                    .or(row.parent_title.take());
                row.parent = Some(id.clone());
            }
        }
        if let Some(inventory) = &self.cursor {
            if format == "cursor-hook-file" && !inventory.contains_key(&row.thread) {
                return false;
            }
            if row.source == Some("ide") && row.parent.is_none() {
                row.parent = inventory.get(&row.thread).cloned().flatten();
            }
        }
        true
    }
}

pub(super) fn one(
    ctx: &Context,
    provider: &str,
    since: Option<i64>,
    read: bool,
    cursor: Option<&mut Cursor>,
) -> Reading {
    let mut cursor = cursor.filter(|_| provider == "codex" && since.is_none() && read);
    let plan = cursor.as_deref_mut().map(|cursor| cursor.plan(ctx));
    let mut groups = match &plan {
        Some(_) => vec![],
        None => ctx.groups(provider, since),
    };
    let mut reading = Reading {
        provider: provider.into(),
        turns: Some(Vec::new()),
        detected: plan.as_ref().is_some_and(|plan| plan.detected)
            || !groups.is_empty()
            || extended::InstallationDiscovery::new(ctx.home, ctx.env).has(provider),
        ..Reading::default()
    };
    if !read {
        return reading;
    }
    if provider != "codex"
        && let Some(cut) = since
    {
        for group in &mut groups {
            group.paths.retain(|p| changed(p, cut));
        }
    }
    groups.retain(|g| !g.paths.is_empty());
    if groups.is_empty() && plan.as_ref().is_none_or(|plan| plan.files.is_empty()) {
        if let Some((cursor, plan)) = cursor.zip(plan) {
            cursor.finish(plan, true);
        }
        return reading;
    }
    let labels = Labels::for_reads(
        ctx,
        provider,
        groups.iter().any(|g| g.format == "opencode-message"),
    );
    let mut by_id = HashMap::<String, HashMap<String, usize>>::new();
    let mut priority = HashMap::<String, u8>::new();
    let incremental = plan
        .iter()
        .flat_map(|plan| &plan.files)
        .map(|file| ("codex", file.path.as_path(), 0, Some(file)));
    let ordinary = groups.iter().flat_map(|group| {
        group
            .paths
            .iter()
            .map(|path| (group.format, path.as_path(), group.priority, None))
    });
    let mut stable = true;
    for (format, path, rank, file) in incremental.chain(ordinary) {
        reading.files += 1;
        let rollout = if file.is_some() {
            // Disk checkpoints already skip unchanged files; avoid retaining a second parsed copy.
            crate::transcript::read(format, path)
        } else {
            super::cache::read(format, path)
        };
        let Ok(rollout) = rollout else {
            reading.failures += 1;
            continue;
        };
        if let Some(((cursor, plan), file)) = cursor.as_deref_mut().zip(plan.as_ref()).zip(file) {
            stable &= cursor.complete_file(plan, file);
        }
        if let Some(turn) = rollout.turn {
            reading.turns.get_or_insert_default().push(turn);
        }
        let mut index = |row: &mut Usage, next| {
            if since.is_some_and(|c| {
                row.timestamp
                    .as_deref()
                    .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
                    .is_none_or(|d| d.timestamp() < c)
            }) || priority.get(&row.thread).is_some_and(|p| *p > rank)
                || !labels.label(row, format)
            {
                return None;
            }
            if rank > 0 {
                priority.insert(row.thread.clone(), rank);
            }
            Some(
                *by_id
                    .entry(row.thread.clone())
                    .or_default()
                    .entry(row.event.clone())
                    .or_insert(next),
            )
        };
        if provider == "codex" && reading.records.is_empty() {
            // Codex keeps the first copy of each event. Reuse the first rollout's allocation.
            let mut kept = 0;
            reading.records = rollout.records;
            reading.records.retain_mut(|row| {
                let new = index(row, kept) == Some(kept);
                kept += usize::from(new);
                new
            });
            continue;
        }
        for mut row in rollout.records {
            let next = reading.records.len();
            let Some(index) = index(&mut row, next) else {
                continue;
            };
            if index == next {
                reading.records.push(row);
                continue;
            }
            let old = &mut reading.records[index];
            match provider {
                "claude"
                    if row.tokens.output.unwrap_or_default()
                        > old.tokens.output.unwrap_or_default() =>
                {
                    *old = row;
                }
                "antigravity" => {
                    old.model = old.model.take().or(row.model);
                    old.model_vendor = old.model_vendor.take().or(row.model_vendor);
                    old.title = old.title.take().or(row.title);
                    old.project = old.project.take().or(row.project);
                    old.timestamp = old.timestamp.take().or(row.timestamp);
                }
                "opencode"
                    if row.parent.is_some()
                        && (old.parent.is_none() || old.parent == row.parent) =>
                {
                    old.parent = row.parent;
                    old.parent_title = old.parent_title.take().or(row.parent_title);
                }
                _ => {}
            }
        }
    }
    if let Some((cursor, plan)) = cursor.zip(plan) {
        cursor.finish(plan, reading.failures == 0 && stable);
    }
    reading
        .records
        .sort_unstable_by(|a, b| (&a.thread, &a.event).cmp(&(&b.thread, &b.event)));
    reading
}

fn profile_env(provider: &str, home: &Path, base: &Value) -> Value {
    let mut env = base.clone();
    match provider {
        "codex" => env["CODEX_HOME"] = json!(home),
        "claude" => env["CLAUDE_CONFIG_DIR"] = json!(home),
        "opencode" => {
            env["XDG_DATA_HOME"] = json!(home.join("data"));
            env["OPENCODE_DB"] = Value::Null;
        }
        "kimi" => {
            for k in ["KIMI_CODE_HOME", "KIMI_SHARE_DIR"] {
                env[k] = json!(home);
            }
            env["TOKEN_USAGE_KIMI_SOURCE_PATH"] = Value::Null;
        }
        "grok" => env["GROK_HOME"] = json!(home.join(".grok")),
        "cursor" => {
            env["CURSOR_CONFIG_DIR"] = json!(home.join(".cursor"));
            env["CURSOR_USER_DATA_DIR"] = Value::Null;
        }
        "antigravity" => env["ANTIGRAVITY_CLI_DIR"] = json!(home.join(".gemini/antigravity-cli")),
        _ => {}
    }
    env
}
pub(super) fn include_profiles(
    ctx: &Context,
    provider: &str,
    profiles: &Value,
    since: Option<i64>,
    reading: &mut Reading,
    mut cursor: Option<&mut Cursor>,
) {
    let mut seen = None;
    for p in profiles["profiles"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|p| p["provider"] == provider)
    {
        let Some(id) = p["id"]
            .as_str()
            .filter(|s| s.len() == 36 && uuid::Uuid::try_parse(s).is_ok())
        else {
            continue;
        };
        let dir = ctx.data.join("Account Homes").join(provider).join(id);
        let home = if dir.is_dir() {
            dir
        } else {
            ctx.data
                .join("Account Homes")
                .join(provider)
                .join(id.to_ascii_lowercase())
        };
        if !home.is_dir() {
            continue;
        }
        let env = profile_env(provider, &home, ctx.env);
        let profile_ctx = Context {
            env: &env,
            home: if matches!(provider, "antigravity" | "grok" | "cursor") {
                &home
            } else {
                ctx.home
            },
            ..*ctx
        };
        let found = one(&profile_ctx, provider, since, true, cursor.as_deref_mut());
        reading.detected |= found.detected;
        reading.files += found.files;
        reading.failures += found.failures;
        reading
            .turns
            .get_or_insert_default()
            .extend(found.turns.into_iter().flatten());
        if !found.records.is_empty() {
            let seen = seen.get_or_insert_with(|| {
                reading
                    .records
                    .iter()
                    .map(|r| (r.thread.clone(), r.event.clone()))
                    .collect::<HashSet<_>>()
            });
            reading.records.extend(
                found
                    .records
                    .into_iter()
                    .filter(|r| seen.insert((r.thread.clone(), r.event.clone()))),
            );
        }
    }
}
