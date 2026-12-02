//! Install the bundled Terminal command without overwriting an unrelated executable.
//! The receipt and the optional SSH compatibility payload are committed under one lock.
use super::digest_hex;
use serde::Deserialize;
use std::{
    ffi::OsString,
    fs,
    io::{self, BufRead, Write},
    path::{Path, PathBuf},
};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Request {
    bundled: PathBuf,
    destination: PathBuf,
    data_directory: PathBuf,
    replacing_executable: Option<PathBuf>,
}

pub(super) fn command(request: Request) -> crate::Result<()> {
    let destination = &request.destination;
    let bin = destination
        .parent()
        .ok_or("Invalid installation directory.")?;
    fs::create_dir_all(bin)?;
    let lock = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(bin.join(".token-usage-install.lock"))?;
    lock.lock()?;
    let contents = fs::read(&request.bundled)?;
    let hash = digest_hex(&contents);
    let marker = bin.join(".token-usage-installed");
    let identical = match fs::symlink_metadata(destination) {
        Ok(m) if !m.is_file() => {
            return Err(
                "A different file already exists at the Terminal installation path.".into(),
            );
        }
        Ok(_) => {
            let current = digest_hex(&fs::read(destination)?);
            if hash != current
                && fs::read_to_string(&marker).as_deref().ok() != Some(&current)
                && request.replacing_executable.as_deref() != Some(destination)
            {
                return Err(
                    "An unmanaged token-usage executable already exists at the installation path."
                        .into(),
                );
            }
            hash == current
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => false,
        Err(e) => return Err(e.into()),
    };
    let old = fs::read_to_string(&marker).ok();
    let mut new_file = tempfile::NamedTempFile::new_in(bin)?;
    if !identical {
        new_file.write_all(&contents)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            new_file
                .as_file()
                .set_permissions(fs::Permissions::from_mode(0o755))?;
        }
        new_file.as_file().sync_all()?;
    }
    let mut receipt = tempfile::NamedTempFile::new_in(bin)?;
    write!(receipt, "{hash}")?;
    receipt.as_file().sync_all()?;
    let payload = request
        .bundled
        .parent()
        .ok_or("Invalid bundled executable.")?
        .join("RemoteAgent");
    let installed = request.data_directory.join("RemoteAgent");
    // A standalone installation no longer lives beside its app's offline SSH workers.
    if let Some(distribution) = payload.parent() {
        cache_workers(&distribution.join("bin"), &request.data_directory)?;
    }
    let staged = stage_payload(&payload, &installed)?;
    if let Some(staged) = &staged {
        exchange_directory(staged.path(), &installed)?
    }
    let result = (|| -> crate::Result<()> {
        if old.as_deref() != Some(&hash) {
            receipt.persist(&marker)?;
        }
        if !identical {
            new_file.persist(destination)?;
        }
        Ok(())
    })();
    if result.is_err() {
        if let Some(staged) = &staged {
            exchange_directory(staged.path(), &installed)?
        }
        if let Some(old) = old {
            fs::write(&marker, old)?;
        } else if marker.exists() {
            fs::remove_file(&marker)?;
        }
    }
    result
}

fn equal_files(a: &Path, b: &Path) -> io::Result<bool> {
    let mut a = io::BufReader::new(fs::File::open(a)?);
    let mut b = io::BufReader::new(fs::File::open(b)?);
    loop {
        let left = a.fill_buf()?;
        let right = b.fill_buf()?;
        let length = left.len().min(right.len());
        if length == 0 {
            return Ok(left.is_empty() && right.is_empty());
        }
        if left[..length] != right[..length] {
            return Ok(false);
        }
        a.consume(length);
        b.consume(length);
    }
}

fn cache_workers(source: &Path, data: &Path) -> crate::Result<()> {
    if !source.is_dir() {
        return Ok(());
    }
    for variant in crate::ssh::VARIANTS {
        let name = crate::ssh::bin_name(variant);
        let bundled = source.join(variant).join(name);
        if !fs::symlink_metadata(&bundled).is_ok_and(|m| m.is_file()) {
            continue;
        }
        fs::create_dir_all(data)?;
        let mut folder = data.to_owned();
        for component in ["RemoteWorkers", env!("CARGO_PKG_VERSION"), variant] {
            folder.push(component);
            if let Err(error) = fs::create_dir(&folder)
                && (error.kind() != io::ErrorKind::AlreadyExists
                    || !fs::symlink_metadata(&folder)?.is_dir())
            {
                return Err(error.into());
            }
        }
        let target = folder.join(name);
        if fs::symlink_metadata(&target).is_ok_and(|m| m.is_file())
            && equal_files(&bundled, &target)?
        {
            continue;
        }
        let mut staged = tempfile::NamedTempFile::new_in(folder)?;
        io::copy(&mut fs::File::open(&bundled)?, &mut staged)?;
        staged.as_file().sync_all()?;
        staged.persist(target)?;
    }
    Ok(())
}

