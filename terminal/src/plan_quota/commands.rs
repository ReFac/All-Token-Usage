//! Read the vendor CLI's usage report. Only the quota windows and account fingerprint leave this process.
use super::parsers::{first, num, plan, window};
use super::{Reading, invalid};
use regex::Regex;
use ring::digest::{SHA256, digest};
use serde_json::{Value, json};
use std::{
    ffi::OsStr,
    fs,
    io::{self, BufRead, BufReader, Read, Write},
    path::Path,
    process::{Child, Command, Stdio},
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};

const MAX: u64 = 1_048_576;
const TIMEOUT: Duration = Duration::from_secs(12);
struct Running(Child);
impl Drop for Running {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn command(exe: &Path) -> Command {
    let mut c = Command::new(exe);
    if let Some(home) = std::env::var_os("TOKEN_USAGE_PROVIDER_HOME") {
        c.env("HOME", home);
    }
    if let Some(home) = std::env::var_os("TOKEN_USAGE_PROVIDER_CF_HOME") {
        c.env("CFFIXED_USER_HOME", home);
    }
    c.current_dir(std::env::temp_dir())
        .envs([("LANG", "C"), ("LC_ALL", "C")])
        .stderr(Stdio::null())
        .stdout(Stdio::piped());
    c
}

fn output(mut cmd: Command) -> io::Result<Vec<u8>> {
    let mut child = Running(cmd.stdin(Stdio::null()).spawn()?);
    let out = child.0.stdout.take().ok_or_else(invalid)?;
    let (tx, rx) = mpsc::sync_channel(1);
    thread::spawn(move || {
        let mut bytes = Vec::new();
        let result = out.take(MAX + 1).read_to_end(&mut bytes).and_then(|_| {
            if bytes.len() <= MAX as usize {
                Ok(bytes)
            } else {
                Err(invalid())
            }
        });
        let _ = tx.send(result);
    });
    let deadline = Instant::now() + TIMEOUT;
    let bytes = rx.recv_timeout(TIMEOUT).map_err(|_| invalid())??;
    loop {
        if let Some(status) = child.0.try_wait()? {
            return if status.success() {
                Ok(bytes)
            } else {
                Err(invalid())
            };
        }
        if Instant::now() >= deadline {
            return Err(invalid());
        }
        thread::sleep(Duration::from_millis(10));
    }
}

pub(super) fn antigravity(text: &str) -> Reading {
    let mut reading = Reading::default();
    for line in text.lines() {
        let mut fields = line.split('\t').map(str::trim);
        let Some(model) = fields.next().filter(|s| !s.is_empty()) else {
            continue;
        };
        let (label, mins) = match fields.next() {
            Some("Five Hour Limit Remaining") => ("Five-hour limit", 300),
            Some("Weekly Limit Remaining") => ("Weekly limit", 10080),
            _ => continue,
        };
        let Some(remaining) = fields
            .next()
            .and_then(|v| v.strip_suffix('%')?.parse::<f64>().ok())
            .filter(|n| (0.0..=100.0).contains(n))
        else {
            continue;
        };
        reading.windows.extend(window(
            &format!("{model} · {label}"),
            Some(100.0 - remaining),
            &json!(fields.next()),
            Some(mins),
            None,
            None,
        ));
    }
    reading
}
pub(super) fn identity(log: &str) -> Option<String> {
    let line = log
        .lines()
        .rev()
        .find(|line| line.contains("] applyAuthResult:"))?;
    let re=Regex::new(r"\] applyAuthResult: email=([A-Za-z0-9._+%-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}), authMethod=consumer, quotaProject=\s*$").unwrap();
    let captures = re.captures(line)?;
    let email = captures.get(1)?.as_str();
    if email.len() > 160 {
        return None;
    }
    Some(
        digest(
            &SHA256,
            format!("login:{}", email.to_ascii_lowercase()).as_bytes(),
        )
        .as_ref()
        .iter()
        .map(|c| format!("{c:02x}"))
        .collect(),
    )
}

pub(super) fn antigravity_probe(exe: &Path) -> io::Result<Reading> {
    let read = |log: Option<&Path>| {
        let mut cmd = command(exe);
        cmd.args(["-p", "/usage"]);
        if let Some(log) = log {
            cmd.arg("--log-file").arg(log);
        }
        output(cmd).map(|bytes| antigravity(&String::from_utf8_lossy(&bytes)))
    };
    if let Ok(temp) = tempfile::tempdir() {
        let log = temp.path().join("quota.log");
        if let Ok(mut reading) = read(Some(&log)) {
            if !reading.windows.is_empty()
                && let Ok(file) = fs::File::open(&log)
            {
                let mut bytes = Vec::new();
                if let Ok(n) = file.take(250_001).read_to_end(&mut bytes)
                    && n <= 250_000
                {
                    reading.host_identity_key = identity(&String::from_utf8_lossy(&bytes));
                }
            }
            return Ok(reading);
        }
    }
    read(None)
}

pub(super) fn grok(v: &Value) -> Reading {
    let config = v.get("config").filter(|v| v.is_object()).unwrap_or(v);
    let period = &config["currentPeriod"];
    let reset = period
        .get("end")
        .or_else(|| config.get("billingPeriodEnd"))
        .unwrap_or(&config["billingCycle"]["billingPeriodEnd"]);
    let reported = num(&config["creditUsagePercent"]);
    let amount = |v: &Value| num(&v["val"]).or_else(|| v.as_object()?.is_empty().then_some(0.0));
    let pct = reported.or_else(|| {
        Some(
            amount(config.get("used").unwrap_or(&config["usage"]["totalUsed"]))?
                / amount(&config["monthlyLimit"]).filter(|n| *n > 0.0)?
                * 100.0,
        )
    });
    let name = if reported.is_none() || period["type"] == "USAGE_PERIOD_TYPE_MONTHLY" {
        "Monthly limit"
    } else if period["type"] == "USAGE_PERIOD_TYPE_WEEKLY" {
        "Weekly limit"
    } else {
        "Credit limit"
    };
    let mut r = Reading {
        plan_name: plan(first(config, &["planName", "plan"])),
        ..Reading::default()
    };
    r.windows.extend(window(name, pct, reset, None, None, None));
    r
}

fn grok_acp(exe: &Path) -> io::Result<Reading> {
    let mut child = Running(
        command(exe)
            .env("GROK_DISABLE_AUTOUPDATER", "1")
            .args(["agent", "stdio"])
            .stdin(Stdio::piped())
            .spawn()?,
    );
    let out = child.0.stdout.take().ok_or_else(invalid)?;
    let mut input = child.0.stdin.take().ok_or_else(invalid)?;
    let (tx, rx) = mpsc::sync_channel(2);
    thread::spawn(move || {
        let mut reader = BufReader::new(out.take(MAX + 1));
        let mut buf = Vec::new();
        while let Ok(n) = reader.read_until(b'\n', &mut buf) {
            if n == 0 || n > MAX as usize {
                break;
            }
            if let Ok(row) = serde_json::from_slice::<Value>(&buf)
                && matches!(row["id"].as_u64(), Some(1 | 2))
                && tx.send(row).is_err()
            {
                break;
            }
            buf.clear();
        }
    });
    let deadline = Instant::now() + TIMEOUT;
    let mut send = |v: Value| -> io::Result<()> {
        serde_json::to_writer(&mut input, &v)?;
        input.write_all(b"\n")?;
        input.flush()
    };
    send(
        json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{"fs":{"readTextFile":false,"writeTextFile":false},"terminal":false}}}),
    )?;
    let mut initialized = false;
    loop {
        let v = rx
            .recv_timeout(deadline.saturating_duration_since(Instant::now()))
            .map_err(|_| invalid())?;
        if v.get("error").is_some() {
            return Err(invalid());
        }
        if v["id"] == 1 && !initialized {
            send(json!({"jsonrpc":"2.0","id":2,"method":"_x.ai/billing","params":{}}))?;
            initialized = true;
        }
        if initialized && v["id"] == 2 && v["result"].is_object() {
            return Ok(grok(&v["result"]));
        }
    }
}

pub(super) fn grok_probe(exe: &Path) -> io::Result<Reading> {
    let run = |arg: &str| {
        let mut cmd = command(exe);
        cmd.env("GROK_DISABLE_AUTOUPDATER", "1")
            .args([OsStr::new("usage"), OsStr::new(arg)]);
        output(cmd)
    };
    if run("--help").is_ok_and(|s| String::from_utf8_lossy(&s).contains("--json"))
        && let Ok(bytes) = run("--json")
        && let Ok(v) = serde_json::from_slice::<Value>(&bytes)
    {
        let result = grok(&v);
        if !result.windows.is_empty() {
            return Ok(result);
        }
    }
    grok_acp(exe)
}
