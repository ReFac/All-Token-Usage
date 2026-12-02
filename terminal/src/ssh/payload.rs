use super::{Remote, Result};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use ring::digest::{Context, SHA256};
use std::collections::BTreeMap;
use std::env;
use std::fmt::Write as _;
use std::fs::File;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, SystemTime};

pub(crate) const VARIANTS: [&str; 5] = [
    "macos-arm64",
    "linux-x64",
    "linux-arm64",
    "windows-x64",
    "windows-arm64",
];
const MAX_BINARY: u64 = 128 * 1024 * 1024;
fn hex(bytes: &[u8]) -> String {
    let mut s = String::new();
    for b in bytes {
        write!(s, "{b:02x}").unwrap();
    }
    s
}
fn own_variant() -> Option<&'static str> {
    match (env::consts::OS, env::consts::ARCH) {
        ("macos", "aarch64") => Some("macos-arm64"),
        ("linux", "x86_64") => Some("linux-x64"),
        ("linux", "aarch64") => Some("linux-arm64"),
        ("windows", "x86_64") => Some("windows-x64"),
        ("windows", "aarch64") => Some("windows-arm64"),
        _ => None,
    }
}
pub(crate) fn bin_name(variant: &str) -> &'static str {
    if variant.starts_with("windows-") {
        "token-usage.exe"
    } else {
        "token-usage"
    }
}
struct Binary {
    path: PathBuf,
    sha: String,
}
fn binary(path: PathBuf) -> Option<Binary> {
    let mut file = File::open(&path).ok()?;
    let metadata = file.metadata().ok()?;
    if !metadata.is_file() || metadata.len() == 0 || metadata.len() > MAX_BINARY {
        return None;
    }
    // The scheduler polls repeatedly from one process. Only hash a package again if the file changed.
    type DigestCache = BTreeMap<PathBuf, (SystemTime, u64, String)>;
    static KNOWN: OnceLock<Mutex<DigestCache>> = OnceLock::new();
    let known = KNOWN.get_or_init(Default::default);
    let revision = metadata.modified().ok()?;
    if let Ok(cache) = known.lock()
        && let Some((mtime, len, sha)) = cache.get(&path)
        && *mtime == revision
        && *len == metadata.len()
    {
        return Some(Binary {
            path,
            sha: sha.clone(),
        });
    }
    let mut digest = Context::new(&SHA256);
    let mut buf = [0; 65536];
    loop {
        let n = file.read(&mut buf).ok()?;
        if n == 0 {
            break;
        }
        digest.update(&buf[..n]);
    }
    let sha = hex(digest.finish().as_ref());
    if let Ok(mut cache) = known.lock() {
        if cache.len() >= 32 {
            cache.clear();
        }
        cache.insert(path.clone(), (revision, metadata.len(), sha.clone()));
    }
    Some(Binary { path, sha })
}
fn binaries(directory: Option<&Path>) -> BTreeMap<&'static str, Binary> {
    let exe = env::current_exe().ok();
    let mut roots: Vec<_> = env::var_os("TOKEN_USAGE_REMOTE_BIN_DIR")
        .into_iter()
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .collect();
    for dir in directory
        .map(Path::to_owned)
        .into_iter()
        .chain(env::var_os("TOKEN_USAGE_RUNTIME_DIR").map(PathBuf::from))
        .chain(exe.as_ref().and_then(|p| p.parent()).map(Path::to_owned))
    {
        roots.push(dir.join("bin"));
        roots.push(dir.join(".token-usage-runtime/bin"));
        if let Some(parent) = dir.parent() {
            roots.push(parent.join("bin"));
        }
    }
    if let Ok(root) = crate::store::directory() {
        roots.push(root.join("RemoteWorkers").join(env!("CARGO_PKG_VERSION")));
    }
    VARIANTS
        .into_iter()
        .filter_map(|v| {
            let path = roots
                .iter()
                .map(|r| r.join(v).join(bin_name(v)))
                .find(|p| p.is_file())
                .or_else(|| {
                    exe.as_ref()
                        .filter(|p| {
                            Some(v) == own_variant()
                                && p.file_name().is_some_and(|n| n == bin_name(v))
                        })
                        .cloned()
                })?;
            Some((v, binary(path)?))
        })
        .collect()
}
pub(super) fn prefix(runner: &[String]) -> Result<Vec<String>> {
    match runner {
        [tag, platform, id] if tag == "@atu-native-v1" => {
            if platform == "installed" && id == "current" {
                return Ok(vec!["token-usage".into(), "agent".into()]);
            }
            if !VARIANTS.contains(&platform.as_str())
                || id.len() != 64
                || !id.bytes().all(|c| c.is_ascii_hexdigit())
            {
                return Err("Invalid remote collector launcher.".into());
            }
            let command = if platform.starts_with("windows-") {
                format!(r".\.cli-token-usage\ssh\native-{id}\token-usage.exe")
            } else {
                format!("~/.cli-token-usage/ssh/native-{id}/token-usage")
            };
            Ok(vec![command, "agent".into()])
        }
        [installed] if installed == "token-usage-agent" => Ok(vec![installed.clone()]),
        _ => Err("Invalid remote collector launcher.".into()),
    }
}
pub(super) fn invocation(runner: &[String], args: &[String]) -> Result<Vec<String>> {
    let mut command = prefix(runner)?;
    if let [tag, platform, sha] = runner
        && tag == "@atu-native-v1"
        && platform.starts_with("windows-")
    {
        // The remote OpenSSH default shell may be cmd.exe or PowerShell. Resolve the home
        // directory inside PowerShell; avoid relying on the SSH session's working directory.
        let arguments = args
            .iter()
            .map(|s| format!("'{}'", s.replace('\'', "''")))
            .collect::<Vec<_>>()
            .join(" ");
        let script = format!(
            "& (Join-Path $HOME '.cli-token-usage/ssh/native-{sha}/token-usage.exe') agent {arguments}; exit $LASTEXITCODE"
        );
        return Ok(powershell(&script));
    }
    command.extend_from_slice(args);
    Ok(command)
}

