//! Keep a user's original directory on its own filesystem. No marker, rewritten
//! manifest, or copied permissions are introduced into the skill itself.
use super::*;
use uuid::Uuid;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct Original {
    directory: PathBuf,
    receipt: String,
}

fn real_directory(path: &Path) -> bool {
    fs::symlink_metadata(path).is_ok_and(|m| {
        #[cfg(windows)]
        {
            use std::os::windows::fs::MetadataExt;
            if m.file_attributes() & 0x400 != 0 {
                return false;
            }
        }
        m.is_dir()
    })
}

// A normal rename can overwrite an empty folder created concurrently by another
// installer. Atomically refuse an occupied destination on each supported OS.
#[cfg(unix)]
fn move_original(source: &Path, destination: &Path) -> Result<()> {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;
    let source = CString::new(source.as_os_str().as_bytes())?;
    let destination = CString::new(destination.as_os_str().as_bytes())?;
    // SAFETY: the C strings live across the call. Neither operation replaces its destination.
    #[cfg(target_os = "macos")]
    let status =
        unsafe { libc::renamex_np(source.as_ptr(), destination.as_ptr(), libc::RENAME_EXCL) };
    #[cfg(target_os = "linux")]
    let status = unsafe {
        // Static musl does not export the glibc renameat2 wrapper.
        libc::syscall(
            libc::SYS_renameat2,
            libc::AT_FDCWD,
            source.as_ptr(),
            libc::AT_FDCWD,
            destination.as_ptr(),
            libc::RENAME_NOREPLACE,
        )
    };
    if status != 0 {
        return Err(io::Error::last_os_error().into());
    }
    Ok(())
}

#[cfg(windows)]
fn move_original(source: &Path, destination: &Path) -> Result<()> {
    use std::os::windows::ffi::OsStrExt;
    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn MoveFileW(existing: *const u16, new: *const u16) -> i32;
    }
    let path = |p: &Path| {
        p.as_os_str()
            .encode_wide()
            .chain(std::iter::once(0))
            .collect::<Vec<_>>()
    };
    let (source, destination) = (path(source), path(destination));
    // SAFETY: the NUL-terminated paths live across the call; MoveFileW refuses existing files.
    if unsafe { MoveFileW(source.as_ptr(), destination.as_ptr()) } == 0 {
        return Err(io::Error::last_os_error().into());
    }
    Ok(())
}

fn eligible_root(tool: &Target, root: &Path) -> bool {
    tool.install_roots().any(|p| p == root)
        && !(tool.id == "codex" && root == tool.root && tool.legacy.is_some())
        && root.parent().is_some_and(real_directory)
        && real_directory(root)
        && ![Some(root), root.parent()]
            .into_iter()
            .flatten()
            .any(|dir| exists(&dir.join(".git")) || exists(&dir.join(".claude-plugin")))
}

pub(super) fn editable(tool: &Target, dir: &Path) -> bool {
    let Some(root) = dir.parent() else {
        return false;
    };
    if !eligible_root(tool, root)
        || !real_directory(dir)
        || !protection::can_move(dir)
        || [
            MARKER,
            ".git",
            ".claude-plugin",
            ".plugin",
            ".plugin.json",
            ".skill-lock.json",
        ]
        .iter()
        .any(|name| exists(&dir.join(name)))
    {
        return false;
    }
    let Ok(meta) = fs::metadata(dir) else {
        return false;
    };
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        // SAFETY: geteuid has no preconditions.
        if meta.uid() != unsafe { libc::geteuid() } {
            return false;
        }
    }
    !meta.permissions().readonly()
}

