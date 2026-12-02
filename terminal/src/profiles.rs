//! Shared account registry. Removing a registration preserves its CLI's conversation history.
use crate::{Result, state, store};
use serde_json::{Value, json};
use std::ffi::OsString;
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use uuid::Uuid;

fn methods(provider: &str) -> &'static [&'static str] {
    match provider {
        "codex" | "claude" | "grok" | "opencode" | "kimi" => &["native", "apiKey"],
        "antigravity" => &["native", "geminiKey", "gcloud"],
        "cursor" => &["apiKey"],
        "devin" => &["native"],
        _ => &[],
    }
}

fn defaults() -> state::Object {
    json!({"profiles":[],"active":{}})
        .as_object()
        .unwrap()
        .clone()
}

pub fn registry(root: &Path) -> Result<Value> {
    let mut state = defaults();
    state.extend(store::read::<state::Object>(root, "accounts.json")?);
    if !state["profiles"].is_array() || !state["active"].is_object() {
        return Err("Invalid account registry.".into());
    }
    Ok(Value::Object(state))
}

fn resolve<'a>(rows: &'a [Value], provider: &str, selector: &str) -> Result<&'a Value> {
    let folded = selector.to_lowercase();
    rows.iter()
        .find(|p| {
            p["provider"] == provider
                && (p["id"]
                    .as_str()
                    .is_some_and(|s| s.eq_ignore_ascii_case(selector))
                    || p["name"]
                        .as_str()
                        .is_some_and(|s| s.to_lowercase() == folded))
        })
        .ok_or_else(|| "Account profile was not found.".into())
}

fn label(input: &str) -> Result<&str> {
    let name = input.trim();
    if name.is_empty() || name.chars().count() > 80 || name.chars().any(char::is_control) {
        return Err("Enter an account name of 1 to 80 characters.".into());
    }
    Ok(name)
}

fn home(root: &Path, provider: &str, id: &str) -> Result<PathBuf> {
    if methods(provider).is_empty() || Uuid::try_parse(id).is_err() || id.len() != 36 {
        return Err("Invalid account profile identifier.".into());
    }
    let mut path = root.to_owned();
    let mut builder = fs::DirBuilder::new();
    builder.recursive(false);
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    for component in ["Account Homes", provider, id] {
        path.push(component);
        match builder.create(&path) {
            Ok(()) => (),
            Err(err) if err.kind() == io::ErrorKind::AlreadyExists => (),
            Err(err) => return Err(err.into()),
        }
        let meta = fs::symlink_metadata(&path)?;
        if !meta.is_dir() {
            return Err("Invalid account directory.".into());
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            if component == id && meta.permissions().mode() & 0o777 != 0o700 {
                return Err("The local account directory must be private.".into());
            }
        }
    }
    Ok(path)
}

fn aliases(root: &Path, provider: &str, id: &str, value: &str) -> Result<()> {
    let value = match value.trim() {
        "" | "-" => None,
        raw => Some(label(raw)?.to_owned()),
    };
    state::change_settings(root, |settings| {
        let key = if provider == "codex" {
            "codexAccountAliases"
        } else {
            "quotaAccountAliases"
        };
        let mut groups = state::merged(settings, key, Default::default());
        let mut aliases = if provider == "codex" {
            std::mem::take(&mut groups)
        } else {
            state::merged(&groups, provider, Default::default())
        };
        if let Some(v) = value {
            aliases.insert(id.into(), Value::String(v));
        } else {
            aliases.remove(id);
        }
        if provider == "codex" {
            groups = aliases;
        } else if aliases.is_empty() {
            groups.remove(provider);
        } else {
            groups.insert(provider.into(), Value::Object(aliases));
        }
        if groups.is_empty() {
            settings.remove(key);
        } else {
            settings.insert(key.into(), Value::Object(groups));
        }
        Ok(())
    })?;
    Ok(())
}

