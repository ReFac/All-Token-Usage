//! Shared store for coding-plan options. Public responses contain credential presence only.
use crate::{Result, state, store};
use serde_json::{Value, json};
use std::ffi::OsString;
use std::fs;
use std::io::{self, IsTerminal};
use std::path::{Path, PathBuf};

const OPTIONS: [&str; 5] = ["authentication", "region", "workspace", "group", "model"];
const PLANS: [&str; 5] = ["opencode", "kimi", "glm", "minimax", "cursor"];

fn applies(kind: &str, key: &str) -> bool {
    match key {
        "authentication" => true,
        "apiKey" => kind != "cursor",
        "cookie" => matches!(kind, "cursor" | "opencode" | "minimax"),
        "region" => matches!(kind, "kimi" | "glm" | "minimax"),
        "workspace" => kind == "opencode",
        "group" | "model" => kind == "minimax",
        _ => false,
    }
}

pub(crate) fn directory(root: &Path) -> Result<PathBuf> {
    let folder = root.join("Credentials");
    let mut create = fs::DirBuilder::new();
    create.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        create.mode(0o700);
    }
    create.create(&folder)?;
    let info = fs::symlink_metadata(&folder)?;
    if !info.is_dir() {
        return Err("The local credentials directory must be private.".into());
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if info.permissions().mode() & 0o777 != 0o700 {
            return Err("The local credentials directory must be private.".into());
        }
    }
    for name in ["plans.json", ".lock"] {
        match fs::symlink_metadata(folder.join(name)) {
            Ok(meta) if !meta.is_file() => return Err("Invalid local plan store.".into()),
            Err(err) if err.kind() != io::ErrorKind::NotFound => return Err(err.into()),
            _ => {}
        }
    }
    Ok(folder)
}

fn secret(kind: &str, key: &str, input: &Value) -> Result<Option<String>> {
    if input.is_null() {
        return Ok(None);
    }
    let text = input.as_str().ok_or("Invalid plan credential.")?.trim();
    if text.is_empty() || text.len() > 24_000 || text.chars().any(char::is_control) {
        return Err("Invalid plan credential.".into());
    }
    if kind == "kimi" && key == "apiKey" && !text.starts_with("sk-kimi-") {
        return Err(
            "Use a Kimi Code Console key starting with sk-kimi- for membership quota.".into(),
        );
    }
    if kind == "cursor" && key == "cookie" {
        let header = text
            .split_once(':')
            .filter(|(k, _)| k.eq_ignore_ascii_case("cookie"))
            .map_or(text, |(_, v)| v.trim());
        if !header.split(';').any(|part| {
            part.trim()
                .split_once('=')
                .is_some_and(|(k, v)| k == "WorkosCursorSessionToken" && !v.is_empty())
        }) {
            return Err(
                "Use an authorized Cursor session cookie containing WorkosCursorSessionToken."
                    .into(),
            );
        }
        return Ok(Some(header.into()));
    }
    Ok(Some(text.into()))
}

fn status(entry: Option<&Value>) -> Value {
    let entry = entry.unwrap_or(&Value::Null);
    let options: state::Object = OPTIONS
        .iter()
        .filter_map(|key| {
            entry["options"]
                .get(*key)
                .filter(|v| v.is_null() || v.is_string())
                .map(|v| (key.to_string(), v.clone()))
        })
        .collect();
    json!({"options":options,"hasAPIKey":entry["apiKey"].as_str().is_some_and(|s|!s.is_empty()),"hasCookie":entry["cookie"].as_str().is_some_and(|s|!s.is_empty())})
}

fn option(kind: &str, key: &str, value: &Value) -> Result<Value> {
    if !applies(kind, key) {
        return Err("This option does not apply to this plan.".into());
    }
    let Some(raw) = value.as_str() else {
        return if value.is_null() {
            Ok(Value::Null)
        } else {
            Err("Invalid plan option.".into())
        };
    };
    if raw.is_empty() || raw == "-" {
        return Ok(Value::Null);
    }
    let valid = match key {
        "authentication" => matches!(raw, "automatic" | "account" | "apiKey"),
        "region" => matches!(raw, "global" | "cn"),
        _ => {
            raw.len() <= 128
                && raw
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || b"_.-".contains(&c))
        }
    };
    if !valid {
        return Err("Invalid plan option.".into());
    }
    Ok(value.clone())
}