fn stage_payload(source: &Path, installed: &Path) -> crate::Result<Option<tempfile::TempDir>> {
    if !source.exists() {
        return Ok(None);
    }
    let names = ["token-usage-native"];
    let files: Vec<_> = names
        .into_iter()
        .filter(|name| source.join(name).is_file())
        .collect();
    let actual: Vec<OsString> = match fs::symlink_metadata(installed) {
        Ok(meta) if meta.is_dir() => fs::read_dir(installed)?
            .map(|entry| entry.map(|item| item.file_name()))
            .collect::<io::Result<_>>()?,
        Ok(_) => return Err("The managed remote-agent location is not a directory.".into()),
        Err(e) if e.kind() == io::ErrorKind::NotFound => vec![],
        Err(e) => return Err(e.into()),
    };
    if installed.is_dir()
        && actual.len() == files.len()
        && files.iter().all(|name| {
            let path = installed.join(name);
            fs::symlink_metadata(&path).is_ok_and(|meta| meta.is_file())
                && equal_files(&source.join(name), &path).unwrap_or(false)
        })
    {
        return Ok(None);
    }
    let parent = installed
        .parent()
        .ok_or("Invalid remote-agent directory.")?;
    fs::create_dir_all(parent)?;
    let staging = tempfile::Builder::new()
        .prefix(".RemoteAgent-")
        .tempdir_in(parent)?;
    for name in files {
        fs::copy(source.join(name), staging.path().join(name))?;
    }
    Ok(Some(staging))
}

// A new installation moves the staging directory. An upgrade atomically exchanges both
// directories so another collector always sees a complete payload, even during an update.
fn exchange_directory(from: &Path, to: &Path) -> crate::Result<()> {
    if !from.exists() {
        fs::rename(to, from)?;
        return Ok(());
    }
    if !to.exists() {
        fs::rename(from, to)?;
        return Ok(());
    }
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;
        let from = CString::new(from.as_os_str().as_bytes())?;
        let to = CString::new(to.as_os_str().as_bytes())?;
        // SAFETY: both arguments point to live NUL-terminated path strings.
        if unsafe { libc::renamex_np(from.as_ptr(), to.as_ptr(), libc::RENAME_SWAP) } != 0 {
            return Err(io::Error::last_os_error().into());
        }
        Ok(())
    }
    #[cfg(not(target_os = "macos"))]
    {
        let parent = to.parent().ok_or("Invalid remote-agent directory.")?;
        let scratch = tempfile::tempdir_in(parent)?;
        let previous = scratch.path().join("old");
        fs::rename(to, &previous)?;
        if let Err(e) = fs::rename(from, to) {
            fs::rename(previous, to)?;
            return Err(e.into());
        }
        fs::rename(previous, from)?;
        Ok(())
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn install_preserves_unmanaged_binary_and_refreshes_managed_resources() {
        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("src");
        fs::create_dir_all(src.join("RemoteAgent")).unwrap();
        let cmd = src.join("token-usage");
        fs::write(&cmd, b"new").unwrap();
        fs::create_dir_all(src.join("bin/linux-x64")).unwrap();
        fs::write(src.join("bin/linux-x64/token-usage"), b"worker").unwrap();
        fs::write(src.join("RemoteAgent/token-usage-native"), b"adapter").unwrap();
        let bin = dir.path().join("bin");
        fs::create_dir(&bin).unwrap();
        let dest = bin.join("token-usage");
        let data = dir.path().join("data");
        let request = || Request {
            bundled: cmd.clone(),
            destination: dest.clone(),
            data_directory: data.clone(),
            replacing_executable: None,
        };
        fs::write(&dest, b"unmanaged").unwrap();
        assert!(command(request()).is_err());
        assert_eq!(fs::read(&dest).unwrap(), b"unmanaged");
        assert!(!data.exists());
        fs::remove_file(&dest).unwrap();
        command(request()).unwrap();
        assert_eq!(fs::read(&dest).unwrap(), b"new");
        let worker = data
            .join("RemoteWorkers")
            .join(env!("CARGO_PKG_VERSION"))
            .join("linux-x64/token-usage");
        assert_eq!(fs::read(&worker).unwrap(), b"worker");
        fs::write(src.join("bin/linux-x64/token-usage"), b"updated worker").unwrap();
        assert_eq!(
            fs::read(data.join("RemoteAgent/token-usage-native")).unwrap(),
            b"adapter"
        );
        fs::write(src.join("RemoteAgent/token-usage-native"), b"updated").unwrap();
        command(request()).unwrap();
        assert_eq!(
            fs::read(data.join("RemoteAgent/token-usage-native")).unwrap(),
            b"updated"
        );
        assert_eq!(fs::read(worker).unwrap(), b"updated worker");
        fs::write(&cmd, b"upgraded").unwrap();
        command(request()).unwrap();
        assert_eq!(fs::read(dest).unwrap(), b"upgraded");
    }
}