fn posix_shell(script: &str) -> [String; 3] {
    // Only static commands and SHA-256 digests enter this script.
    ["sh".into(), "-c".into(), format!("'{script}'")]
}

enum Probe {
    Installed,
    Windows,
    Target(String, bool),
}

fn check(remote: &Remote, command: &[String]) -> Result<Option<String>> {
    let (status, out) = remote.run(command, None, Duration::from_secs(20))?;
    if status == 255 {
        return Err("SSH authentication or host verification failed (exit 255).".into());
    }
    Ok((status == 0).then(|| {
        String::from_utf8_lossy(&out)
            .lines()
            .last()
            .unwrap_or_default()
            .trim()
            .to_owned()
    }))
}

fn platform_reply(reply: Option<String>) -> Option<Probe> {
    let reply = reply?;
    if reply == "ATU_INSTALLED" {
        return Some(Probe::Installed);
    }
    let (state, platform) = reply.split_once(' ')?;
    if !VARIANTS.contains(&platform) || !matches!(state, "ATU_READY" | "ATU_INSTALL") {
        return None;
    }
    Some(Probe::Target(platform.to_owned(), state == "ATU_READY"))
}

fn protocol(skills: bool) -> (&'static str, &'static str) {
    if skills {
        ("agent protocol skills", "ATU-SKILLS-2")
    } else {
        ("agent protocol", "ATU-WORKER-1")
    }
}

