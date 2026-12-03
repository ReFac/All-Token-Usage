//! Host-specific scheduling defaults, computed once per process.
use serde_json::json;
use std::sync::OnceLock;

pub(crate) const STANDARD_POLL: u64 = 15 * 60;
pub(crate) const STANDARD_LIVE: u64 = 15;
pub(crate) const POLLING_KEY: &str = "defaultPollingSeconds";
pub(crate) const LIVE_KEY: &str = "defaultLiveSpeedSeconds";
const GIB: u64 = 1024 * 1024 * 1024;

#[derive(Debug, PartialEq, Eq)]
struct Defaults {
    poll: u64,
    live: u64,
}

fn for_memory(bytes: Option<u64>) -> Defaults {
    match bytes.filter(|&bytes| bytes > 0) {
        Some(bytes) if bytes < 2 * GIB => Defaults {
            poll: 3 * STANDARD_POLL,
            live: 60,
        },
        Some(bytes) if bytes <= 4 * GIB => Defaults {
            poll: 2 * STANDARD_POLL,
            live: 30,
        },
        _ => Defaults {
            poll: STANDARD_POLL,
            live: STANDARD_LIVE,
        },
    }
}

fn defaults() -> &'static Defaults {
    static HOST: OnceLock<Defaults> = OnceLock::new();
    HOST.get_or_init(|| for_memory(memory()))
}

pub(crate) fn poll_seconds() -> u64 {
    defaults().poll
}

pub(crate) fn live_seconds() -> u64 {
    defaults().live
}

pub(crate) fn ssh_poll_workers() -> usize {
    (4 * STANDARD_POLL / poll_seconds()) as usize
}

pub(crate) fn describe(fields: &mut crate::state::Object) {
    fields.insert(POLLING_KEY.into(), json!(poll_seconds()));
    fields.insert(LIVE_KEY.into(), json!(live_seconds()));
}

#[cfg(target_os = "linux")]
fn memory() -> Option<u64> {
    let info = std::fs::read_to_string("/proc/meminfo").ok()?;
    let physical = info
        .lines()
        .find_map(|line| line.strip_prefix("MemTotal:"))?
        .split_whitespace()
        .next()?
        .parse::<u64>()
        .ok()?
        .checked_mul(1024)?;
    let limit = std::fs::read_to_string("/proc/self/cgroup")
        .ok()
        .and_then(|groups| memory_limit(&groups, std::path::Path::new("/sys/fs/cgroup")));
    Some(limit.map_or(physical, |limit| physical.min(limit)))
}

#[cfg(target_os = "linux")]
fn memory_limit(groups: &str, base: &std::path::Path) -> Option<u64> {
    groups
        .lines()
        .filter_map(|line| {
            let (_, entry) = line.split_once(':')?;
            let (controllers, path) = entry.split_once(':')?;
            let (root, name) = if controllers.is_empty() {
                (base.to_owned(), "memory.max")
            } else if controllers
                .split(',')
                .any(|controller| controller == "memory")
            {
                (base.join("memory"), "memory.limit_in_bytes")
            } else {
                return None;
            };
            let relative = std::path::Path::new(path).strip_prefix("/").ok()?;
            if relative
                .components()
                .any(|part| !matches!(part, std::path::Component::Normal(_)))
            {
                return None;
            }
            // A parent's tighter hard cap also limits this process, including nested cgroups.
            relative
                .ancestors()
                .filter_map(|part| {
                    std::fs::read_to_string(root.join(part).join(name))
                        .ok()?
                        .trim()
                        .parse::<u64>()
                        .ok()
                        .filter(|&bytes| bytes > 0)
                })
                .min()
        })
        .min()
}

#[cfg(target_os = "macos")]
fn memory() -> Option<u64> {
    let mut bytes = 0_u64;
    let mut len = std::mem::size_of_val(&bytes);
    // SAFETY: The name is nul-terminated and the output pointers are valid for the claimed size.
    let status = unsafe {
        libc::sysctlbyname(
            c"hw.memsize".as_ptr(),
            (&mut bytes as *mut u64).cast(),
            &mut len,
            std::ptr::null_mut(),
            0,
        )
    };
    (status == 0 && len == std::mem::size_of::<u64>()).then_some(bytes)
}

#[cfg(windows)]
fn memory() -> Option<u64> {
    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn GetPhysicallyInstalledSystemMemory(kilobytes: *mut u64) -> i32;
    }
    let mut kilobytes = 0_u64;
    // SAFETY: The API writes a single u64 on success.
    if unsafe { GetPhysicallyInstalledSystemMemory(&mut kilobytes) } != 0 {
        kilobytes.checked_mul(1024)
    } else {
        None
    }
}

#[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
fn memory() -> Option<u64> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn selects_defaults_at_both_memory_boundaries() {
        assert_eq!(
            for_memory(None),
            Defaults {
                poll: 900,
                live: 15
            }
        );
        assert_eq!(
            for_memory(Some(4 * GIB + 1)),
            Defaults {
                poll: 900,
                live: 15
            }
        );
        assert_eq!(
            for_memory(Some(4 * GIB)),
            Defaults {
                poll: 1800,
                live: 30
            }
        );
        assert_eq!(
            for_memory(Some(2 * GIB)),
            Defaults {
                poll: 1800,
                live: 30
            }
        );
        assert_eq!(
            for_memory(Some(2 * GIB - 1)),
            Defaults {
                poll: 2700,
                live: 60
            }
        );
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn respects_tightest_cgroup_limit() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        std::fs::create_dir_all(root.join("slice/app")).unwrap();
        std::fs::write(root.join("slice/app/memory.max"), "max").unwrap();
        std::fs::write(root.join("slice/memory.max"), GIB.to_string()).unwrap();
        assert_eq!(memory_limit("0::/slice/app\n", root), Some(GIB));
        std::fs::create_dir_all(root.join("memory/app")).unwrap();
        std::fs::write(
            root.join("memory/app/memory.limit_in_bytes"),
            (2 * GIB).to_string(),
        )
        .unwrap();
        assert_eq!(
            memory_limit("2:cpu:/app\n3:memory:/app\n", root),
            Some(2 * GIB)
        );
    }
}
