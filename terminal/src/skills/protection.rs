//! Discover actual open skill files without collecting command arguments or chat content.
use super::*;

pub(super) fn mark(rows: &mut BTreeMap<String, Installed>, targets: &[Target]) {
    let mut files = Vec::new();
    // Two CLI names, symlinks, or profiles can point at one real installation.
    // Removing the backing folder would affect both, even when its own path is plain.
    let mut references = BTreeMap::new();
    for row in rows.values() {
        for path in row.external_paths.values().flatten().cloned().chain(
            targets
                .iter()
                .filter(|t| row.enabled.iter().any(|id| id == t.id))
                .map(|tool| tool.location(&row.entry).destination),
        ) {
            if let Ok(real) = fs::canonicalize(path) {
                *references.entry(real).or_insert(0usize) += 1;
            }
        }
    }
    let registered = targets
        .iter()
        .find(|t| t.id == "codex" && t.legacy.is_some())
        .and_then(|tool| tool.root.parent())
        .and_then(|base| {
            read_json::<Value>(&base.join(".skill-lock.json"))
                .ok()
                .flatten()
        });
    for (slug, row) in rows.iter_mut() {
        for tool in targets {
            let external = row.external_paths.get(tool.id);
            let managed = row.enabled.iter().any(|id| id == tool.id);
            let (path, removable) = if let Some(dirs) = external {
                (
                    dirs[0].clone(),
                    dirs.len() == 1
                        && !managed
                        && registered
                            .as_ref()
                            .and_then(|v| v["skills"].get(slug))
                            .is_none()
                        && originals::editable(tool, &dirs[0]),
                )
            } else if managed {
                let loc = tool.location(&row.entry);
                let ok = !exists(&loc.archive) && can_move(&loc.destination);
                (loc.destination, ok)
            } else {
                continue;
            };
            if removable
                && fs::canonicalize(&path)
                    .ok()
                    .and_then(|p| references.get(&p))
                    == Some(&1)
            {
                files.push((slug.clone(), tool.id, path));
            } else {
                row.locked.push(tool.id.into());
            }
        }
    }
    let busy = active(files.iter().map(|(_, _, p)| p.as_path()));
    for (slug, id, path) in files {
        if busy.contains(&path) {
            let locked = &mut rows.get_mut(&slug).expect("enumerated skill").locked;
            if !locked.iter().any(|item| item == id) {
                locked.push(id.into());
            }
        }
    }
}

#[cfg(unix)]
pub(super) fn can_move(path: &Path) -> bool {
    use std::{ffi::CString, os::unix::ffi::OsStrExt};
    path.parent()
        .and_then(|p| CString::new(p.as_os_str().as_bytes()).ok())
        .is_some_and(|parent| {
            // SAFETY: parent is a live NUL-terminated string.
            unsafe { libc::access(parent.as_ptr(), libc::W_OK | libc::X_OK) == 0 }
        })
}

#[cfg(windows)]
pub(super) fn can_move(path: &Path) -> bool {
    use std::os::windows::fs::OpenOptionsExt;
    // DELETE access detects files held without FILE_SHARE_DELETE. Opening this
    // handle does not modify or delete the file.
    let mut opt = OpenOptions::new();
    opt.access_mode(0x0001_0000)
        .share_mode(7)
        .custom_flags(0x0200_0000);
    opt.open(path).is_ok() && opt.open(path.join("SKILL.md")).is_ok()
}

pub(super) fn active<'a>(locations: impl Iterator<Item = &'a Path>) -> HashSet<PathBuf> {
    let paths: BTreeMap<_, _> = locations
        .filter_map(|p| Some((fs::canonicalize(p).ok()?, p.to_owned())))
        .collect();
    if paths.is_empty() {
        return HashSet::new();
    }
    let mut result = HashSet::new();
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    let mut observe = |file: &Path| {
        if let Some(root) = file.ancestors().find_map(|parent| paths.get(parent)) {
            result.insert(root.clone());
        }
    };
    #[cfg(target_os = "linux")]
    if let Ok(processes) = fs::read_dir("/proc") {
        for proc in processes.flatten().filter(|p| {
            p.file_name()
                .as_encoded_bytes()
                .iter()
                .all(u8::is_ascii_digit)
        }) {
            let root = proc.path();
            for name in ["cwd", "exe"] {
                if let Ok(path) = fs::read_link(root.join(name)) {
                    observe(&path);
                }
            }
            if let Ok(fds) = fs::read_dir(root.join("fd")) {
                for fd in fds.flatten() {
                    if let Ok(path) = fs::read_link(fd.path()) {
                        observe(&path);
                    }
                }
            }
        }
    }
    #[cfg(target_os = "macos")]
    {
        // Restrict the lookup to managed directories. Include child scripts, the
        // CLI manifest, and processes using the directory as their current folder.
        use std::os::unix::ffi::OsStrExt;
        let mut cmd = std::process::Command::new("/usr/sbin/lsof");
        cmd.args(["-nP", "-w", "-F0n"]);
        for path in paths.keys() {
            cmd.arg("+D").arg(path);
        }
        if let Ok(output) = cmd.output() {
            for field in output.stdout.split(|b| *b == 0) {
                if let Some(name) = field.strip_prefix(b"n/") {
                    let mut bytes = vec![b'/'];
                    bytes.extend_from_slice(name);
                    observe(Path::new(std::ffi::OsStr::from_bytes(&bytes)));
                }
            }
        }
    }
    #[cfg(windows)]
    for (p, original) in &paths {
        if !can_move(p) {
            result.insert(original.clone());
        }
    }
    result
}
