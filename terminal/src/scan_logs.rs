use super::discovery::{InstallationDiscovery, at, catalog, variable};
use crate::transcript::Usage;
use glob::Pattern;
use regex::Regex;
use serde::Serialize;
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::ffi::OsString;
use std::fs::{self, File};
use std::io::{self, BufRead, BufReader, Read};
use std::path::{Path, PathBuf};
use std::sync::LazyLock;

fn source_root(
    name: &str,
    layout: &catalog::Layout,
    home: &Path,
    env: &Value,
    manual: Option<&str>,
) -> PathBuf {
    if let Some(value) = manual.or_else(|| variable(env, layout.variable)) {
        return at(home, value);
    }
    let alt = |key| variable(env, key).map(|value| at(home, value));
    let replacement = match name {
        "codebuddy" => alt("CODEBUDDY_HOME"),
        "cline" => alt("CLINE_DATA_DIR").map(|path| path.join("sessions")),
        "lmstudio" => alt("LM_STUDIO_HOME"),
        "gemini" => alt("GEMINI_CLI_HOME").map(|path| path.join(".gemini")),
        "muse" => alt("XDG_DATA_HOME").map(|path| path.join("muse")),
        "omp" => alt("OMP_CODING_AGENT_DIR")
            .or_else(|| {
                (!home.join(".pi").is_dir())
                    .then(|| alt("PI_CODING_AGENT_DIR"))
                    .flatten()
            })
            .or_else(|| {
                alt("OMP_HOME")
                    .or_else(|| alt("PI_CONFIG_DIR"))
                    .map(|p| p.join("agent"))
            }),
        _ => None,
    };
    replacement.unwrap_or_else(|| home.join(layout.root))
}

// Match the directory pattern starting at a literal user-selected root. Recursive ** never follows directory symlinks.
pub(crate) fn collect(dir: &Path, parts: &[&str], paths: &mut BTreeSet<PathBuf>) {
    let Some((&first, rest)) = parts.split_first() else {
        if dir.is_file() {
            paths.insert(dir.to_owned());
        }
        return;
    };
    if !first.contains('*') {
        collect(&dir.join(first), rest, paths);
        return;
    }
    if first == "**" {
        collect(dir, rest, paths);
    }
    let pattern = Pattern::new(first).expect("static filename pattern");
    if let Ok(entries) = fs::read_dir(dir) {
        for entry in entries.flatten() {
            if first == "**" {
                if entry.file_type().is_ok_and(|kind| kind.is_dir()) {
                    collect(&entry.path(), parts, paths);
                }
            } else if pattern.matches_path(Path::new(&entry.file_name())) {
                collect(&entry.path(), rest, paths);
            }
        }
    }
}

fn paths_for(name: &str, root: &Path, layout: &catalog::Layout, manual: bool) -> Vec<PathBuf> {
    if root.is_file() {
        return vec![root.into()];
    }
    if !root.is_dir() {
        return Vec::new();
    }
    let mut paths = BTreeSet::new();
    let patterns = if name == "lmstudio" && manual && !root.join("server-logs").is_dir() {
        &["**/*.log"][..]
    } else {
        layout.patterns
    };
    for &pattern in patterns {
        collect(root, &pattern.split('/').collect::<Vec<_>>(), &mut paths);
    }
    if name == "craft"
        && let Ok(file) = File::open(root.join("config.json"))
        && let Ok(config) = serde_json::from_reader::<_, Value>(BufReader::new(file))
        && let Some(workspaces) = config["workspaces"].as_array()
    {
        for workspace in workspaces {
            if let Some(dir) = workspace["rootPath"]
                .as_str()
                .map(Path::new)
                .filter(|p| p.is_absolute())
            {
                collect(&dir.join("sessions"), &["*", "session.jsonl"], &mut paths);
            }
        }
    }
    if name == "command-code" {
        paths.retain(|path| {
            path.file_name().is_some_and(|n| {
                let name = n.to_string_lossy();
                !name.ends_with(".checkpoints.jsonl") && !name.contains(".prompts.")
            })
        });
    }
    paths.into_iter().collect()
}

