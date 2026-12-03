mod payload;
pub(crate) use payload::{VARIANTS, bin_name};
mod readings;
pub(crate) const CODEX_CHECKPOINTS: &str = "codex-remote-checkpoints.json";
pub(crate) use readings::Collected;

use crate::state;
use glob::glob;
use regex::Regex;
use serde_json::{Value, json};
use std::collections::{BTreeSet, HashSet};
use std::env;
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::LazyLock;
use std::time::{Duration, Instant};

type Result<T> = std::result::Result<T, String>;
const LIMIT: u64 = 100_000_000;
const PRIVATE: [&str; 3] = [
    "TOKENTRACKER_TRAE_SQLCIPHER_KEY",
    "TOKEN_USAGE_TRAE_CN_ACCESS_TOKEN",
    "TOKEN_USAGE_TRAE_CN_MEMBER_ID",
];
fn valid_host(s: &str) -> bool {
    static HOST: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"^(?:[A-Za-z0-9_.-]+@)?(?:[A-Za-z0-9][A-Za-z0-9_.-]*|\[[0-9a-fA-F:]+\])$")
            .unwrap()
    });
    s.len() <= 255 && HOST.is_match(s)
}
fn config(path: Option<&str>) -> Result<Option<&Path>> {
    if let Some(raw) = path.filter(|s| !s.is_empty()) {
        let p = Path::new(raw);
        if !p.is_absolute() {
            return Err("TOKEN_USAGE_SSH_CONFIG must be an absolute path.".into());
        }
        return Ok(Some(p));
    }
    Ok(None)
}
fn words(line: &str) -> Vec<String> {
    let mut result = Vec::new();
    let (mut word, mut quote, mut escape) = (String::new(), None, false);
    for c in line.chars() {
        if escape {
            word.push(c);
            escape = false;
        } else if c == '\\' && quote != Some('\'') {
            escape = true;
        } else if quote == Some(c) {
            quote = None;
        } else if quote.is_none() && matches!(c, '"' | '\'') {
            quote = Some(c);
        } else if quote.is_none() && c == '#' {
            break;
        } else if quote.is_none() && (c.is_whitespace() || c == '=' && result.is_empty()) {
            if !word.is_empty() {
                result.push(std::mem::take(&mut word));
            }
        } else {
            word.push(c);
        }
    }
    if quote.is_some() {
        return vec![];
    }
    if !word.is_empty() {
        result.push(word);
    }
    result
}
pub fn discover(home: &Path, configuration: Option<&Path>) -> Result<Vec<String>> {
    let root = home.join(".ssh");
    let mut pending = vec![
        configuration
            .map(Path::to_owned)
            .unwrap_or_else(|| root.join("config")),
    ];
    let mut aliases = BTreeSet::new();
    let mut visited = HashSet::new();
    while let Some(path) = pending.pop() {
        if visited.len() >= 128 {
            break;
        }
        let Ok(real) = path.canonicalize() else {
            continue;
        };
        if !visited.insert(real.clone())
            || !real
                .metadata()
                .is_ok_and(|meta| meta.is_file() && meta.len() <= 1_048_576)
        {
            continue;
        }
        let mut data = String::new();
        let Ok(file) = File::open(real) else {
            continue;
        };
        if file.take(1_048_577).read_to_string(&mut data).is_err() || data.len() > 1_048_576 {
            continue;
        }
        for line in data.lines() {
            let parts = words(line);
            let Some((key, values)) = parts.split_first() else {
                continue;
            };
            if key.eq_ignore_ascii_case("host") {
                aliases.extend(
                    values
                        .iter()
                        .filter(|v| !v.contains('@') && valid_host(v))
                        .cloned(),
                );
            } else if key.eq_ignore_ascii_case("include") {
                for raw in values {
                    let pattern = if let Some(rest) = raw.strip_prefix("~/") {
                        home.join(rest)
                    } else {
                        root.join(raw)
                    };
                    if let Some(s) = pattern.to_str()
                        && let Ok(matches) = glob(s)
                    {
                        pending.extend(matches.take(128).flatten());
                    }
                }
            }
        }
    }
    let mut list: Vec<_> = aliases.into_iter().collect();
    list.sort_by_cached_key(|k| k.to_ascii_lowercase());
    Ok(list)
}
struct Remote<'a> {
    host: &'a str,
    config: Option<&'a Path>,
    executable: PathBuf,
}
impl<'a> Remote<'a> {
    fn new(host: &'a str, config: Option<&'a Path>) -> Result<Self> {
        if !valid_host(host) {
            return Err("Enter an SSH alias or user@host.".into());
        }
        let name = if cfg!(windows) { "ssh.exe" } else { "ssh" };
        let executable = env::split_paths(&env::var_os("PATH").unwrap_or_default())
            .filter(|p| p.is_absolute())
            .map(|p| p.join(name))
            .find(|p| p.is_file())
            .or_else(|| {
                cfg!(unix)
                    .then(|| PathBuf::from("/usr/bin/ssh"))
                    .filter(|p| p.is_file())
            })
            .ok_or("OpenSSH client is not installed.")?;
        Ok(Self {
            host,
            config,
            executable,
        })
    }
    fn run(
        &self,
        args: &[String],
        input: Option<File>,
        timeout: Duration,
    ) -> Result<(i32, Vec<u8>)> {
        let mut cmd = Command::new(&self.executable);
        if let Some(path) = self.config {
            cmd.arg("-F").arg(path);
        }
        for key in PRIVATE {
            cmd.env_remove(key);
        }
        cmd.args([
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=8",
            "-o",
            "StrictHostKeyChecking=yes",
            "--",
            self.host,
        ])
        .args(args);
        let mut output = tempfile::tempfile().map_err(|e| e.to_string())?;
        let mut proc = cmd
            .stdin(input.map(Stdio::from).unwrap_or_else(Stdio::null))
            .stdout(output.try_clone().map_err(|e| e.to_string())?)
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| e.to_string())?;
        let deadline = Instant::now() + timeout;
        let wait = (|| -> Result<i32> {
            loop {
                if let Some(status) = proc.try_wait().map_err(|e| e.to_string())? {
                    return Ok(status.code().unwrap_or(1));
                }
                if Instant::now() >= deadline {
                    return Err("SSH request timed out.".into());
                }
                if output.metadata().map_err(|e| e.to_string())?.len() > LIMIT {
                    return Err("SSH response exceeds the size limit.".into());
                }
                std::thread::sleep(Duration::from_millis(25));
            }
        })();
        let code = match wait {
            Ok(c) => c,
            Err(e) => {
                let _ = proc.kill();
                let _ = proc.wait();
                return Err(e);
            }
        };
        if output.metadata().map_err(|e| e.to_string())?.len() > LIMIT {
            return Err("SSH response exceeds the size limit.".into());
        }
        output.seek(SeekFrom::Start(0)).map_err(|e| e.to_string())?;
        let mut data = Vec::new();
        output
            .take(LIMIT + 1)
            .read_to_end(&mut data)
            .map_err(|e| e.to_string())?;
        Ok((code, data))
    }
}