pub fn request(root: &Path, params: &Value) -> Result<Value> {
    let action = params["action"].as_str().unwrap_or("list");
    if action == "list" {
        return registry(root);
    }
    let provider = params["provider"]
        .as_str()
        .ok_or("Choose an account provider.")?;
    let offered = methods(provider);
    let selector = params["profile"].as_str().unwrap_or("default");
    if action == "alias" && crate::desktop_rpc::PROVIDER_QUOTA.contains(&provider) {
        let state = registry(root)?;
        let id = if selector == "default" {
            selector
        } else {
            resolve(state["profiles"].as_array().unwrap(), provider, selector)?["id"]
                .as_str()
                .ok_or("Invalid account ID.")?
        };
        aliases(
            root,
            provider,
            id,
            params["alias"]
                .as_str()
                .or(params["name"].as_str())
                .unwrap_or("-"),
        )?;
        return Ok(state);
    }
    if offered.is_empty() {
        return Err("This provider has no managed account profiles.".into());
    }
    if action == "scope" {
        let row =
            selected(root, provider, Some(selector))?.ok_or("Account profile was not found.")?;
        return scoped(root, &row);
    }
    let mut result = None;
    let state = state::update(root, "accounts.json", defaults(), |state| {
        let active = state
            .get("active")
            .filter(|v| v.is_object())
            .ok_or("Invalid account registry.")?;
        let current = active[provider].as_str().map(str::to_owned);
        let rows = state
            .get_mut("profiles")
            .and_then(Value::as_array_mut)
            .ok_or("Invalid account registry.")?;
        if action == "add" {
            let name = label(params["name"].as_str().unwrap_or("")).map_err(|e| e.to_string())?;
            if resolve(rows, provider, name).is_ok() {
                return Err("An account with this name already exists.".into());
            }
            let method = params["loginMethod"].as_str().unwrap_or(offered[0]);
            if !offered.contains(&method) {
                return Err("This provider does not support the selected sign-in method.".into());
            }
            let id = Uuid::new_v4().to_string();
            let directory = home(root, provider, &id).map_err(|e| e.to_string())?;
            if provider == "codex" {
                let mut options = fs::OpenOptions::new();
                options.write(true).create_new(true);
                #[cfg(unix)]
                {
                    use std::os::unix::fs::OpenOptionsExt;
                    options.mode(0o600);
                }
                options
                    .open(directory.join("config.toml"))
                    .and_then(|mut f| f.write_all(b"cli_auth_credentials_store = \"file\"\n"))
                    .map_err(|e| e.to_string())?;
            }
            let row = json!({"id":id,"provider":provider,"name":name,"loginMethod":method});
            rows.push(row.clone());
            result = Some(row);
        } else if action == "use" && selector == "default" {
            state
                .get_mut("active")
                .unwrap()
                .as_object_mut()
                .unwrap()
                .remove(provider);
        } else {
            let id = match resolve(rows, provider, selector) {
                Ok(p) => p["id"].as_str().ok_or("Invalid account ID.")?.to_owned(),
                Err(_) if action == "signedIn" => return Ok(false),
                Err(e) => return Err(e.to_string()),
            };
            match action {
                "use" => state.get_mut("active").unwrap()[provider] = json!(id),
                "remove" => {
                    rows.retain(|p| p["id"] != id || p["provider"] != provider);
                    if let Some(list) = state.get_mut("signedIn").and_then(Value::as_array_mut) {
                        list.retain(|i| i != &id);
                    }
                    if current.as_deref() == Some(&id) {
                        state
                            .get_mut("active")
                            .unwrap()
                            .as_object_mut()
                            .unwrap()
                            .remove(provider);
                    }
                }
                "signedIn" => {
                    let list = state
                        .entry("signedIn")
                        .or_insert_with(|| json!([]))
                        .as_array_mut()
                        .ok_or("Invalid signed-in accounts.")?;
                    if !list.iter().any(|v| v == &id) {
                        list.push(json!(id));
                    }
                }
                _ => return Err("Invalid account action.".into()),
            }
        }
        Ok(true)
    })?;
    let mut state = Value::Object(state);
    if let Some(row) = result {
        state["profile"] = row;
    }
    Ok(state)
}

pub fn desktop(root: &Path, params: &Value) -> Result<Value> {
    let state = request(root, params)?;
    let mut reply = crate::desktop_rpc::profile_view(root, &state, &state::settings(root)?)?;
    if let Some(id) = state["profile"]["id"].as_str() {
        reply["profile"] = reply["profiles"]
            .as_array()
            .and_then(|a| a.iter().find(|v| v["id"] == id))
            .cloned()
            .unwrap_or(Value::Null);
    }
    Ok(reply)
}

