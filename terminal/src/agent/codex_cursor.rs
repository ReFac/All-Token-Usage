//! Codex file checkpoints. They contain metadata only and are published after a usage merge.
use super::discovery::Context;
use crate::{state, store};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    cmp::Reverse,
    collections::BTreeMap,
    fs, io,
    path::{Path, PathBuf},
};

const FILE: &str = "codex-scan-v1.json";
const DAY: i64 = 86_400;
const LIMIT_BYTES: u64 = 32 * 1024 * 1024;
const LIMIT_FILES: usize = 128;

type Roots = BTreeMap<String, Root>;
type Streams = BTreeMap<String, Roots>;

#[derive(Clone, Default, Deserialize, Serialize)]
#[serde(default, rename_all = "camelCase")]
struct Root {
    warm_at: Option<i64>,
    cold_at: Option<i64>,
    files: BTreeMap<String, CheckedFile>,
    #[serde(skip)]
    removed: Vec<String>,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct CheckedFile {
    stamp: Stamp,
    checked_at: DateTime<Utc>,
    // The network checkpoint contains only file hashes, never their paths.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    path: Option<PathBuf>,
}

#[derive(Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Stamp {
    modified_at: DateTime<Utc>,
    bytes: u64,
    #[cfg(unix)]
    inode: u64,
    #[cfg(unix)]
    change_time: (i64, i64),
    #[cfg(windows)]
    created_at: u64,
    #[cfg(windows)]
    tail: [u8; 32],
}

impl Stamp {
    fn read(path: &Path) -> io::Result<Self> {
        let m = fs::metadata(path)?;
        #[cfg(unix)]
        use std::os::unix::fs::MetadataExt;
        #[cfg(windows)]
        use std::os::windows::fs::MetadataExt;
        if !m.is_file() {
            return Err(io::Error::from(io::ErrorKind::InvalidData));
        }
        Ok(Self {
            modified_at: m.modified()?.into(),
            bytes: m.len(),
            #[cfg(unix)]
            inode: m.ino(),
            #[cfg(unix)]
            change_time: (m.ctime(), m.ctime_nsec()),
            #[cfg(windows)]
            created_at: m.creation_time(),
            #[cfg(windows)]
            tail: tail(path, m.len())?,
        })
    }

    fn interval(&self, now: i64, cadence: i64) -> i64 {
        let age = now.saturating_sub(self.modified_at.timestamp());
        if age < 7 * DAY {
            0
        } else if age < 30 * DAY {
            4 * cadence
        } else {
            96 * cadence
        }
    }
}

pub(super) struct FileRead {
    pub(super) path: PathBuf,
    id: String,
    stamp: Option<Stamp>,
}

pub(super) struct Plan {
    pub(super) detected: bool,
    pub(super) files: Vec<FileRead>,
    root: String,
    warm: bool,
    cold: bool,
    complete: bool,
}

pub(crate) struct Cursor {
    roots: Roots,
    changes: Roots,
    scope: Option<String>,
    reset_scope: bool,
    now: DateTime<Utc>,
    force: bool,
    cadence: i64,
    bytes: u64,
    files: usize,
}

impl Cursor {
    pub(crate) fn open(data: &Path, scope: &str, force: bool, cadence: u64) -> Self {
        let history_exists = has_history(data);
        Self {
            roots: if history_exists {
                store::read::<Streams>(data, FILE)
                    .unwrap_or_default()
                    .remove(scope)
                    .unwrap_or_default()
            } else {
                Roots::default()
            },
            changes: Roots::default(),
            scope: Some(scope.into()),
            reset_scope: !history_exists,
            now: Utc::now(),
            force,
            cadence: cadence.clamp(15, 86_400) as i64,
            bytes: 0,
            files: 0,
        }
    }

    pub(crate) fn from_checkpoint(value: Value, force: bool, cadence: u64) -> Self {
        let mut roots = serde_json::from_value::<Roots>(value).unwrap_or_default();
        for entry in roots.values_mut().flat_map(|root| root.files.values_mut()) {
            entry.path = None;
        }
        Self {
            roots,
            changes: Roots::default(),
            scope: None,
            reset_scope: false,
            now: Utc::now(),
            force,
            cadence: cadence.clamp(15, 86_400) as i64,
            bytes: 0,
            files: 0,
        }
    }

    pub(crate) fn checkpoint(mut self) -> Result<Value, String> {
        merge(&mut self.roots, self.changes);
        serde_json::to_value(self.roots).map_err(|error| error.to_string())
    }

    pub(crate) fn commit(self, data: &Path) -> Result<(), String> {
        let Some(scope) = self
            .scope
            .filter(|_| self.reset_scope || !self.changes.is_empty())
        else {
            return Ok(());
        };
        state::update_cache(data, FILE, |streams: &mut Streams| {
            if self.reset_scope {
                streams.remove(&scope);
            }
            merge(streams.entry(scope).or_default(), self.changes);
            Ok(true)
        })
        .map(|_| ())
    }