fn provider(n: &str) -> bool {
    crate::providers::ALL.iter().any(|(key, _)| *key == n)
}
pub(crate) fn valid_args(args: &[String]) -> bool {
    let Some((cmd, rest)) = args.split_first() else {
        return false;
    };
    let args: Vec<_> = rest.iter().map(String::as_str).collect();
    match cmd.as_str() {
        "live" => args.is_empty() || args == ["--sampling"],
        "scan" => matches!(args.as_slice(),["--provider",p] if provider(p)),
        "batch" | "batch-delta" => {
            !args.is_empty()
                && args.len() <= crate::providers::ALL.len()
                && args.iter().all(|p| provider(p))
        }
        "inventory" => args == ["--provider", "cursor"],
        "metadata" => {
            let mut iter = args.into_iter();
            let mut seen = HashSet::new();
            let mut target = false;
            let mut interval = false;
            while let Some(flag) = iter.next() {
                if !seen.insert(flag) {
                    return false;
                }
                if flag == "--refresh" {
                    continue;
                }
                let Some(value) = iter.next() else {
                    return false;
                };
                match flag {
                    "--force-quota" | "--polling-provider"
                        if matches!(value, "all" | "glm-plan" | "opencode-go")
                            || provider(value) =>
                    {
                        target |= flag == "--polling-provider";
                    }
                    "--usage-seconds" | "--quota-seconds"
                        if matches!(value, "off" | "default")
                            || value.bytes().all(|c| c.is_ascii_digit())
                                && value
                                    .parse::<u32>()
                                    .is_ok_and(|n| (15..=86400).contains(&n)) =>
                    {
                        interval = true;
                    }
                    "--live-seconds"
                        if value == "default"
                            || value.bytes().all(|c| c.is_ascii_digit())
                                && value
                                    .parse::<u64>()
                                    .is_ok_and(|n| crate::live::INTERVALS.contains(&n)) => {}
                    _ => return false,
                }
            }
            target == interval
        }
        _ => false,
    }
}
fn params(args: &Value) -> Result<Vec<String>> {
    args.as_array()
        .ok_or("Missing SSH arguments".into())
        .and_then(|a| {
            a.iter()
                .map(|s| {
                    s.as_str()
                        .map(str::to_owned)
                        .ok_or_else(|| "Invalid SSH argument".into())
                })
                .collect()
        })
}
pub(crate) fn desktop(root: &Path, request: &Value) -> Result<Value> {
    let action = request["action"].as_str().unwrap_or("list");
    if action == "list" {
        return Ok(state::settings(root).map_err(|e| e.to_string())?["remoteHosts"].clone());
    }
    let raw = env::var("TOKEN_USAGE_SSH_CONFIG").ok();
    let configuration = config(raw.as_deref())?;
    if action == "discover" {
        return Ok(json!(discover(
            &crate::store::home().map_err(|e| e.to_string())?,
            configuration
        )?));
    }
    let host = request["host"]
        .as_str()
        .filter(|s| valid_host(s))
        .ok_or("Enter an SSH alias or user@host.")?;
    if action == "scan" {
        let names = if let Some(name) = request.get("provider").filter(|v| !v.is_null()) {
            let name = name
                .as_str()
                .filter(|s| *s != "minimax" && provider(s))
                .ok_or("Invalid usage provider.")?;
            vec![name.to_owned()]
        } else {
            crate::providers::ALL
                .iter()
                .filter(|(name, _)| *name != "minimax")
                .map(|(name, _)| name.to_string())
                .collect()
        };
        return crate::scheduler::scan_remote_once(root, host, &names);
    }
    if matches!(action, "deploy" | "install" | "add") {
        let remote = Remote::new(host, configuration)?;
        payload::prepare(&remote, None)?;
    } else if action != "remove" {
        return Err("Unknown SSH management action.".into());
    }
    let settings = if matches!(action, "add" | "remove") {
        change_hosts(root, action, host)?
    } else {
        state::settings(root).map_err(|e| e.to_string())?
    };
    Ok(json!({"destination":host,"hosts":settings["remoteHosts"]}))
}
fn change_hosts(root: &Path, action: &str, host: &str) -> Result<Value> {
    state::change_settings(root, |settings| {
        let hosts = settings
            .entry("remoteHosts")
            .or_insert_with(|| json!([]))
            .as_array_mut()
            .ok_or("Invalid saved SSH hosts.")?;
        if action == "remove" {
            hosts.retain(|h| h["destination"] != host);
        }
        if action == "add" && !hosts.iter().any(|h| h["destination"] == host) {
            hosts.push(json!({"destination":host}));
        }
        Ok(())
    })
}
fn execute(
    remote: &Remote,
    runner: &[String],
    args: &[String],
    timeout: u64,
) -> Result<(i32, Value)> {
    execute_request(remote, runner, args, timeout, None)
}