impl Original {
    fn location(&self, tool: &Target, slug: &str) -> Result<(PathBuf, PathBuf)> {
        if !valid_slug(slug)
            || Uuid::parse_str(&self.receipt)?.to_string() != self.receipt
            || !eligible_root(tool, &self.directory)
        {
            return Err("The skill location is no longer a standalone user directory.".into());
        }
        let root = self
            .directory
            .with_file_name(".all-token-usage-skill-archive");
        let originals = root.join("originals");
        let receipt = originals.join(&self.receipt);
        for p in [&root, &originals, &receipt] {
            if exists(p) && !real_directory(p) {
                return Err("The skill archive is occupied.".into());
            }
        }
        Ok((self.directory.join(slug), receipt))
    }
}

pub(super) fn remove(tool: &Target, dir: &Path, slug: &str) -> Result<Undo> {
    if !editable(tool, dir) || dir.file_name().and_then(|n| n.to_str()) != Some(slug) {
        return Err("The skill is no longer a removable user installation.".into());
    }
    let original = Original {
        directory: dir.parent().unwrap().to_owned(),
        receipt: Uuid::new_v4().to_string(),
    };
    let (source, vault) = original.location(tool, slug)?;
    fs::create_dir_all(vault.parent().unwrap())?;
    fs::create_dir(&vault)?;
    if let Err(error) = write_json(&vault, "receipt.json", &(tool.id, slug, &original))
        .and_then(|_| move_original(&source, &vault.join("files")))
    {
        let _ = fs::remove_file(vault.join("receipt.json"));
        let _ = fs::remove_dir(&vault);
        return Err(error);
    }
    Ok(step(history::Change {
        slug: slug.into(),
        target: tool.id.into(),
        installed: false,
        original: Some(original),
    }))
}

fn step(change: history::Change) -> Undo {
    Undo {
        slug: change.slug.clone(),
        targets: Vec::new(),
        changes: vec![change],
    }
}

fn receipt(
    tool: &Target,
    pair: &history::Change,
    original: &Original,
) -> Result<(PathBuf, PathBuf)> {
    let (destination, vault) = original.location(tool, &pair.slug)?;
    let saved: Option<(String, String, Original)> = read_json(&vault.join("receipt.json"))?;
    if !saved
        .is_some_and(|(tool_id, slug, o)| tool_id == tool.id && slug == pair.slug && &o == original)
    {
        return Err("The original skill receipt is missing or has changed.".into());
    }
    Ok((destination, vault))
}

pub(super) fn reverse(tools: &[Target], pair: &history::Change) -> Result<Undo> {
    let original = pair
        .original
        .as_ref()
        .ok_or("Missing original skill receipt.")?;
    let tool = tools
        .iter()
        .find(|tool| tool.id == pair.target)
        .ok_or("Unknown CLI.")?;
    let (destination, vault) = receipt(tool, pair, original)?;
    let archive = vault.join("files");
    if pair.installed {
        if !editable(tool, &destination)
            || exists(&archive)
            || !protection::active(std::iter::once(destination.as_path())).is_empty()
        {
            return Err("The restored skill has changed location or is in use.".into());
        }
        move_original(&destination, &archive)?;
    } else {
        if tool
            .install_roots()
            .chain(tool.extra_roots.iter().map(PathBuf::as_path))
            .any(|root| exists(&root.join(&pair.slug)))
            || !real_directory(&archive)
        {
            return Err(
                "The original directory is occupied or the archived skill is unavailable.".into(),
            );
        }
        move_original(&archive, &destination)?;
    }
    Ok(step(history::Change {
        installed: !pair.installed,
        ..pair.clone()
    }))
}

pub(super) fn expire(tools: &[Target], pair: &history::Change) {
    if let Some(original) = &pair.original
        && let Some(tool) = tools.iter().find(|tool| tool.id == pair.target)
        && let Ok((_, vault)) = receipt(tool, pair, original)
    {
        // This directory was allocated exclusively to this uninstall operation.
        let data = vault.join("files");
        if !exists(&data) || (real_directory(&data) && fs::remove_dir_all(data).is_ok()) {
            let _ = fs::remove_file(vault.join("receipt.json"));
            let _ = fs::remove_dir(vault);
        }
    }
}