fn add_options(provider: &str, arguments: &[&str]) -> Result<Value> {
    let mut method = None;
    let mut name = None;
    let mut words = arguments.iter().copied();
    while let Some(word) = words.next() {
        if word == "--login" {
            continue;
        }
        if word == "--method" || word.starts_with("--method=") {
            let value = word
                .strip_prefix("--method=")
                .or_else(|| words.next())
                .ok_or("Choose a login method.")?;
            method = Some(if value == "api-key" { "apiKey" } else { value });
        } else if word.starts_with("--") || name.replace(word).is_some() {
            return Err("Run token-usage help account.".into());
        }
    }
    Ok(
        json!({"action":"add","provider":provider,"name":name.ok_or("Enter an account name.")?,
              "loginMethod":method}),
    )
}

pub fn command(root: &Path, args: &[OsString], native: bool) -> Result<()> {
    let words = args
        .iter()
        .map(|v| v.to_str().ok_or("Invalid account argument."))
        .collect::<std::result::Result<Vec<_>, _>>()?;
    let (&action, rest) = words.split_first().ok_or("Choose an account action.")?;
    let (&provider, rest) = rest.split_first().ok_or("Choose an account provider.")?;
    let provider = crate::providers::identify(provider).ok_or("Unknown account provider.")?;
    let mut params = json!({"action":action,"provider":provider});
    match (action, rest) {
        ("list", [] | ["--json"]) if !methods(provider).is_empty() => (),
        ("add", values) => params = add_options(provider, values)?,
        ("use" | "remove", [id]) => params["profile"] = json!(id),
        ("alias", [id, name]) => {
            params["profile"] = json!(id);
            params["alias"] = json!(name);
        }
        _ => return Err("Run token-usage help account.".into()),
    }
    let reply = request(root, &params)?;
    let zh = store::read::<store::Settings>(root, "settings.json")?.chinese(native);
    match action {
        "add" => println!("{}", reply["profile"]["id"].as_str().unwrap()),
        "list" => {
            let profiles: Vec<_> = reply["profiles"]
                .as_array()
                .unwrap()
                .iter()
                .filter(|p| p["provider"] == provider)
                .collect();
            let active = &reply["active"][provider];
            if rest == ["--json"] {
                crate::write_json(
                    io::stdout().lock(),
                    &json!({"profiles":profiles,"active":active}),
                )?;
            } else {
                let marker = if zh { " · 当前" } else { " · Active" };
                println!(
                    "{}{}",
                    if zh { "系统默认" } else { "System default" },
                    if active.is_null() { marker } else { "" }
                );
                for p in profiles {
                    println!(
                        "{} · {} · {}{}",
                        p["name"].as_str().unwrap_or(""),
                        p["id"].as_str().unwrap_or(""),
                        p["loginMethod"].as_str().unwrap_or("native"),
                        if active == &p["id"] { marker } else { "" }
                    );
                }
            }
        }
        _ => println!(
            "{}",
            if zh {
                "账户设置已保存。"
            } else {
                "Account settings saved."
            }
        ),
    }
    Ok(())
}

pub fn selected(root: &Path, provider: &str, selector: Option<&str>) -> Result<Option<Value>> {
    let data = registry(root)?;
    let id = selector.or(data["active"][provider].as_str());
    match id {
        Some("default") | None => Ok(None),
        Some(id) => Ok(Some(
            resolve(data["profiles"].as_array().unwrap(), provider, id)?.clone(),
        )),
    }
}

