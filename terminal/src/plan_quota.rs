mod commands;
mod hosted;
mod parsers;
use crate::transcript::stamp;
use parsers::{Reading, glm, kimi, minimax, opencode};
use ring::digest::{SHA256, digest};
use serde_json::{Value, json};
use std::{
    env,
    ffi::OsString,
    fs::File,
    io::{self, Read},
    path::{Path, PathBuf},
    time::Duration,
};
use url::Url;

const DEFAULT_KIMI: &str = "https://api.kimi.com/coding/v1";

fn invalid() -> io::Error {
    io::Error::other("The provider did not return account quota. Check your sign-in or API key.")
}
fn get(url: &str, headers: &[(&str, &str)]) -> io::Result<Value> {
    request_json(url, headers, false)
}
fn request_json(url: &str, headers: &[(&str, &str)], post: bool) -> io::Result<Value> {
    let client: ureq::Agent = ureq::Agent::config_builder()
        .max_redirects(0)
        .timeout_global(Some(Duration::from_secs(12)))
        .build()
        .into();
    let response = if post {
        let mut req = client
            .post(url)
            .header("Accept", "application/json")
            .header("Content-Type", "application/json")
            .header("User-Agent", "CLI-Token-Usage/1.0");
        for &(k, v) in headers {
            req = req.header(k, v);
        }
        req.send("{}")
    } else {
        let mut req = client
            .get(url)
            .header("Accept", "application/json")
            .header("User-Agent", "CLI-Token-Usage/1.0");
        for &(k, v) in headers {
            req = req.header(k, v);
        }
        req.call()
    }
    .map_err(|_| invalid())?;
    if !response.status().is_success() {
        return Err(invalid());
    }
    let bytes = response
        .into_body()
        .with_config()
        .limit(4_000_000)
        .read_to_vec()
        .map_err(|_| invalid())?;
    serde_json::from_slice::<Value>(&bytes)
        .ok()
        .filter(Value::is_object)
        .ok_or_else(invalid)
}

fn env_var(name: &str) -> Option<String> {
    env::var(name).ok().filter(|v| !v.is_empty())
}
fn secret(s: &str) -> Option<&str> {
    let s = s.trim();
    (!s.is_empty() && s.len() <= 24_000 && !s.chars().any(|c| c.is_whitespace() || c.is_control()))
        .then_some(s)
}
fn key(s: &str) -> Option<String> {
    env_var(s).as_deref().and_then(secret).map(str::to_owned)
}
fn id(s: &str) -> Option<&str> {
    secret(s).filter(|s| {
        s.len() <= 128
            && s.bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
    })
}
fn cookie_value<'a>(cookie: &'a str, name: &str) -> Option<&'a str> {
    cookie
        .split(';')
        .filter_map(|p| p.split_once('='))
        .find_map(|(k, v)| if k.trim() == name { secret(v) } else { None })
}
fn cookie(s: &str, name: &str) -> Option<String> {
    let raw = env_var(s)?;
    let v = raw.trim();
    if v.len() > 24000 || v.chars().any(char::is_control) {
        return None;
    }
    let v = if v
        .get(..7)
        .is_some_and(|s| s.eq_ignore_ascii_case("cookie:"))
    {
        v[7..].trim()
    } else {
        v
    };
    cookie_value(v, name)?;
    Some(v.into())
}
fn directory(home: &Path, var: &str, default: &str) -> PathBuf {
    if let Some(raw) = env_var(var) {
        let path = Path::new(&raw);
        return home.join(path.strip_prefix("~").unwrap_or(path));
    }
    home.join(default)
}
fn small(path: &Path) -> Option<Vec<u8>> {
    let f = File::open(path).ok()?;
    let mut data = Vec::new();
    f.take(1_000_001).read_to_end(&mut data).ok()?;
    (data.len() <= 1_000_000).then_some(data)
}
fn object(path: &Path) -> Value {
    small(path)
        .and_then(|v| serde_json::from_slice(&v).ok())
        .unwrap_or(Value::Null)
}
fn kimi_base(raw: &str) -> Option<&str> {
    let s = raw.trim().trim_end_matches('/');
    matches!(s, DEFAULT_KIMI | "https://api.kimi.ai/coding/v1").then_some(s)
}