fn posix_probe(remote: &Remote, bins: &BTreeMap<&str, Binary>, skills: bool) -> Result<Probe> {
    let (command, expected) = protocol(skills);
    let mut probe = format!(
        r#"if command -v token-usage >/dev/null 2>&1 && [ "$(token-usage {command} 2>/dev/null)" = "{expected}" ]; then echo "ATU_INSTALLED"; exit 0; fi
case "$(uname -sm)" in
"#,
    );
    for (platform, pattern) in [
        ("macos-arm64", "Darwin\\ arm64"),
        ("linux-arm64", "Linux\\ aarch64|Linux\\ arm64"),
        ("linux-x64", "Linux\\ x86_64"),
    ] {
        let digest = bins
            .get(platform)
            .map(|b| b.sha.as_str())
            .unwrap_or("unbundled");
        probe.push_str(&format!(
            "{pattern}) variant={platform}; digest={digest} ;;\n"
        ));
    }
    let capability = if skills {
        r#" && [ "$("$file" agent protocol skills 2>/dev/null)" = "ATU-SKILLS-2" ]"#
    } else {
        ""
    };
    probe.push_str(&format!(r#"*) exit 1 ;;
esac
file="$HOME/.cli-token-usage/ssh/native-$digest/token-usage"
if test "$digest" != "unbundled" && test -x "$file"{capability}; then echo "ATU_READY $variant"; else echo "ATU_INSTALL $variant"; fi"#));
    Ok(platform_reply(check(remote, &posix_shell(&probe))?).unwrap_or(Probe::Windows))
}

fn powershell(script: &str) -> Vec<String> {
    let bytes = script
        .encode_utf16()
        .flat_map(u16::to_le_bytes)
        .collect::<Vec<_>>();
    vec![
        "powershell.exe".into(),
        "-NoLogo".into(),
        "-NoProfile".into(),
        "-NonInteractive".into(),
        "-EncodedCommand".into(),
        STANDARD.encode(&bytes),
    ]
}
fn windows_probe(
    remote: &Remote,
    bins: &BTreeMap<&str, Binary>,
    skills: bool,
) -> Result<Option<Probe>> {
    let x64 = bins
        .get("windows-x64")
        .map(|b| b.sha.as_str())
        .unwrap_or("unbundled");
    let arm = bins
        .get("windows-arm64")
        .map(|b| b.sha.as_str())
        .unwrap_or("unbundled");
    let (command, expected) = protocol(skills);
    let capability = if skills {
        " -and ((& $file agent protocol skills) -eq 'ATU-SKILLS-2')"
    } else {
        ""
    };
    let script = format!(
        r#"$ErrorActionPreference='Stop'
if (Get-Command token-usage.exe -ErrorAction SilentlyContinue) {{ if ((& token-usage.exe {command}) -eq '{expected}') {{ 'ATU_INSTALLED'; exit 0 }} }}
$arch=[Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
switch($arch) {{ 'arm64' {{$sha='{arm}'}} 'x64' {{$sha='{x64}'}} default {{ exit 1 }} }}
$file=Join-Path $HOME ".cli-token-usage/ssh/native-$sha/token-usage.exe"
if ($sha -ne 'unbundled' -and [IO.File]::Exists($file){capability}) {{ "ATU_READY windows-$arch" }} else {{ "ATU_INSTALL windows-$arch" }}"#
    );
    Ok(platform_reply(check(remote, &powershell(&script))?))
}

fn install(remote: &Remote, os: &str, bin: &Binary, skills: bool) -> Result<()> {
    let (protocol_command, expected) = protocol(skills);
    let id = &bin.sha;
    let cmd = if os.starts_with("windows-") {
        let script = format!(
            r#"$ErrorActionPreference='Stop'
$directory=Join-Path $HOME '.cli-token-usage/ssh/native-{id}'
[IO.Directory]::CreateDirectory($directory) | Out-Null
$destination=Join-Path $directory 'token-usage.exe'
$stage=Join-Path $directory ([Guid]::NewGuid().ToString()+'.exe')
try {{
    $output=[IO.File]::Create($stage)
    try {{ [Console]::OpenStandardInput().CopyTo($output) }} finally {{ $output.Dispose() }}
    if ((Get-FileHash -LiteralPath $stage -Algorithm SHA256).Hash -ne '{id}') {{ exit 92 }}
    if ((& $stage {protocol_command}) -ne '{expected}') {{ exit 94 }}
    if (![IO.File]::Exists($destination)) {{
        try {{ [IO.File]::Move($stage,$destination) }} catch {{ if (![IO.File]::Exists($destination)) {{ throw }} }}
    }}
    'ATU_READY'
}} finally {{ if ([IO.File]::Exists($stage)) {{ [IO.File]::Delete($stage) }} }}"#
        );
        powershell(&script)
    } else {
        let script = format!(
            r#"set -eu
umask 077
dest="$HOME/.cli-token-usage/ssh/native-{id}"
mkdir -p "$dest"
tmp=$(mktemp "$dest/.new.XXXXXXXX")
trap "rm -f -- \"\$tmp\"" EXIT
cat > "$tmp"
if command -v sha256sum >/dev/null 2>&1; then hash=$(sha256sum < "$tmp"); else hash=$(shasum -a 256 < "$tmp"); fi
test "${{hash%% *}}" = "{id}"
chmod 700 "$tmp"
test "$("$tmp" {protocol_command})" = "{expected}"
mv -f "$tmp" "$dest/token-usage"
echo ATU_READY"#
        );
        posix_shell(&script).to_vec()
    };
    let (code, out) = remote.run(
        &cmd,
        Some(File::open(&bin.path).map_err(|e| e.to_string())?),
        Duration::from_secs(120),
    )?;
    if code != 0 || String::from_utf8_lossy(&out).lines().last() != Some("ATU_READY") {
        return Err(format!(
            "Could not verify the transferred {os} worker or its agent protocol."
        ));
    }
    Ok(())
}

pub(super) fn prepare(remote: &Remote, directory: Option<&Path>) -> Result<Vec<String>> {
    prepare_capable(remote, directory, false)
}

pub(super) fn prepare_capable(
    remote: &Remote,
    directory: Option<&Path>,
    skills: bool,
) -> Result<Vec<String>> {
    let override_dir = env::var_os("TOKEN_USAGE_REMOTE_AGENT_DIR").map(PathBuf::from);
    let directory = override_dir.as_deref().or(directory);
    if directory.is_some_and(|p| !p.is_absolute()) {
        return Err("Remote collector directory must be absolute.".into());
    }
    let bins = binaries(directory);
    let probe = match posix_probe(remote, &bins, skills)? {
        Probe::Windows => windows_probe(remote, &bins, skills)?,
        p => Some(p),
    };
    if matches!(probe, Some(Probe::Installed)) {
        return Ok(vec![
            "@atu-native-v1".into(),
            "installed".into(),
            "current".into(),
        ]);
    }
    if let Some(Probe::Target(platform, ready)) = &probe
        && let Some(bin) = bins.get(platform.as_str())
    {
        if !ready {
            install(remote, platform, bin, skills)?;
        }
        return Ok(vec![
            "@atu-native-v1".into(),
            platform.clone(),
            bin.sha.clone(),
        ]);
    }
    // Hosts with a working previous collector can continue to serve old snapshots.
    if !skills {
        let (code, _) = remote.run(
            &["token-usage-agent".into(), "--help".into()],
            None,
            Duration::from_secs(10),
        )?;
        if code == 0 {
            return Ok(vec!["token-usage-agent".into()]);
        }
    }
    if let Some(Probe::Target(platform, _)) = probe {
        let dir = crate::store::directory()
            .map_err(|e| e.to_string())?
            .join("RemoteWorkers")
            .join(env!("CARGO_PKG_VERSION"))
            .join(&platform);
        let file = dir.join(bin_name(&platform));
        let release = env!("CARGO_PKG_VERSION");
        let advice = || {
            format!(
                "Install the All Token Usage {release} Terminal for {platform} on the SSH host or provide its signed-release binary in TOKEN_USAGE_REMOTE_BIN_DIR/{platform}/."
            )
        };
        if !file.is_file() {
            crate::updates::peer_binary(&platform, &file)
                .map_err(|e| format!("{} {}", e, advice()))?;
        }
        let bin = binary(file).ok_or_else(advice)?;
        install(remote, &platform, &bin, skills)?;
        return Ok(vec!["@atu-native-v1".into(), platform, bin.sha]);
    }
    Err(format!(
        "Could not identify the host architecture. Install All Token Usage Terminal {} on the SSH host.",
        env!("CARGO_PKG_VERSION")
    ))
}