fn revisions(paths: Vec<PathBuf>) -> Vec<PathBuf> {
    static REVISION: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"^session(?:\.v(\d+))?\.jsonl(?:\.zstd)?$").unwrap());
    let mut winners = BTreeMap::new();
    for path in paths {
        let Some((dir, filename)) = path.parent().zip(path.file_name().and_then(|s| s.to_str()))
        else {
            continue;
        };
        let Some(parts) = REVISION.captures(filename) else {
            continue;
        };
        let rank = (
            path.metadata().and_then(|m| m.modified()).ok(),
            parts
                .get(1)
                .and_then(|s| s.as_str().parse::<u64>().ok())
                .unwrap_or_default(),
            filename.ends_with(".zstd"),
        );
        let entry = winners
            .entry(dir.to_owned())
            .or_insert_with(|| (rank, path.clone()));
        if entry.0 < rank {
            *entry = (rank, path);
        }
    }
    winners.into_values().map(|(_, path)| path).collect()
}

fn pi_source(name: &str) -> bool {
    matches!(
        name,
        "pi" | "dots" | "omp" | "omo" | "prime-agent" | "deepai" | "minimax-code" | "openclaw"
    )
}

fn pi_aliases(paths: &[PathBuf]) -> HashMap<OsString, Option<String>> {
    let mut aliases = HashMap::new();
    for path in paths {
        let Some(label) = path.file_name() else {
            continue;
        };
        let Ok(file) = File::open(path) else {
            continue;
        };
        let mut line = Vec::new();
        if BufReader::new(file)
            .take(1_048_577)
            .read_until(b'\n', &mut line)
            .is_err()
        {
            continue;
        }
        let Ok(header) = serde_json::from_slice::<Value>(&line) else {
            continue;
        };
        if header["type"] == "session"
            && let Some(id) = header["id"].as_str().filter(|s| !s.is_empty())
        {
            let alias = aliases
                .entry(label.to_owned())
                .or_insert_with(|| Some(id.to_owned()));
            if alias.as_deref() != Some(id) {
                *alias = None;
            }
        }
    }
    aliases
}

fn exclude_replays(records: &mut Vec<Usage>) {
    let keep = {
        let parents: HashMap<_, _> = records
            .iter()
            .filter_map(|row| Some((row.thread.as_str(), row.parent.as_deref()?)))
            .collect();
        if parents.is_empty() {
            return;
        }
        let events: HashSet<_> = records
            .iter()
            .map(|r| (r.thread.as_str(), r.event.as_str()))
            .collect();
        records
            .iter()
            .map(|row| {
                let mut thread = row.thread.as_str();
                let mut seen = HashSet::from([thread]);
                while let Some(&parent) = parents.get(thread) {
                    if !seen.insert(parent) {
                        break;
                    }
                    if events.contains(&(parent, row.event.as_str())) {
                        return false;
                    }
                    thread = parent;
                }
                true
            })
            .collect::<Vec<_>>()
    };
    let mut flags = keep.into_iter();
    records.retain(|_| flags.next().unwrap());
}

fn prefer(name: &str, new: &Usage, prior: &Usage) -> bool {
    let detail = |r: &Usage| {
        let t = &r.tokens;
        let fields = [
            t.input,
            t.output,
            t.total,
            t.cached_input,
            t.cache_write,
            t.reasoning,
        ]
        .into_iter()
        .flatten()
        .count();
        (
            r.thread != r.event,
            r.parent.is_some(),
            fields,
            r.model.is_some(),
            r.timestamp.is_some(),
        )
    };
    let used = |row: &Usage| {
        row.tokens.total.unwrap_or(0).max(
            row.tokens
                .input
                .unwrap_or(0)
                .saturating_add(row.tokens.output.unwrap_or(0)),
        )
    };
    match name {
        "lmstudio" => detail(new) > detail(prior),
        "muse" => new.parent.is_none() && prior.parent.is_some(),
        "droid" | "craft" | "reasonix" => {
            (used(new), &new.timestamp) >= (used(prior), &prior.timestamp)
        }
        _ => true,
    }
}

