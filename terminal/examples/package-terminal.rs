//! Build a Terminal release archive from already compiled platform binaries.
use std::{
    collections::BTreeMap,
    env,
    error::Error,
    ffi::OsStr,
    fs::{self, File},
    io::{self, BufWriter, Write},
    path::{Path, PathBuf},
    process::ExitCode,
};
use zip::{CompressionMethod, ZipWriter, write::SimpleFileOptions};

const VARIANTS: [&str; 5] = [
    "macos-arm64",
    "linux-x64",
    "linux-arm64",
    "windows-x64",
    "windows-arm64",
];
const PAYLOAD: [(&str, &str); 7] = [
    ("remote/install.sh", "install.sh"),
    ("remote/install.ps1", "install.ps1"),
    ("remote/README.md", "README.md"),
    ("remote/SOURCE_FORMATS.md", "SOURCE_FORMATS.md"),
    ("LICENSE", "LICENSE"),
    ("Packaging/Licenses/Zstandard.txt", "Zstandard-LICENSE"),
    (
        "Sources/UsageApp/ProviderLogos/TokenTracker-LICENSE.txt",
        "TokenTracker-LICENSE.txt",
    ),
];
const USAGE: &str = "Usage: package-terminal --output FILE [--binary PLATFORM=PATH]... [--binary-directory DIRECTORY]";
type Result<T> = std::result::Result<T, Box<dyn Error>>;

fn executable(platform: &str) -> &'static str {
    if platform.starts_with("windows-") {
        "token-usage.exe"
    } else {
        "token-usage"
    }
}

fn add(
    archive: &mut ZipWriter<BufWriter<&mut File>>,
    source: &Path,
    name: &str,
    executable: bool,
) -> Result<()> {
    let mut file = File::open(source)
        .map_err(|err| io::Error::new(err.kind(), format!("{}: {err}", source.display())))?;
    let opts = SimpleFileOptions::default()
        .compression_method(CompressionMethod::Deflated)
        .compression_level(Some(6))
        .large_file(file.metadata()?.len() >= u32::MAX as u64)
        .unix_permissions(if executable { 0o755 } else { 0o644 });
    archive.start_file(format!("All-Token-Usage-server/{name}"), opts)?;
    io::copy(&mut file, archive)?;
    Ok(())
}

fn split_equals(value: &OsStr) -> Option<(&OsStr, &OsStr)> {
    let bytes = value.as_encoded_bytes();
    let index = bytes.iter().position(|&b| b == b'=')?;
    // Both substrings come from one OsStr, split immediately before/after ASCII '='.
    // These are valid encoding boundaries even for a non-Unicode source filename.
    Some(unsafe {
        (
            OsStr::from_encoded_bytes_unchecked(&bytes[..index]),
            OsStr::from_encoded_bytes_unchecked(&bytes[index + 1..]),
        )
    })
}

fn run() -> Result<()> {
    let mut args = env::args_os().skip(1);
    let mut output = None;
    let mut directory = None;
    let mut explicit = BTreeMap::new();
    while let Some(option) = args.next() {
        let (flag, inline) =
            split_equals(&option).map_or((option.as_os_str(), None), |(f, v)| (f, Some(v)));
        if flag == "--help" || flag == "-h" {
            println!("{USAGE}\nPlatforms: {}", VARIANTS.join(", "));
            return Ok(());
        }
        if !["--output", "--binary-directory", "--binary"]
            .iter()
            .any(|v| flag == *v)
        {
            return Err(format!("Unknown option: {}\n{USAGE}", flag.to_string_lossy()).into());
        }
        let value = inline
            .map(OsStr::to_owned)
            .or_else(|| args.next())
            .filter(|v| !v.is_empty() && !v.as_encoded_bytes().starts_with(b"--"))
            .ok_or_else(|| format!("Missing value for {}.", flag.to_string_lossy()))?;
        match flag.to_str() {
            Some("--output") => output = Some(PathBuf::from(value)),
            Some("--binary-directory") => directory = Some(PathBuf::from(value)),
            _ => {
                let (platform, path) =
                    split_equals(&value).ok_or("--binary requires PLATFORM=PATH")?;
                let platform = VARIANTS
                    .iter()
                    .copied()
                    .find(|v| platform == *v)
                    .ok_or("Unknown Terminal platform.")?;
                let path = PathBuf::from(path);
                if !path.is_file() {
                    return Err(format!("Missing Terminal binary: {}", path.display()).into());
                }
                explicit.insert(platform, path);
            }
        }
    }
    let output = output.ok_or(USAGE)?;
    if let Some(dir) = directory {
        for platform in VARIANTS {
            let path = dir.join(platform).join(executable(platform));
            if path.is_file() {
                explicit.entry(platform).or_insert(path);
            }
        }
    }
    if explicit.is_empty() {
        return Err("Choose at least one Rust binary to package.".into());
    }
    let parent = output
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    fs::create_dir_all(parent)?;
    let mut temporary = tempfile::Builder::new();
    temporary.prefix(".all-token-usage-");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        temporary.permissions(fs::Permissions::from_mode(0o666));
    }
    let mut staged = temporary.tempfile_in(parent)?;
    let mut archive = ZipWriter::new(BufWriter::new(staged.as_file_mut()));
    let root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .expect("repository root");
    for (source, name) in PAYLOAD {
        add(&mut archive, &root.join(source), name, name == "install.sh")?;
    }
    for (platform, path) in explicit {
        add(
            &mut archive,
            &path,
            &format!("bin/{platform}/{}", executable(platform)),
            true,
        )?;
    }
    archive.finish()?.flush()?;
    staged.persist(&output)?;
    Ok(())
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("{error}");
            ExitCode::FAILURE
        }
    }
}
