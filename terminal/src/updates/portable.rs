use super::{Release, archive, digest_hex};
use std::{
    env, fs,
    io::{Cursor, Read, Write},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::{Duration, Instant},
};
use zip::ZipArchive;
const ROOTS: &[&str] = &["All-Token-Usage-server", "Clis-Token-Usage-server"];
fn variant() -> crate::Result<String> {
    let os = match env::consts::OS {
        "macos" => "macos",
        "linux" => "linux",
        "windows" => "windows",
        _ => return Err("Unsupported Terminal operating system.".into()),
    };
    let arch = match env::consts::ARCH {
        "aarch64" => "arm64",
        "x86_64" => "x64",
        _ => return Err("Unsupported Terminal architecture.".into()),
    };
    Ok(format!("{os}-{arch}"))
}

fn regular(path: &Path) -> bool {
    fs::symlink_metadata(path).is_ok_and(|m| m.is_file())
}

pub(super) fn extract(
    archive: &mut ZipArchive<Cursor<&[u8]>>,
    member: &str,
    file: &Path,
    maximum: u64,
) -> crate::Result<()> {
    let entry = archive.by_name(member)?;
    if !entry.is_file()
        || entry
            .unix_mode()
            .is_some_and(|mode| !matches!(mode & 0o170000, 0 | 0o100000))
        || entry.size() == 0
        || entry.size() > maximum
    {
        return Err("Invalid file in the signed Terminal archive.".into());
    }
    let size = entry.size();
    let mut input = entry.take(size + 1);
    let mut output = fs::File::create_new(file)?;
    if std::io::copy(&mut input, &mut output)? != size {
        return Err("Invalid unpacked Terminal file size.".into());
    }
    output.sync_all()?;
    Ok(())
}
fn stage(data: &[u8], staging: &Path, variant: &str, exe_name: &str) -> crate::Result<Vec<String>> {
    let mut archive = ZipArchive::new(Cursor::new(data))?;
    let roots: Vec<_> = ROOTS
        .iter()
        .filter(|root| {
            archive
                .index_for_name(&format!("{root}/bin/{variant}/{exe_name}"))
                .is_some()
        })
        .collect();
    let [root] = roots.as_slice() else {
        return Err("The signed archive is missing a unique binary for this platform.".into());
    };
    let mut files = Vec::new();
    for peer in crate::ssh::VARIANTS {
        let name = crate::ssh::bin_name(peer);
        let relative = format!("bin/{peer}/{name}");
        let member = format!("{root}/{relative}");
        if archive.index_for_name(&member).is_none() {
            continue;
        }
        let target = staging.join(&relative);
        fs::create_dir_all(target.parent().unwrap())?;
        extract(&mut archive, &member, &target, 100_000_000)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&target, fs::Permissions::from_mode(0o755))?;
        }
        files.push(relative);
    }
    let exe = staging.join(exe_name);
    extract(
        &mut archive,
        &format!("{root}/bin/{variant}/{exe_name}"),
        &exe,
        100_000_000,
    )?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(exe, fs::Permissions::from_mode(0o755))?;
    }
    Ok(files)
}
fn version_matches(binary: &Path, version: &str) -> crate::Result<()> {
    let mut child = Command::new(binary)
        .arg("--version")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let end = Instant::now() + Duration::from_secs(10);
    loop {
        if let Some(status) = child.try_wait()? {
            let mut text = String::new();
            child
                .stdout
                .take()
                .unwrap()
                .take(1024)
                .read_to_string(&mut text)?;
            if !status.success() || text.trim() != format!("token-usage {version}") {
                return Err(
                    "The staged Terminal version does not match the signed release.".into(),
                );
            }
            return Ok(());
        }
        if Instant::now() >= end {
            let _ = child.kill();
            let _ = child.wait();
            return Err("The staged Terminal did not return its version.".into());
        }
        std::thread::sleep(Duration::from_millis(15));
    }
}
fn eligible(exe: &Path, receipt: &Path) -> crate::Result<String> {
    if !regular(exe) || !regular(receipt) {
        return Err("Run the installed portable Terminal to update it.".into());
    }
    let digest = digest_hex(&fs::read(exe)?);
    if fs::read_to_string(receipt)?.trim().to_ascii_lowercase() != digest {
        return Err("The installed Terminal checksum does not match its receipt.".into());
    }
    Ok(digest)
}

