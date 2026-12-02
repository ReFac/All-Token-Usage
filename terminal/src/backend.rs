use serde::Deserialize;
use serde_json::Value;
use std::{
    env,
    ffi::{OsStr, OsString},
    io,
    path::{Path, PathBuf},
    process::{Command, Stdio},
};

const BRIDGE: &str = if cfg!(windows) {
    "token-usage-bridge.exe"
} else {
    "token-usage-bridge"
};

pub struct Backend {
    frontend: PathBuf,
    implementation: Option<Implementation>,
}

enum Implementation {
    Native(PathBuf),
    Frozen(PathBuf),
    Python(PathBuf),
}

#[derive(Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Preparation {
    pub plan_quota: Vec<Value>,
    pub quota_text: String,
}

impl Backend {
    pub fn locate(data: Option<&Path>) -> io::Result<Self> {
        let frontend = env::current_exe()?;
        let implementation =
            if let Some(path) = env::var_os("TOKEN_USAGE_CLI_BACKEND").map(PathBuf::from) {
                let selected = if path.extension() == Some(OsStr::new("py")) {
                    Implementation::Python(path)
                } else if path.file_name() == Some(OsStr::new(BRIDGE)) {
                    Implementation::Frozen(path)
                } else {
                    Implementation::Native(path)
                };
                Some(selected)
            } else {
                let parent = frontend
                    .parent()
                    .expect("Executable has no parent directory");
                let native_paths = [
                    parent.join("RemoteAgent/token-usage-native"),
                    parent.join("token-usage-native"),
                    data.unwrap_or(parent)
                        .join("RemoteAgent/token-usage-native"),
                ];
                let portable_paths = [
                    parent.join(".token-usage-runtime/token_usage.py"),
                    parent.join("token_usage.py"),
                    parent.join("remote/token_usage.py"),
                ];
                if cfg!(target_os = "macos")
                    && let Some(path) = native_paths.into_iter().find(|path| path.is_file())
                {
                    Some(Implementation::Native(path))
                } else if parent.join(BRIDGE).is_file() {
                    Some(Implementation::Frozen(parent.join(BRIDGE)))
                } else {
                    portable_paths
                        .into_iter()
                        .find(|path| path.is_file())
                        .map(Implementation::Python)
                }
            };
        Ok(Self {
            frontend,
            implementation,
        })
    }

    pub fn native(&self) -> bool {
        match self.implementation {
            Some(Implementation::Native(_)) => cfg!(target_os = "macos"),
            Some(_) => false,
            None => cfg!(target_os = "macos"),
        }
    }

    fn command(&self) -> io::Result<Command> {
        let mut process = match &self.implementation {
            Some(Implementation::Native(path)) => Command::new(path),
            Some(Implementation::Frozen(path)) => {
                let mut process = Command::new(path);
                process.arg("--cli");
                process
            }
            Some(Implementation::Python(path)) => {
                let interpreter = path.with_file_name("python.path");
                let mut process = if let Ok(interpreter) = std::fs::read_to_string(interpreter) {
                    Command::new(interpreter.trim_end_matches(['\r', '\n']))
                } else if let Some(interpreter) = env::var_os("TOKEN_USAGE_PYTHON") {
                    Command::new(interpreter)
                } else if cfg!(windows) {
                    let mut process = Command::new("py.exe");
                    process.arg("-3");
                    process
                } else {
                    Command::new("python3")
                };
                process.arg(path);
                process.env("PYTHONUTF8", "1");
                process
            }
            None => {
                return Err(io::Error::new(
                    io::ErrorKind::NotFound,
                    "The usage adapter is missing. Install the complete Terminal package.",
                ));
            }
        };
        process.env("TOKEN_USAGE_FRONTEND", &self.frontend);
        Ok(process)
    }

    pub fn prepare(
        &self,
        kind: &str,
        provider: Option<&str>,
        cached: bool,
        text: bool,
    ) -> io::Result<(i32, Preparation)> {
        let mut process = self.command()?;
        process.args([
            "__prepare-rust-report",
            if kind == "overview" {
                "overview"
            } else {
                "usage"
            },
        ]);
        if cached {
            process.arg("--cached");
        }
        if text {
            process.arg("--text");
        }
        if let Some(provider) = provider {
            process.args(["--provider", provider]);
        }
        let output = process
            .stdin(Stdio::null())
            .stderr(Stdio::inherit())
            .output()?;
        if !output.status.success() {
            return Ok((exit_code(output.status), Preparation::default()));
        }
        let metadata = serde_json::from_slice(&output.stdout).map_err(io::Error::other)?;
        Ok((0, metadata))
    }

    pub fn run(&self, args: &[OsString]) -> io::Result<i32> {
        let mut process = self.command()?;
        process.args(args);
        #[cfg(unix)]
        {
            use std::os::unix::process::CommandExt;
            Err(process.exec())
        }
        #[cfg(not(unix))]
        {
            Ok(exit_code(process.status()?))
        }
    }
}

fn exit_code(status: std::process::ExitStatus) -> i32 {
    #[cfg(unix)]
    {
        use std::os::unix::process::ExitStatusExt;
        status
            .code()
            .unwrap_or_else(|| 128 + status.signal().unwrap_or(1))
    }
    #[cfg(not(unix))]
    status.code().unwrap_or(1)
}