    pub(super) fn plan(&mut self, ctx: &Context<'_>) -> Plan {
        let root = path_id(&ctx.path("CODEX_HOME", ".codex"));
        let now = self.now.timestamp();
        let warm_interval = 4 * self.cadence;
        let cold_interval = 96 * self.cadence;
        let state = self.roots.get(&root);
        let cold = self.force
            || state
                .and_then(|r| r.cold_at)
                .is_none_or(|at| due(now, at, cold_interval));
        let warm = cold
            || state
                .and_then(|r| r.warm_at)
                .is_none_or(|at| due(now, at, warm_interval));
        let cutoff = (!cold).then_some(now - (if warm { 30 } else { 7 }) * DAY);
        let mut paths = ctx.codex_paths(cutoff);
        if let Some(state) = state {
            paths.extend(state.files.values().filter_map(|entry| {
                if due(
                    now,
                    entry.checked_at.timestamp(),
                    entry.stamp.interval(now, self.cadence),
                ) {
                    entry.path.clone()
                } else {
                    None
                }
            }));
        }
        let detected = !paths.is_empty() || state.is_some_and(|root| !root.files.is_empty());
        let mut candidates = Vec::new();
        for path in paths {
            let id = path_id(&path);
            let old = state.and_then(|r| r.files.get(&id));
            // Paths returned by Codex's active index are included even if their enclosing directory is old.
            let stamp = match Stamp::read(&path) {
                Ok(stamp) => Some(stamp),
                Err(error)
                    if matches!(
                        error.kind(),
                        io::ErrorKind::NotFound | io::ErrorKind::InvalidData
                    ) =>
                {
                    // Keep collected history if a log moves to archives or is removed.
                    if old.is_some() {
                        self.changes
                            .entry(root.clone())
                            .or_default()
                            .removed
                            .push(id);
                    }
                    continue;
                }
                Err(_) => None,
            };
            if let (Some(old), Some(stamp)) = (old, &stamp)
                && old.stamp == *stamp
            {
                if due(
                    now,
                    old.checked_at.timestamp(),
                    stamp.interval(now, self.cadence).max(warm_interval),
                ) {
                    let mut entry = old.clone();
                    entry.checked_at = self.now;
                    self.changes
                        .entry(root.clone())
                        .or_default()
                        .files
                        .insert(id, entry);
                }
                continue;
            }
            candidates.push(FileRead { path, id, stamp });
        }
        candidates.sort_unstable_by(|a, b| {
            let key = |file: &FileRead| Reverse(file.stamp.as_ref().map(|stamp| stamp.modified_at));
            key(a).cmp(&key(b)).then_with(|| a.path.cmp(&b.path))
        });
        let mut count = 0;
        for file in &candidates {
            let bytes = self
                .bytes
                .saturating_add(file.stamp.as_ref().map_or(0, |stamp| {
                    // Compressed logs generally cost much more to parse than their disk size.
                    let multiplier = if file.path.extension().is_some_and(|ext| ext == "zst") {
                        8
                    } else {
                        1
                    };
                    stamp.bytes.saturating_mul(multiplier)
                }));
            if self.files >= LIMIT_FILES || self.files != 0 && bytes > LIMIT_BYTES {
                break;
            }
            count += 1;
            self.files += 1;
            self.bytes = bytes;
        }
        let complete = candidates.len() == count;
        candidates.truncate(count);
        Plan {
            detected,
            files: candidates,
            root,
            warm,
            cold,
            complete,
        }
    }

    pub(super) fn complete_file(&mut self, plan: &Plan, file: &FileRead) -> bool {
        let Some(stamp) = file.stamp.as_ref().filter(|stamp| {
            // A file modified during parsing is reconsidered on the next scan.
            Stamp::read(&file.path).ok().as_ref() == Some(stamp)
        }) else {
            return false;
        };
        self.changes
            .entry(plan.root.clone())
            .or_default()
            .files
            .insert(
                file.id.clone(),
                CheckedFile {
                    stamp: stamp.clone(),
                    checked_at: self.now,
                    path: self
                        .scope
                        .as_ref()
                        .filter(|_| file.path.to_str().is_some())
                        .map(|_| file.path.clone()),
                },
            );
        true
    }

    pub(super) fn finish(&mut self, plan: Plan, succeeded: bool) {
        if !succeeded || !plan.complete || !plan.warm {
            return;
        }
        let saved = self.changes.entry(plan.root).or_default();
        saved.warm_at = Some(self.now.timestamp());
        if plan.cold {
            saved.cold_at = saved.warm_at;
        }
    }
}

fn due(now: i64, checked: i64, interval: i64) -> bool {
    now < checked || now.saturating_sub(checked) >= interval
}

pub(crate) fn has_history(data: &Path) -> bool {
    data.join("usage.json").metadata().is_ok_and(|meta| {
        meta.is_file()
            && (meta.len() > 64
                || store::read::<BTreeMap<String, serde::de::IgnoredAny>>(data, "usage.json")
                    .is_ok_and(|rows| !rows.is_empty()))
    })
}

#[cfg(windows)]
fn tail(path: &Path, size: u64) -> io::Result<[u8; 32]> {
    use std::io::{Read, Seek};
    let mut file = fs::File::open(path)?;
    let mut bytes = [0; 1024];
    let start = size.saturating_sub(bytes.len() as u64);
    file.seek(io::SeekFrom::Start(start))?;
    let size = (size - start) as usize;
    file.read_exact(&mut bytes[..size])?;
    Ok(ring::digest::digest(&ring::digest::SHA256, &bytes[..size])
        .as_ref()
        .try_into()
        .expect("SHA-256 is 32 bytes"))
}

fn path_id(path: &Path) -> String {
    // Store compact SHA-256 path keys, including for non-UTF-8 paths, without leaking them over SSH.
    let digest = ring::digest::digest(&ring::digest::SHA256, path.as_os_str().as_encoded_bytes());
    use base64::Engine as _;
    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(digest.as_ref())
}

fn merge(roots: &mut Roots, changes: Roots) {
    for (key, update) in changes {
        let saved = roots.entry(key).or_default();
        saved.warm_at = saved.warm_at.max(update.warm_at);
        saved.cold_at = saved.cold_at.max(update.cold_at);
        for id in update.removed {
            saved.files.remove(&id);
        }
        for (id, entry) in update.files {
            if saved
                .files
                .get(&id)
                .is_none_or(|old| old.checked_at <= entry.checked_at)
            {
                saved.files.insert(id, entry);
            }
        }
    }
}