pub fn scoped(root: &Path, row: &Value) -> Result<Value> {
    let provider = row["provider"].as_str().ok_or("Invalid provider.")?;
    let id = row["id"].as_str().ok_or("Invalid account ID.")?;
    let method = row["loginMethod"]
        .as_str()
        .ok_or("Invalid authentication method.")?;
    let dir = home(root, provider, id)?;
    let mut set = json!({"TOKEN_USAGE_PROFILE_AUTHENTICATION":method});
    let mut defaults = json!({});
    let mut unset = vec![];
    if matches!(provider, "grok" | "cursor" | "devin" | "antigravity") {
        set["HOME"] = json!(dir);
        set["USERPROFILE"] = json!(dir);
        if cfg!(target_os = "macos") {
            set["CFFIXED_USER_HOME"] = json!(dir);
        }
    }
    let mut profile_key = None;
    match provider {
        "codex" => {
            set["CODEX_HOME"] = json!(dir);
            unset.extend(["OPENAI_API_KEY", "CODEX_API_KEY"]);
        }
        "claude" => {
            set["CLAUDE_CONFIG_DIR"] = json!(dir);
            unset.extend([
                "ANTHROPIC_API_KEY",
                "ANTHROPIC_AUTH_TOKEN",
                "CLAUDE_CODE_OAUTH_TOKEN",
                "CLAUDE_CODE_USE_BEDROCK",
                "CLAUDE_CODE_USE_VERTEX",
                "CLAUDE_CODE_USE_FOUNDRY",
            ]);
            profile_key = Some("ANTHROPIC_API_KEY");
        }
        "opencode" => {
            for (key, path) in [
                ("XDG_DATA_HOME", "data"),
                ("XDG_CONFIG_HOME", "config"),
                ("XDG_STATE_HOME", "state"),
                ("XDG_CACHE_HOME", "cache"),
            ] {
                set[key] = json!(dir.join(path));
            }
            unset.push("OPENCODE_DB");
        }
        "kimi" => {
            set["KIMI_CODE_HOME"] = json!(dir);
            set["KIMI_SHARE_DIR"] = json!(dir);
            unset.extend([
                "KIMI_MODEL_API_KEY",
                "KIMI_MODEL_NAME",
                "KIMI_MODEL_BASE_URL",
            ]);
        }
        "grok" | "devin" => {
            set["XDG_CONFIG_HOME"] = json!(dir.join("config"));
            set["XDG_DATA_HOME"] = json!(dir.join("data"));
            if provider == "grok" {
                set["GROK_HOME"] = json!(dir.join(".grok"));
                unset.push("XAI_API_KEY");
                profile_key = Some("XAI_API_KEY");
            } else {
                set["DEVIN_HOME"] = json!(dir);
                unset.push("DEVIN_API_KEY");
            }
        }
        "cursor" => {
            set["CURSOR_CONFIG_DIR"] = json!(dir.join(".cursor"));
            unset.push("CURSOR_API_KEY");
            profile_key = Some("CURSOR_API_KEY");
        }
        "antigravity" => {
            let cli = dir.join(".gemini/antigravity-cli");
            set["ANTIGRAVITY_CLI_DIR"] = json!(cli);
            unset.extend([
                "GEMINI_API_KEY",
                "GOOGLE_API_KEY",
                "GOOGLE_APPLICATION_CREDENTIALS",
                "AGY_ADC_AUTH",
                "AGY_ACCOUNT",
                "GOOGLE_GENAI_USE_VERTEXAI",
            ]);
            match method {
                "gcloud" => {
                    set["CLOUDSDK_CONFIG"] = json!(dir.join("gcloud"));
                    set["GOOGLE_APPLICATION_CREDENTIALS"] =
                        json!(dir.join("gcloud/application_default_credentials.json"));
                    set["AGY_ADC_AUTH"] = json!("true");
                }
                "geminiKey" => {
                    state::update(&cli, "settings.json", Default::default(), |cfg| {
                        if cfg.get("modelProvider").and_then(Value::as_str) == Some("gemini") {
                            return Ok(false);
                        }
                        cfg.insert("modelProvider".into(), json!("gemini"));
                        Ok(true)
                    })?;
                    if let Some(key) = credential(root, "gemini.json", id)? {
                        set["GEMINI_API_KEY"] = json!(key);
                    }
                }
                "native" => defaults["SSH_CONNECTION"] = json!("127.0.0.1 1 127.0.0.1 1"),
                _ => return Err("Invalid authentication method.".into()),
            }
        }
        _ => return Err("This provider does not support account profiles.".into()),
    }
    if method == "apiKey"
        && let Some(key) = profile_key
        && let Some(value) = credential(root, "profile-api-keys.json", id)?
    {
        set[key] = json!(value);
    }
    Ok(json!({"set":set,"unset":unset,"defaults":defaults}))
}

fn credential_dir(root: &Path, name: &str) -> Result<PathBuf> {
    let dir = crate::plans::directory(root)?;
    match fs::symlink_metadata(dir.join(name)) {
        Ok(info) if !info.is_file() => return Err("Invalid credential store.".into()),
        Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e.into()),
        _ => (),
    }
    Ok(dir)
}