fn kimi_login(home: &Path) -> Option<(String, String)> {
    kimi_credential(home, None)
}
pub(crate) fn kimi_signed_in(home: &Path, managed: Option<&Path>) -> bool {
    kimi_credential(home, managed).is_some()
}
fn kimi_credential(home: &Path, managed: Option<&Path>) -> Option<(String, String)> {
    let configured = managed
        .is_none()
        .then(|| env_var("KIMI_CODE_BASE_URL"))
        .flatten();
    let oauth = managed
        .is_none()
        .then(|| env_var("KIMI_CODE_OAUTH_HOST").or_else(|| env_var("KIMI_OAUTH_HOST")))
        .flatten();
    let legacy = if env_var("KIMI_SHARE_DIR").is_some() {
        "KIMI_SHARE_DIR"
    } else {
        "KIMI_HOME"
    };
    let roots: Vec<_> = managed.map_or_else(
        || {
            [("KIMI_CODE_HOME", ".kimi-code"), (legacy, ".kimi")]
                .map(|(key, fallback)| directory(home, key, fallback))
                .to_vec()
        },
        |path| vec![path.to_owned()],
    );
    for root in roots {
        let config = small(&root.join("config.toml"))
            .and_then(|b| String::from_utf8(b).ok())
            .and_then(|s| s.parse::<toml_edit::DocumentMut>().ok());
        let managed = config
            .as_ref()
            .and_then(|c| c.get("providers")?.get("managed:kimi-code"));
        let Some(base) = kimi_base(
            configured
                .as_deref()
                .or_else(|| managed?.get("base_url")?.as_str())
                .unwrap_or(DEFAULT_KIMI),
        ) else {
            continue;
        };
        let host = oauth
            .as_deref()
            .or_else(|| {
                if configured.is_none() {
                    managed?.get("oauth")?.get("oauth_host")?.as_str()
                } else {
                    None
                }
            })
            .unwrap_or("https://auth.kimi.com")
            .trim()
            .trim_end_matches('/');
        if !matches!(host, "https://auth.kimi.com" | "https://auth.kimi.ai") {
            continue;
        }
        let slot = if base == DEFAULT_KIMI && host == "https://auth.kimi.com" {
            "kimi-code".to_owned()
        } else {
            let scope = format!(r#"{{"oauthHost":"{host}","baseUrl":"{base}"}}"#);
            let hash = digest(&SHA256, scope.as_bytes()).as_ref()[..8]
                .iter()
                .map(|c| format!("{c:02x}"))
                .collect::<String>();
            format!("kimi-code-env-{hash}")
        };
        let auth = object(&root.join("credentials").join(format!("{slot}.json")));
        if stamp(&auth["expires_at"])
            .is_some_and(|t| t > chrono::Utc::now() + chrono::Duration::seconds(5))
            && let Some(token) = auth["access_token"].as_str().and_then(secret)
        {
            return Some((base.into(), token.into()));
        }
    }
    None
}

fn open_code(home: &Path, account: bool, api: bool, account_only: bool) -> io::Result<Reading> {
    const ORIGIN: &str = "https://opencode.ai";
    let key = api
        .then(|| {
            key("OPENCODE_GO_API_KEY")
                .or_else(|| {
                    let file =
                        directory(home, "XDG_DATA_HOME", ".local/share").join("opencode/auth.json");
                    let auth = env_var("OPENCODE_AUTH_CONTENT")
                        .map(|s| serde_json::from_str(&s).unwrap_or_default())
                        .unwrap_or_else(|| object(&file));
                    let go = &auth["opencode-go"];
                    (go["type"] == "api")
                        .then(|| go["key"].as_str().and_then(secret).map(str::to_owned))
                        .flatten()
                })
                .or_else(|| key("OPENCODE_API_KEY"))
        })
        .flatten();
    if account
        && let Some(c) = cookie("OPENCODE_GO_COOKIE", "__Host-console_session")
        && let Some(workspace) = env_var("OPENCODE_GO_WORKSPACE_ID")
        && let Some(workspace) = id(&workspace)
    {
        let result = get(
            "https://opencode.ai/console/api/go/status",
            &[
                ("Cookie", &c),
                ("x-org-id", workspace),
                ("Origin", ORIGIN),
                ("Referer", "https://opencode.ai/console/"),
            ],
        )
        .map(|v| opencode(&v));
        if key.is_none() || result.as_ref().is_ok_and(|r| !r.windows.is_empty()) {
            return result;
        }
    }
    if let Some(k) = key {
        let bearer = format!("Bearer {k}");
        let headers = [("Authorization", bearer.as_str())];
        let value = get("https://opencode.ai/inference/go/v1/usage", &headers)
            .or_else(|_| get("https://opencode.ai/zen/go/v1/usage", &headers))?;
        return Ok(opencode(&value));
    }
    Ok(
        if account_only || account && env_var("OPENCODE_GO_COOKIE").is_some() {
            Reading::message(
                "OpenCode console access requires the session cookie and its workspace ID.",
            )
        } else {
            Reading::default()
        },
    )
}

fn kimi_probe(home: &Path, account: bool, api: bool) -> io::Result<Reading> {
    if account && api && env_var("TOKEN_USAGE_PROFILE_AUTHENTICATION").as_deref() == Some("apiKey")
    {
        return Ok(Reading::message(
            "Kimi Open Platform is billed separately. Select Kimi Code API key in subscription settings to check membership quota.",
        ));
    }
    let base = env_var("KIMI_CODE_BASE_URL");
    let api_base = kimi_base(base.as_deref().unwrap_or(DEFAULT_KIMI));
    let key = api
        .then(|| {
            ["KIMI_CODE_API_KEY", "KIMI_API_KEY"]
                .into_iter()
                .filter_map(key)
                .find(|s| s.starts_with("sk-kimi-"))
        })
        .flatten()
        .zip(api_base);
    let fetch = |base: &str, k: &str| {
        get(
            &format!("{base}/usages"),
            &[("Authorization", &format!("Bearer {k}"))],
        )
        .map(|v| kimi(&v))
    };
    if account && let Some((base, k)) = kimi_login(home) {
        let result = fetch(&base, &k);
        if key.is_none() || result.as_ref().is_ok_and(|r| !r.windows.is_empty()) {
            return result;
        }
    }
    if let Some((k, base)) = key {
        return fetch(base, &k);
    }
    Ok(if !account {
        Reading::message(
            "Kimi Code quota requires a Kimi Code Console API key. Open Platform keys are billed separately.",
        )
    } else if !api {
        Reading::message(
            "Kimi Code account quota requires a current run of kimi login. View shared credits in Kimi Membership.",
        )
    } else {
        Reading::default()
    })
}

fn glm_login(home: &Path, region: Option<&str>) -> Option<(String, String)> {
    let conf = object(&directory(home, "ZCODE_HOME", ".zcode").join("cli/config.json"));
    let model = conf["model"]
        .as_str()
        .or_else(|| conf["model"][0].as_str())?;
    let options = &conf["provider"][model.split('/').next()?]["options"];
    let url = Url::parse(options["baseURL"].as_str()?).ok()?;
    let host = url.host_str()?;
    if url.scheme() != "https"
        || url.port_or_known_default() != Some(443)
        || !url.username().is_empty()
        || url.password().is_some()
        || !matches!(host, "api.z.ai" | "open.bigmodel.cn" | "dev.bigmodel.cn")
    {
        return None;
    }
    if region.is_some_and(|r| r.eq_ignore_ascii_case("cn") != (host != "api.z.ai")) {
        return None;
    }
    Some((host.into(), secret(options["apiKey"].as_str()?)?.into()))
}
fn glm_probe(home: &Path, account: bool, api: bool) -> io::Result<Reading> {
    let region = env_var("ZAI_CODING_PLAN_REGION");
    let host = if region
        .as_deref()
        .is_some_and(|s| s.eq_ignore_ascii_case("cn"))
    {
        "open.bigmodel.cn"
    } else {
        "api.z.ai"
    };
    let auth = api
        .then(|| {
            key("ZAI_CODING_PLAN_API_KEY")
                .or_else(|| key("ZAI_API_KEY"))
                .map(|k| (host.to_owned(), k))
                .or_else(|| key("BIGMODEL_API_KEY").map(|k| ("open.bigmodel.cn".into(), k)))
        })
        .flatten()
        .or_else(|| {
            account
                .then(|| glm_login(home, region.as_deref()))
                .flatten()
        });
    if let Some((host, k)) = auth {
        return get(
            &format!("https://{host}/api/monitor/usage/quota/limit"),
            &[("Authorization", &k)],
        )
        .map(|v| glm(&v));
    }
    Ok(Reading::default())
}

fn minimax_probe(account: bool, api: bool) -> io::Result<Reading> {
    let cn = env_var("MINIMAX_REGION")
        .as_deref()
        .is_some_and(|s| s.eq_ignore_ascii_case("cn"));
    let (key_host, console, host) = if cn {
        (
            "www.minimaxi.com",
            "platform.minimaxi.com",
            "www.minimaxi.com",
        )
    } else {
        (
            "www.minimax.io",
            "platform.minimax.io",
            "platform.minimax.io",
        )
    };
    let model = env_var("MINIMAX_MODEL");
    let model = model.as_deref().and_then(id);
    let parse = |v: Value| {
        minimax(
            &v,
            model,
            chrono::Utc::now().timestamp_millis() as f64 / 1000.0,
        )
    };
    let cookie = account
        .then(|| cookie("MINIMAX_COOKIE", "_token"))
        .flatten();
    if api && let Some(k) = key("MINIMAX_API_KEY") {
        let result = get(
            &format!("https://{key_host}/v1/token_plan/remains"),
            &[
                ("Authorization", &format!("Bearer {k}")),
                ("Content-Type", "application/json"),
            ],
        )
        .map(parse);
        if cookie.is_none() || result.as_ref().is_ok_and(|r| !r.windows.is_empty()) {
            return result;
        }
    }
    if let Some(cookie) = cookie {
        let referer = format!("https://{console}/console/usage");
        let mut headers = vec![("Cookie", cookie.as_str()), ("Referer", referer.as_str())];
        let group = env_var("MINIMAX_GROUP_ID");
        if let Some(id) = group
            .as_deref()
            .and_then(id)
            .or_else(|| cookie_value(&cookie, "minimax_group_id_v2").and_then(id))
        {
            headers.push(("X-Group-Id", id));
        }
        return get(
            &format!("https://{host}/v1/api/openplatform/coding_plan/remains"),
            &headers,
        )
        .map(parse);
    }
    Ok(Reading::default())
}

pub fn command(args: &[OsString]) -> io::Result<Value> {
    let [provider, action, rest @ ..] = args else {
        return Err(invalid());
    };
    let Some(
        provider @ ("opencode" | "kimi" | "zcode" | "minimax" | "cursor" | "claude" | "grok"
        | "antigravity"),
    ) = provider.to_str()
    else {
        return Err(invalid());
    };
    let reading = match action.to_str() {
        Some("identity") if provider == "antigravity" && rest.is_empty() => {
            let input: String = serde_json::from_reader(io::stdin().lock().take(250_002))?;
            return Ok(json!(commands::identity(&input)));
        }
        Some("cli") if rest.len() == 1 => {
            let executable = Path::new(&rest[0]);
            match provider {
                "grok" => commands::grok_probe(executable)?,
                "antigravity" => commands::antigravity_probe(executable)?,
                _ => return Err(invalid()),
            }
        }
        Some("parse") if rest.is_empty() => {
            let req: Value = serde_json::from_reader(io::stdin().lock().take(4_000_001))?;
            let v = &req["result"];
            match provider {
                "antigravity" => commands::antigravity(v.as_str().unwrap_or_default()),
                "grok" => commands::grok(v),
                "cursor" => hosted::cursor(v),
                "claude" => hosted::claude(v),
                "opencode" => opencode(v),
                "kimi" => kimi(v),
                "zcode" => glm(v),
                _ => minimax(
                    v,
                    req["model"].as_str(),
                    req["now"]
                        .as_f64()
                        .unwrap_or_else(|| chrono::Utc::now().timestamp_millis() as f64 / 1000.0),
                ),
            }
        }
        Some(action @ ("fetch" | "signed-in" | "gateway")) if rest.len() == 1 => {
            let home = Path::new(&rest[0]);
            let mode = env_var("TOKEN_USAGE_PLAN_AUTHENTICATION");
            let account = mode.as_deref() != Some("apiKey");
            let api = mode.as_deref() != Some("account");
            if action == "signed-in" && provider == "kimi" {
                return Ok(json!(kimi_login(home).is_some()));
            }
            if action == "gateway" && provider == "claude" {
                return Ok(json!(hosted::gateway(home)));
            }
            if action != "fetch" {
                return Err(invalid());
            }
            match provider {
                "cursor" => hosted::cursor_probe()?,
                "claude" => hosted::claude_probe(home)?,
                "opencode" => open_code(home, account, api, !api)?,
                "kimi" => kimi_probe(home, account, api)?,
                "zcode" => glm_probe(home, account, api)?,
                "minimax" => minimax_probe(account, api)?,
                _ => return Err(invalid()),
            }
        }
        _ => return Err(invalid()),
    };
    serde_json::to_value(reading).map_err(io::Error::other)
}