// Unix can atomically replace a mapped executable. Windows requires renaming its old image first.
fn replace(entries: &[(PathBuf, PathBuf)], backup: &Path) -> crate::Result<()> {
    let mut applied: Vec<(PathBuf, Option<PathBuf>)> = Vec::new();
    let result = (|| -> crate::Result<()> {
        for (index, (staged, target)) in entries.iter().enumerate() {
            let old = match fs::symlink_metadata(target) {
                Ok(meta) if meta.is_file() => {
                    let old = if cfg!(windows)
                        && target.file_name().is_some_and(|n| n == "token-usage.exe")
                    {
                        // The previous process may keep the mapped binary open until it exits.
                        // Reuse this path so successful updates leave at most one old image.
                        target.with_file_name(".token-usage-previous.exe")
                    } else {
                        backup.join(format!("previous-{index}"))
                    };
                    #[cfg(windows)]
                    {
                        if old.exists() {
                            fs::remove_file(&old)?;
                        }
                        fs::rename(target, &old)?;
                    }
                    #[cfg(not(windows))]
                    {
                        if fs::hard_link(target, &old).is_err() {
                            fs::copy(target, &old)?;
                        }
                    }
                    Some(old)
                }
                Ok(_) => return Err("The update destination is not a regular file.".into()),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
                Err(e) => return Err(e.into()),
            };
            applied.push((target.clone(), old));
            fs::rename(staged, target)?;
        }
        Ok(())
    })();
    if result.is_err() {
        for (target, old) in applied.into_iter().rev() {
            if regular(&target) {
                fs::remove_file(&target)?;
            }
            if let Some(old) = old {
                fs::rename(old, target)?;
            }
        }
    }
    result
}
pub(super) fn install(release: &Release) -> crate::Result<()> {
    let exe = env::current_exe()?;
    let parent = exe.parent().ok_or("Invalid Terminal install location.")?;
    let runtime = if cfg!(windows) {
        parent.to_owned()
    } else {
        parent.join(".token-usage-runtime")
    };
    let exe_name = if cfg!(windows) {
        "token-usage.exe"
    } else {
        "token-usage"
    };
    if exe.file_name().is_none_or(|s| s != exe_name) {
        return Err("Run the installed portable Terminal to update it.".into());
    }
    let receipt = runtime.join("terminal.sha256");
    let current = eligible(&exe, &receipt)?;
    let variant = variant()?;
    let preferred = format!("All-Token-Usage-terminal-{variant}.zip");
    let name = [
        preferred.as_str(),
        "All-Token-Usage-server.zip",
        "Clis-Token-Usage-server.zip",
    ]
    .into_iter()
    .find(|name| {
        release
            .github_assets
            .iter()
            .flatten()
            .any(|a| a.name == *name && a.state == "uploaded")
    })
    .ok_or("The signed release has no portable Terminal for this platform.")?;
    let bytes = archive(release, name)?;
    let staging = tempfile::Builder::new()
        .prefix(".token-usage-update-")
        .tempdir_in(&runtime)?;
    let mut entries: Vec<_> = stage(&bytes, staging.path(), &variant, exe_name)?
        .into_iter()
        .map(|name| (staging.path().join(&name), runtime.join(&name)))
        .collect();
    drop(bytes);
    let replacement = staging.path().join(exe_name);
    version_matches(&replacement, &release.version)?;
    let mut marker = fs::File::create_new(staging.path().join("terminal.sha256"))?;
    writeln!(marker, "{}", digest_hex(&fs::read(&replacement)?))?;
    marker.sync_all()?;
    drop(marker);
    let lock = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(runtime.join(".update.lock"))?;
    lock.lock()?;
    if eligible(&exe, &receipt)? != current {
        return Err("Another process updated the Terminal command.".into());
    }
    // Only fixed, enumerated peer paths can reach the installer. Refuse a symlink
    // masquerading as one of the managed peer directories.
    for (_, target) in &entries {
        let parent = target.parent().ok_or("Invalid installed peer path.")?;
        for dir in [runtime.join("bin"), parent.to_owned()] {
            match fs::symlink_metadata(&dir) {
                Ok(meta) if meta.is_dir() => {}
                Ok(_) => return Err("An installed peer directory is not a directory.".into()),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => fs::create_dir(&dir)?,
                Err(e) => return Err(e.into()),
            }
        }
    }
    entries.push((replacement, exe));
    entries.push((staging.path().join("terminal.sha256"), receipt));
    replace(&entries, staging.path())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rollback_restores_prior_files_and_rejects_nonregular_targets() {
        let dir = tempfile::tempdir().unwrap();
        let p = |s: &str| dir.path().join(s);
        fs::write(p("old"), b"first").unwrap();
        fs::write(p("next"), b"second").unwrap();
        fs::create_dir(p("conflict")).unwrap();
        let files = [(p("next"), p("old")), (p("next-again"), p("conflict"))];
        assert!(replace(&files, dir.path()).is_err());
        assert_eq!(fs::read(p("old")).unwrap(), b"first");
        assert!(p("conflict").is_dir());
    }
    #[test]
    fn stage_only_extracts_files_for_requested_variant() {
        let mut data = Vec::new();
        {
            let mut archive = zip::ZipWriter::new(Cursor::new(&mut data));
            let options = zip::write::SimpleFileOptions::default();
            for (name, bytes) in [
                ("bin/linux-x64/token-usage", "binary"),
                ("bin/windows-x64/token-usage.exe", "other"),
                ("../../outside", "not executable"),
            ] {
                archive
                    .start_file(format!("{}/{name}", ROOTS[0]), options)
                    .unwrap();
                archive.write_all(bytes.as_bytes()).unwrap();
            }
            archive.finish().unwrap();
        }
        let scratch = tempfile::tempdir().unwrap();
        let peer_files = stage(&data, scratch.path(), "linux-x64", "token-usage").unwrap();
        assert_eq!(peer_files.len(), 2);
        assert_eq!(
            fs::read(scratch.path().join("token-usage")).unwrap(),
            b"binary"
        );
        assert_eq!(
            fs::read(scratch.path().join("bin/windows-x64/token-usage.exe")).unwrap(),
            b"other"
        );
        assert!(!scratch.path().join("outside").exists());
        assert_eq!(fs::read_dir(scratch.path()).unwrap().count(), 2);
    }
}
