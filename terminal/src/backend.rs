//! Platform integration for replacing and relaunching an installed macOS app bundle.
#[cfg(target_os = "macos")]
use std::env;
#[cfg(target_os = "macos")]
use std::{ffi::OsString, os::unix::process::CommandExt, path::PathBuf, process::Command};
use std::{io, path::Path};

pub struct Backend {
    #[cfg(target_os = "macos")]
    installer: Option<PathBuf>,
    native: bool,
}

impl Backend {
    pub fn locate(data: Option<&Path>) -> io::Result<Self> {
        #[cfg(not(target_os = "macos"))]
        {
            let _ = data;
            Ok(Self { native: false })
        }
        #[cfg(target_os = "macos")]
        {
            let exe = env::current_exe()?;
            let parent = exe
                .parent()
                .ok_or_else(|| io::Error::other("Missing executable directory."))?;
            // Portable installs retain their historical wire format when migrated in place.
            let portable = env::var_os("TOKEN_USAGE_CLI_BACKEND")
                .is_some_and(|path| Path::new(&path).extension().is_some_and(|ext| ext == "py"))
                || parent.join(".token-usage-runtime").is_dir()
                || parent.join("token_usage.py").is_file();
            let installer = [
                parent.join("RemoteAgent/token-usage-native"),
                parent.join("token-usage-native"),
                data.unwrap_or(parent)
                    .join("RemoteAgent/token-usage-native"),
            ]
            .into_iter()
            .find(|p| p.is_file());
            Ok(Self {
                installer,
                native: !portable,
            })
        }
    }
    pub fn native(&self) -> bool {
        self.native
    }
    #[cfg(target_os = "macos")]
    pub fn has_macos_installer(&self) -> bool {
        self.native && self.installer.is_some()
    }
    #[cfg(target_os = "macos")]
    pub fn run(&self, args: &[OsString]) -> io::Result<i32> {
        let exe = self
            .installer
            .as_ref()
            .ok_or_else(|| io::Error::other("The macOS app installer is unavailable."))?;
        Err(Command::new(exe)
            .args(args)
            .env("TOKEN_USAGE_FRONTEND", env::current_exe()?)
            .exec())
    }
}