fn execute_request(
    remote: &Remote,
    runner: &[String],
    args: &[String],
    timeout: u64,
    request: Option<&Value>,
) -> Result<(i32, Value)> {
    if !valid_args(args) {
        return Err("Invalid remote collector operation.".into());
    }
    let command = payload::invocation(runner, args)?;
    let input = request
        .map(|request| -> Result<File> {
            let mut input = tempfile::tempfile().map_err(|e| e.to_string())?;
            let mut write = std::io::BufWriter::new(&mut input);
            serde_json::to_writer(&mut write, request).map_err(|e| e.to_string())?;
            write.flush().map_err(|e| e.to_string())?;
            drop(write);
            input.rewind().map_err(|e| e.to_string())?;
            Ok(input)
        })
        .transpose()?;
    let (status, bytes) = remote.run(&command, input, Duration::from_secs(timeout))?;
    if status != 0 {
        return Ok((status, Value::Null));
    }
    let output = serde_json::from_slice(&bytes)
        .map_err(|_| "The remote collector returned invalid JSON.")?;
    Ok((status, output))
}

/// Forward a typed skill request only once. The remote process resolves skill directories
/// and credentials on its own host. No shell interpolation of user choices is involved.
pub(crate) fn skills(host: &str, request: &Value) -> Result<Value> {
    let raw = env::var("TOKEN_USAGE_SSH_CONFIG").ok();
    let remote = Remote::new(host, config(raw.as_deref())?)?;
    let runner = payload::prepare_capable(&remote, None, true)?;
    let command = payload::invocation(&runner, &["skills".into()])?;
    let mut input = tempfile::tempfile().map_err(|e| e.to_string())?;
    serde_json::to_writer(&mut input, request).map_err(|e| e.to_string())?;
    input.rewind().map_err(|e| e.to_string())?;
    let (status, bytes) = remote.run(&command, Some(input), Duration::from_secs(300))?;
    if status != 0 {
        return Err(format!(
            "The SSH worker on {host} could not run Skills Manager (exit {status}). Update its Terminal installation."
        ));
    }
    let mut reply: Value =
        serde_json::from_slice(&bytes).map_err(|_| "Invalid remote skill response.")?;
    if let Some(message) = reply["error"].as_str() {
        return Err(message.to_owned());
    }
    if !reply["result"].is_object() {
        return Err("Invalid remote skill response.".into());
    }
    Ok(reply["result"].take())
}