fn credential(root: &Path, name: &str, id: &str) -> Result<Option<String>> {
    let dir = credential_dir(root, name)?;
    Ok(store::read::<state::Object>(&dir, name)?
        .remove(id)
        .and_then(|v| v.as_str().map(str::to_owned)))
}

fn checked_secret(text: &str) -> Result<&str> {
    let key = text.trim();
    if key.is_empty() || key.len() > 24_000 || key.chars().any(char::is_control) {
        return Err("Enter a valid API key.".into());
    }
    Ok(key)
}

fn complete_login(root: &Path, row: &Value, signed: bool) -> Result<()> {
    let mut action = json!({"provider":row["provider"],"profile":row["id"]});
    if signed {
        action["action"] = json!("signedIn");
        request(root, &action)?;
    }
    if row["provider"] != "claude"
        || state::settings(root)?["claudeSwitchPreference"] == "nextLaunch"
    {
        action["action"] = json!("use");
        request(root, &action)?;
    }
    Ok(())
}

pub(crate) fn apply_env(command: &mut std::process::Command, vars: &Value) {
    for (k, v) in vars["defaults"].as_object().unwrap() {
        if std::env::var_os(k).is_none() {
            command.env(k, v.as_str().unwrap());
        }
    }
    for v in vars["unset"].as_array().unwrap() {
        command.env_remove(v.as_str().unwrap());
    }
    for (k, v) in vars["set"].as_object().unwrap() {
        command.env(k, v.as_str().unwrap());
    }
}

pub fn login(root: &Path, row: &Value, supplied: Option<&str>, zh: bool, gui: bool) -> Result<i32> {
    use std::process::{Command, Stdio};
    let (provider, method, id) = (
        row["provider"].as_str().unwrap(),
        row["loginMethod"].as_str().unwrap(),
        row["id"].as_str().unwrap(),
    );
    let keyfile = match (provider, method) {
        ("antigravity", "geminiKey") => Some("gemini.json"),
        ("claude" | "cursor" | "grok", "apiKey") => Some("profile-api-keys.json"),
        _ => None,
    };
    let secret = || -> Result<String> {
        Ok(checked_secret(&match supplied {
            Some(secret) => secret.to_owned(),
            None if !gui => {
                rpassword::prompt_password(if zh { "API 密钥：" } else { "API key: " })?
            }
            None => return Err("Enter an API key.".into()),
        })?
        .to_owned())
    };
    if let Some(file) = keyfile {
        let key = secret()?;
        let dir = credential_dir(root, file)?;
        state::update(&dir, file, Default::default(), |keys| {
            keys.insert(id.into(), Value::String(key));
            Ok(true)
        })?;
        complete_login(root, row, false)?;
        return Ok(0);
    }
    let executable = crate::desktop_rpc::provider_executable(if method == "gcloud" {
        "gcloud"
    } else {
        provider
    })
    .ok_or("Install the provider CLI before signing in.")?;
    let mut command = Command::new(executable);
    apply_env(&mut command, &scoped(root, row)?);
    let args: &[&str] = match (provider, method) {
        (_, "gcloud") => &["auth", "application-default", "login"],
        ("codex", "apiKey") => &["login", "--with-api-key"],
        ("codex" | "grok", "native") | ("kimi", "native") => &["login"],
        ("kimi", "apiKey") => {
            println!(
                "{}",
                if zh {
                    "请在 Kimi 中输入 /login 并选择 Kimi 开放平台 API 密钥。"
                } else {
                    "In Kimi, enter /login and choose Kimi Platform API key."
                }
            );
            &[]
        }
        ("antigravity", "native") => &["acp", "--login"],
        ("opencode", method) => {
            println!(
                "{}",
                match (method, zh) {
                    ("apiKey", true) => "请选择服务商及其 API 密钥选项。",
                    ("apiKey", false) => "Choose your provider and its API key option.",
                    (_, true) => "请选择服务商及其账户登录选项。",
                    _ => "Choose your provider and its account sign-in option.",
                }
            );
            &["auth", "login"]
        }
        ("claude" | "devin", "native") => &["auth", "login"],
        _ => return Err("Unsupported sign-in method.".into()),
    };
    command.args(args);
    if gui {
        command.stdout(Stdio::null()).stderr(Stdio::null());
    }
    let code = if provider == "codex" && method == "apiKey" {
        let value = secret()?;
        let mut child = command.stdin(Stdio::piped()).spawn()?;
        if let Some(mut input) = child.stdin.take()
            && writeln!(input, "{value}").is_err()
        {
            let _ = child.kill();
            let _ = child.wait();
            return Err("The provider could not read the API key.".into());
        }
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(60);
        loop {
            if let Some(status) = child.try_wait()? {
                break status.code().unwrap_or(1);
            }
            if std::time::Instant::now() >= deadline {
                let _ = child.kill();
                let _ = child.wait();
                return Err("Provider sign-in timed out.".into());
            }
            std::thread::sleep(std::time::Duration::from_millis(35));
        }
    } else {
        command.status()?.code().unwrap_or(1)
    };
    if code == 0 {
        complete_login(root, row, !args.is_empty())?;
    }
    Ok(code)
}