pub fn request(root: &Path, params: &Value, replace_options: bool) -> Result<Value> {
    let kind = params["kind"]
        .as_str()
        .filter(|p| PLANS.contains(p))
        .ok_or("Invalid plan.")?;
    let folder = directory(root)?;
    match params["action"].as_str() {
        Some("planStatus") => {
            let saved: state::Object = store::read(&folder, "plans.json")?;
            return Ok(status(saved.get(kind)));
        }
        Some("planConfigure") => {}
        _ => return Err("Invalid plan action.".into()),
    }
    let mut fields = match params.get("options") {
        Some(value) => value.as_object().ok_or("Invalid plan options.")?.clone(),
        None => Default::default(),
    };
    for key in OPTIONS {
        if let Some(value) = params.get(key) {
            fields.insert(key.into(), value.clone());
        }
    }
    let mut credentials = state::Object::new();
    for (key, clear) in [("apiKey", "clearApiKey"), ("cookie", "clearCookie")] {
        let value = fields.remove(key).or_else(|| params.get(key).cloned());
        let value = if key == "apiKey" {
            params.get("secret").cloned().or(value)
        } else {
            value
        };
        let clear = params
            .get(clear)
            .map(|v| v.as_bool().ok_or("Invalid credential selection."))
            .transpose()?
            .unwrap_or(false);
        if let Some(value) = value {
            if !applies(kind, key) {
                return Err("Unsupported credential for this plan.".into());
            }
            credentials.insert(key.into(), json!(secret(kind, key, &value)?));
        }
        if clear {
            credentials.insert(key.into(), Value::Null);
        }
    }
    for (key, value) in fields.iter_mut() {
        if !OPTIONS.contains(&key.as_str()) {
            return Err("Unsupported plan option.".into());
        }
        *value = option(kind, key, value)?;
    }
    let saved = state::update(&folder, "plans.json", state::Object::new(), |all| {
        let mut entry = state::merged(all, kind, Default::default());
        let mut options = if replace_options {
            state::Object::new()
        } else {
            state::merged(&entry, "options", Default::default())
        };
        options.extend(fields);
        entry.insert("options".into(), Value::Object(options));
        for (key, value) in credentials {
            if value.is_null() {
                entry.remove(&key);
            } else {
                entry.insert(key, value);
            }
        }
        all.insert(kind.into(), Value::Object(entry));
        Ok(true)
    })?;
    Ok(status(saved.get(kind)))
}

pub fn command(root: &Path, args: &[OsString], native: bool) -> Result<()> {
    let args = args
        .iter()
        .map(|a| a.to_str().ok_or("Invalid plan argument."))
        .collect::<std::result::Result<Vec<_>, _>>()?;
    let [action, kind, flags @ ..] = &args[..] else {
        return Err("Specify a plan.".into());
    };
    let chinese = store::read::<store::Settings>(root, "settings.json")?.chinese(native);
    let mut params = json!({"kind":kind});
    if *action == "status" {
        params["action"] = json!("planStatus");
        let value = request(root, &params, false)?;
        match flags {
            ["--json"] => crate::write_json(io::stdout().lock(), &value)?,
            [] => {
                println!(
                    "{} · {}",
                    if chinese {
                        "配额认证方式"
                    } else {
                        "Quota authentication"
                    },
                    value["options"]["authentication"]
                        .as_str()
                        .unwrap_or("automatic")
                );
                for (field, en, zh) in [
                    ("hasAPIKey", "API key", "API 密钥"),
                    ("hasCookie", "Session cookie", "会话 Cookie"),
                ] {
                    println!(
                        "{} · {}",
                        if chinese { zh } else { en },
                        if value[field] == true {
                            "True"
                        } else {
                            "False"
                        }
                    );
                }
                for key in &OPTIONS[1..] {
                    if let Some(v) = value["options"][*key].as_str() {
                        println!("{key} · {v}");
                    }
                }
            }
            _ => return Err("Usage: token-usage plan status PLAN [--json]".into()),
        }
        return Ok(());
    }
    params["action"] = json!("planConfigure");
    let (mut key, mut cookie) = (false, false);
    let mut flags = flags.iter().copied();
    while let Some(flag) = flags.next() {
        match flag {
            "--clear-key" => params["clearApiKey"] = json!(true),
            "--clear-cookie" => params["clearCookie"] = json!(true),
            "--key" => key = true,
            "--cookie" => cookie = true,
            "--auth" | "--region" | "--group" | "--model" | "--workspace" => {
                let mut v = flags.next().ok_or("Missing plan option value.")?;
                let name = if flag == "--auth" {
                    "authentication"
                } else {
                    &flag[2..]
                };
                if name == "authentication" && v == "api-key" {
                    v = "apiKey";
                }
                params[name] = if v == "automatic" || v == "-" {
                    Value::Null
                } else {
                    json!(v)
                };
            }
            _ => return Err("Unknown plan configuration option.".into()),
        }
    }
    for (enabled, name, clear, prompt) in [
        (key, "apiKey", "clearApiKey", "API key"),
        (cookie, "cookie", "clearCookie", "Session cookie"),
    ] {
        if enabled {
            if !applies(kind, name) {
                return Err("Unsupported credential for this plan.".into());
            }
            if !io::stdin().is_terminal() {
                return Err("Open an interactive terminal to enter a credential.".into());
            }
            params[name] = json!(rpassword::prompt_password(format!("{prompt}: "))?);
            params[clear] = json!(false);
        }
    }
    request(root, &params, false)?;
    println!(
        "{}",
        if chinese {
            "套餐设置已保存"
        } else {
            "Plan settings saved"
        }
    );
    Ok(())
}