fn with_worker<T>(host: &str, run: impl FnOnce(&Remote<'_>, &[String]) -> Result<T>) -> Result<T> {
    let raw = env::var("TOKEN_USAGE_SSH_CONFIG").ok();
    let remote = Remote::new(host, config(raw.as_deref())?)?;
    let runner = payload::prepare(&remote, None)?;
    run(&remote, &runner)
}

pub(crate) struct LiveReading {
    pub interval_seconds: Option<u64>,
    pub records: Vec<Value>,
}

pub(crate) fn live(host: &str, legacy: bool) -> Result<LiveReading> {
    with_worker(host, |remote, runner| {
        if !legacy {
            let (status, mut reply) =
                execute(remote, runner, &["live".into(), "--sampling".into()], 12)?;
            if status == 0 {
                if let Some(interval) = reply["intervalSeconds"]
                    .as_u64()
                    .filter(|n| crate::live::INTERVALS.contains(n))
                    && let Some(Value::Array(records)) = reply.get_mut("records").map(Value::take)
                {
                    return Ok(LiveReading {
                        interval_seconds: Some(interval),
                        records,
                    });
                }
                if let Value::Array(records) = reply {
                    return Ok(LiveReading {
                        interval_seconds: None,
                        records,
                    });
                }
            } else if !matches!(status, 1 | 2) {
                return Err("Remote live output is unavailable.".into());
            }
        }
        if let (0, Value::Array(records)) = execute(remote, runner, &["live".into()], 12)? {
            return Ok(LiveReading {
                interval_seconds: None,
                records,
            });
        }
        Err("Remote live output is unavailable.".into())
    })
}

pub(crate) fn scan_host(
    host: &str,
    names: &[String],
    checkpoint: Option<&Value>,
) -> Result<Collected> {
    with_worker(host, |remote, runner| {
        readings::fetch(remote, runner, names, checkpoint)
    })
}

fn metadata_args(flags: &[String]) -> Result<Vec<String>> {
    let mut args = vec!["metadata".to_owned()];
    args.extend_from_slice(flags);
    if !valid_args(&args) {
        return Err("Invalid remote metadata options.".into());
    }
    Ok(args)
}

pub(crate) fn metadata(host: &str, flags: &[String]) -> Result<Value> {
    let args = metadata_args(flags)?;
    with_worker(host, |remote, runner| read_metadata(remote, runner, args))
}

fn read_metadata(remote: &Remote<'_>, runner: &[String], mut args: Vec<String>) -> Result<Value> {
    let (mut status, mut output) = execute(remote, runner, &args, 90)?;
    if status == 2
        && let Some(pos) = args.iter().position(|s| s == "--force-quota")
    {
        args.drain(pos..=pos + 1);
        (status, output) = execute(remote, runner, &args, 90)?;
    }
    if status != 0 {
        return Err(format!("Remote metadata request failed (exit {status})."));
    }
    Ok(output)
}

pub(crate) struct Refresh {
    pub scan: Option<Result<Collected>>,
    pub metadata: Option<Result<Value>>,
}

pub(crate) fn refresh_host(
    host: &str,
    sources: &[String],
    flags: Option<&[String]>,
    checkpoint: Option<&Value>,
) -> Refresh {
    // Prepare the worker once when usage and quota are due on the same host.
    with_worker(host, |remote, runner| {
        Ok(Refresh {
            scan: (!sources.is_empty())
                .then(|| readings::fetch(remote, runner, sources, checkpoint)),
            metadata: flags
                .map(|f| metadata_args(f).and_then(|args| read_metadata(remote, runner, args))),
        })
    })
    .unwrap_or_else(|error| Refresh {
        scan: (!sources.is_empty()).then(|| Err(error.clone())),
        metadata: flags.map(|_| Err(error)),
    })
}

pub(crate) fn cli(root: &Path, argv: &[std::ffi::OsString], native: bool) -> Result<()> {
    let args = argv
        .iter()
        .map(|v| v.to_str().ok_or("Invalid SSH argument"))
        .collect::<std::result::Result<Vec<_>, _>>()?;
    let action = args.first().copied().unwrap_or("list");
    let tail = args.get(1..).unwrap_or_default();
    let zh = crate::store::read::<crate::store::Settings>(root, "settings.json")
        .map_err(|e| e.to_string())?
        .chinese(native);
    match action {
        "list" | "discover" => {
            if !tail.is_empty() && tail != ["--json"] {
                return Err("Run token-usage help remote.".into());
            }
            let value = desktop(root, &json!({"action":action}))?;
            let hosts = value
                .as_array()
                .ok_or("Invalid SSH host list.")?
                .iter()
                .filter_map(|entry| entry.as_str().or_else(|| entry["destination"].as_str()))
                .collect::<Vec<_>>();
            if !tail.is_empty() {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&hosts).map_err(|e| e.to_string())?
                );
            } else if native && action == "list" && hosts.is_empty() {
                println!(
                    "{}",
                    if zh {
                        "尚未保存 SSH 主机。"
                    } else {
                        "No SSH hosts saved."
                    }
                );
            } else {
                for host in hosts {
                    println!("{}", crate::report::safe(host));
                }
            }
        }
        "add" | "remove" | "install" | "deploy" => {
            let [host] = tail else {
                return Err("Run token-usage help remote.".into());
            };
            if !valid_host(host) {
                return Err("Enter an SSH alias or user@host.".into());
            }
            if native && matches!(action, "add" | "remove") {
                change_hosts(root, action, host)?;
                println!(
                    "{}",
                    if zh {
                        "SSH 主机已保存。"
                    } else {
                        "SSH hosts saved."
                    }
                );
            } else {
                desktop(root, &json!({"action":action,"host":host}))?;
                if native {
                    println!(
                        "{}",
                        if zh {
                            "已部署远程 Terminal 版。"
                        } else {
                            "Remote Terminal edition deployed."
                        }
                    );
                } else {
                    println!(
                        "{} · {host}",
                        if zh {
                            "SSH 主机已更新"
                        } else {
                            "SSH host updated"
                        }
                    );
                }
            }
        }
        _ => return Err("Run token-usage help remote.".into()),
    }
    Ok(())
}