#[derive(Serialize, Default)]
pub struct Reading {
    provider: String,
    files: usize,
    failures: usize,
    detected: bool,
    records: Vec<Usage>,
    note: Option<String>,
}

fn read(name: &str, paths: Vec<PathBuf>) -> Reading {
    let paths = if name == "dsh" {
        revisions(paths)
    } else {
        paths
    };
    let aliases = if pi_source(name) && paths.len() > 1 {
        pi_aliases(&paths)
    } else {
        HashMap::new()
    };
    let mut reading = Reading {
        provider: name.into(),
        files: paths.len(),
        ..Reading::default()
    };
    let mut indexes = HashMap::<(String, String), usize>::new();
    for path in paths {
        let Ok(rows) = super::read(name, &path) else {
            reading.failures += 1;
            continue;
        };
        for mut row in rows {
            if let Some(label) = row.parent_log.take()
                && let Some(Some(parent)) = aliases.get(std::ffi::OsStr::new(&label))
                && row.thread != *parent
            {
                row.parent = Some(parent.clone());
            }
            let key = (
                if matches!(name, "muse" | "lmstudio") {
                    String::new()
                } else {
                    row.thread.clone()
                },
                row.event.clone(),
            );
            if let Some(&idx) = indexes.get(&key) {
                if prefer(name, &row, &reading.records[idx]) {
                    reading.records[idx] = row;
                }
            } else {
                indexes.insert(key, reading.records.len());
                reading.records.push(row);
            }
        }
    }
    if pi_source(name) {
        exclude_replays(&mut reading.records);
    }
    reading
}

pub fn scan_logs(request: &Value) -> io::Result<BTreeMap<String, Reading>> {
    let invalid = || {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "Expected a home path and source array.",
        )
    };
    let home = Path::new(request["home"].as_str().ok_or_else(invalid)?);
    let sources = request["sources"].as_array().ok_or_else(invalid)?;
    let env = &request["environment"];
    let mut result = BTreeMap::new();
    let mut installed = InstallationDiscovery::new(home, env);
    for spec in sources {
        let Some((name, layout)) = spec["id"]
            .as_str()
            .and_then(|id| Some((id, catalog::layout(id)?)))
        else {
            continue;
        };
        let manual = spec["path"].as_str().filter(|s| !s.is_empty());
        let root = source_root(name, &layout, home, env, manual);
        let reading = spec["read"].as_bool().unwrap_or(true);
        let installed_only = spec["installedOnly"].as_bool().unwrap_or(false);
        let mut row = if reading {
            read(name, paths_for(name, &root, &layout, manual.is_some()))
        } else {
            Reading {
                provider: name.into(),
                ..Reading::default()
            }
        };
        if name == "dots" && reading {
            row.detected = !row.records.is_empty();
            if !row.detected {
                row.files = 0;
                row.failures = 0;
            }
        } else {
            row.detected = row.files > 0
                || installed.has(name)
                || layout.marker.is_some_and(|m| root.join(m).exists());
            if !row.detected && !reading && !installed_only {
                let paths = paths_for(name, &root, &layout, manual.is_some());
                row.detected = if name == "dots" {
                    paths.iter().any(|p| {
                        let mut has_dots = false;
                        let _ = crate::transcript::lines(p, |_, row| {
                            has_dots |= row["message"]["provider"] == "dots"
                        });
                        has_dots
                    })
                } else {
                    !paths.is_empty()
                };
            }
        }
        result.insert(name.to_owned(), row);
    }
    Ok(result)
}
