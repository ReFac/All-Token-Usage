//! Reuse parsed metadata in long-running collectors. No conversation content is cached.
use crate::transcript::{self, Rollout};
use std::{
    collections::HashMap,
    fs, io,
    path::{Path, PathBuf},
    sync::{Mutex, OnceLock},
    time::{Duration, SystemTime},
};

#[derive(PartialEq, Eq)]
struct Stamp(SystemTime, u64, u64);
impl Stamp {
    fn settled(&self, now: SystemTime) -> bool {
        // A same-length rewrite within one coarse filesystem clock tick has the same stamp.
        now.duration_since(self.0)
            .is_ok_and(|age| age >= Duration::from_secs(2))
    }
}
fn stamp(path: &Path) -> Option<Stamp> {
    let meta = fs::metadata(path).ok()?;
    #[cfg(unix)]
    let inode = {
        use std::os::unix::fs::MetadataExt;
        meta.ino()
    };
    #[cfg(not(unix))]
    let inode = 0;
    Some(Stamp(meta.modified().ok()?, meta.len(), inode))
}

struct Entry {
    signature: (Option<Stamp>, Option<Stamp>),
    reading: Rollout,
    size: usize,
    last: u64,
}
#[derive(Default)]
struct Cache {
    rows: HashMap<(&'static str, PathBuf), Entry>,
    size: usize,
    sequence: u64,
}
static CACHE: OnceLock<Mutex<Cache>> = OnceLock::new();
pub(super) fn enable() {
    CACHE.get_or_init(Default::default);
}
const BUDGET: usize = 24 * 1024 * 1024;

fn weight(rollout: &Rollout) -> usize {
    rollout
        .records
        .iter()
        .map(|r| {
            std::mem::size_of_val(r)
                + r.thread.capacity()
                + r.event.capacity()
                + [
                    &r.model,
                    &r.timestamp,
                    &r.title,
                    &r.project,
                    &r.model_vendor,
                    &r.parent,
                    &r.parent_title,
                    &r.agent,
                    &r.parent_log,
                ]
                .into_iter()
                .flatten()
                .map(String::capacity)
                .sum::<usize>()
        })
        .sum::<usize>()
        + 256
}

pub(super) fn read(format: &'static str, path: &Path) -> io::Result<Rollout> {
    let Some(cache) = CACHE.get() else {
        return transcript::read(format, path);
    };
    let key = (format, path.to_path_buf());
    let signature = || {
        let main = stamp(path);
        let wal = if matches!(
            path.extension().and_then(|e| e.to_str()),
            Some("db" | "sqlite" | "vscdb" | "sqlite3")
        ) {
            let mut wal = path.as_os_str().to_owned();
            wal.push("-wal");
            stamp(Path::new(&wal))
        } else {
            None
        };
        (main, wal)
    };
    let read_at = SystemTime::now();
    let before = signature();
    if before.0.as_ref().is_none_or(|s| !s.settled(read_at))
        || before.1.as_ref().is_some_and(|s| !s.settled(read_at))
    {
        return transcript::read(format, path);
    }
    {
        let mut cache = cache.lock().unwrap_or_else(|e| e.into_inner());
        cache.sequence = cache.sequence.wrapping_add(1);
        let sequence = cache.sequence;
        if let Some(hit) = cache.rows.get_mut(&key)
            && hit.signature == before
        {
            hit.last = sequence;
            return Ok(hit.reading.clone());
        }
    }
    let reading = transcript::read(format, path)?;
    let size = weight(&reading);
    if size <= BUDGET / 2 && before == signature() {
        let mut cache = cache.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(old) = cache.rows.remove(&key) {
            cache.size -= old.size;
        }
        if cache.size + size > BUDGET {
            let mut oldest: Vec<_> = cache
                .rows
                .iter()
                .map(|(k, v)| (v.last, k.clone()))
                .collect();
            oldest.sort_unstable();
            for (_, k) in oldest {
                if cache.size + size <= BUDGET * 3 / 4 {
                    break;
                }
                if let Some(v) = cache.rows.remove(&k) {
                    cache.size -= v.size;
                }
            }
        }
        cache.size += size;
        let last = cache.sequence;
        cache.rows.insert(
            key,
            Entry {
                signature: before,
                reading: reading.clone(),
                size,
                last,
            },
        );
    }
    Ok(reading)
}