fn request(input: &Value) -> Result<Value> {
    let raw = env::var("TOKEN_USAGE_SSH_CONFIG").ok();
    let configuration = config(input["config"].as_str().or(raw.as_deref()))?;
    let op = input["op"].as_str().ok_or("Missing SSH operation.")?;
    if op == "discover" {
        let home = input["home"]
            .as_str()
            .map(PathBuf::from)
            .map(Ok)
            .unwrap_or_else(crate::store::home)
            .map_err(|e| e.to_string())?;
        return Ok(json!(discover(&home, configuration)?));
    }
    let remote = Remote::new(input["host"].as_str().unwrap_or(""), configuration)?;
    match op {
        "prepare" => {
            payload::prepare(&remote, input["runtime"].as_str().map(Path::new)).map(|r| json!(r))
        }
        "fetch" => readings::fetch(
            &remote,
            &params(&input["runner"])?,
            &params(&input["providers"])?,
            None,
        )
        .map(|batch| batch.rows),
        "execute" => {
            let args = params(&input["args"])?;
            let runner = params(&input["runner"])?;
            let timeout = input["timeout"].as_u64().unwrap_or(60).clamp(1, 120);
            let (status, output) = execute(&remote, &runner, &args, timeout)?;
            Ok(json!({"status":status,"output":output}))
        }
        _ => Err("Unknown SSH operation.".into()),
    }
}
pub fn serve() -> io::Result<()> {
    let input: Value = serde_json::from_reader(io::stdin().lock().take(256_000))?;
    let reply = match request(&input) {
        Ok(result) => json!({"result":result}),
        Err(error) => json!({"error":error}),
    };
    serde_json::to_writer(io::stdout().lock(), &reply)?;
    Ok(())
}