pub fn desktop_login(root: &Path, p: &Value) -> Result<Value> {
    let provider = p["provider"]
        .as_str()
        .ok_or("Choose the account provider.")?;
    let row = selected(
        root,
        provider,
        Some(p["profile"].as_str().unwrap_or("default")),
    )?
    .ok_or("Account profile was not found.")?;
    let direct = matches!(
        (provider, row["loginMethod"].as_str()),
        ("antigravity", Some("geminiKey"))
            | ("codex" | "claude" | "cursor" | "grok", Some("apiKey"))
    );
    if !direct || p["secret"].is_null() {
        return Ok(
            json!({"requiresTerminal":true,"arguments":["account","login",provider,row["id"]],"profile":row}),
        );
    }
    let key = p["secret"].as_str().ok_or("Enter a valid API key.")?;
    if login(root, &row, Some(key), false, true)? != 0 {
        return Err("The provider did not accept this key.".into());
    }
    desktop(root, &json!({"action":"list"}))
}

pub fn interactive(root: &Path, args: &[OsString], native: bool) -> Result<i32> {
    let action = args
        .first()
        .and_then(|s| s.to_str())
        .ok_or("Choose an account action.")?;
    let provider = args
        .get(1)
        .and_then(|v| v.to_str())
        .and_then(crate::providers::identify)
        .filter(|id| !methods(id).is_empty())
        .ok_or("Choose a managed account provider.")?;
    let zh = store::read::<store::Settings>(root, "settings.json")?.chinese(native);
    match action {
        "login" if args.len() == 3 => {
            let row = selected(
                root,
                provider,
                Some(args[2].to_str().ok_or("Invalid profile name.")?),
            )?
            .ok_or("Choose an account profile.")?;
            login(root, &row, None, zh, false)
        }
        "add" => {
            let words = args[2..]
                .iter()
                .map(|s| s.to_str().ok_or("Invalid account argument."))
                .collect::<std::result::Result<Vec<_>, _>>()?;
            let params = add_options(provider, &words)?;
            let entry = request(root, &params)?;
            let row = &entry["profile"];
            println!("{}", row["id"].as_str().unwrap());
            io::stdout().flush()?;
            login(root, row, None, zh, false)
        }
        "run" => {
            let exe = crate::desktop_rpc::provider_executable(provider)
                .ok_or("The provider CLI is unavailable.")?;
            let mut command = std::process::Command::new(exe);
            if let Some(row) = selected(root, provider, None)? {
                let vars = scoped(root, &row)?;
                if row["loginMethod"] == "apiKey"
                    && let Some(k) = match provider {
                        "claude" => Some("ANTHROPIC_API_KEY"),
                        "cursor" => Some("CURSOR_API_KEY"),
                        "grok" => Some("XAI_API_KEY"),
                        _ => None,
                    }
                    && vars["set"][k].is_null()
                {
                    return Err(
                        "Sign in to this profile to save its API key before launching the CLI."
                            .into(),
                    );
                }
                apply_env(&mut command, &vars);
            }
            let skip = if args.get(2).is_some_and(|v| v == "--") {
                3
            } else {
                2
            };
            Ok(command.args(&args[skip..]).status()?.code().unwrap_or(1))
        }
        _ => Err("Run token-usage help account.".into()),
    }
}
