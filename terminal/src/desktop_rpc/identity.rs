//! Produce account fingerprints for comparing cached balances. Only hashes and display labels leave this module.
use super::{metadata::safe_profile_id, quotas::array};
use crate::store;
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use ring::digest::{SHA256, digest};
use rusqlite::{Connection, OpenFlags};
use serde_json::{Value, json};
use std::{
    env,
    io::Read,
    path::{Path, PathBuf},
};

fn object(path: &Path, limit: u64) -> Value {
    std::fs::File::open(path)
        .ok()
        .and_then(|file| {
            let meta = file.metadata().ok()?;
            if !meta.is_file() || meta.len() > limit {
                return None;
            }
            serde_json::from_reader(file.take(limit + 1)).ok()
        })
        .unwrap_or(Value::Null)
}
fn hashed(bytes: &[u8]) -> String {
    digest(&SHA256, bytes)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}
fn key(email: Option<&str>, id: Option<&str>) -> Option<String> {
    let email = email
        .map(str::trim)
        .filter(|s| {
            s.chars().count() <= 254 && !s.chars().any(|c| c.is_control() || c.is_whitespace())
        })
        .filter(|s| {
            s.split_once('@')
                .is_some_and(|(n, d)| !n.is_empty() && !d.is_empty() && !d.contains('@'))
        });
    let identity = if let Some(e) = email {
        format!("login:{}", e.to_lowercase())
    } else {
        let id = id?.trim();
        if id.is_empty()
            || id.len() > 128
            || !id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_.:-".contains(&b))
        {
            return None;
        }
        format!("id:{}", id.to_ascii_lowercase())
    };
    Some(hashed(identity.as_bytes()))
}
fn claims(token: &str, expired: bool) -> Option<Value> {
    if token.len() > 32_768 {
        return None;
    }
    let mut parts = token.split('.');
    let [h, b, s] = [parts.next()?, parts.next()?, parts.next()?];
    if parts.next().is_some()
        || [h, b, s].iter().any(|s| {
            s.is_empty()
                || !s
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
        })
    {
        return None;
    }
    let decoded: Value = serde_json::from_slice(&URL_SAFE_NO_PAD.decode(b).ok()?).ok()?;
    if !decoded.is_object()
        || !expired
            && decoded["exp"]
                .as_f64()
                .is_some_and(|t| t <= chrono::Utc::now().timestamp() as f64)
    {
        return None;
    }
    Some(decoded)
}
fn mask(email: Option<&str>) -> Value {
    json!(
        email
            .and_then(|s| s.chars().next())
            .filter(|c| c.is_alphanumeric())
            .map(|c| format!("{c}•••@•••"))
    )
}
fn dir(key: &str, home: &Path, default: PathBuf) -> PathBuf {
    env::var_os(key)
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .map(|p| {
            if let Ok(s) = p.strip_prefix("~") {
                home.join(s)
            } else {
                p
            }
        })
        .unwrap_or(default)
}
fn google_identity(auth: &Value, local: bool) -> Value {
    if !["access_token", "refresh_token"]
        .iter()
        .any(|k| auth[k].as_str().is_some_and(|s| !s.is_empty()))
    {
        return Value::Null;
    }
    let Some(info) = auth["id_token"].as_str().and_then(|t| claims(t, true)) else {
        return Value::Null;
    };
    if !matches!(
        info["iss"].as_str(),
        Some("accounts.google.com" | "https://accounts.google.com")
    ) {
        return Value::Null;
    }
    let email = info["email"]
        .as_str()
        .filter(|_| info["email_verified"] == true);
    json!([
        key(email, info["sub"].as_str()),
        if local { json!(email) } else { mask(email) }
    ])
}

#[path = "account_view.rs"]
mod account_view;
pub(crate) use account_view::native as native_accounts;
fn identity(provider: &str, profile: Option<&Value>, root: &Path, home: &Path) -> Value {
    if profile
        .and_then(|r| r["loginMethod"].as_str())
        .is_some_and(|m| m != "native")
        || profile.is_none()
            && env::var("TOKEN_USAGE_PROFILE_AUTHENTICATION")
                .is_ok_and(|m| !m.is_empty() && m != "native")
    {
        return Value::Null;
    }
    let managed = profile
        .and_then(|p| p["id"].as_str())
        .filter(|s| safe_profile_id(s))
        .map(|s| root.join("Account Homes").join(provider).join(s));
    if profile.is_some() && managed.is_none() {
        return Value::Null;
    }
    match provider {
        "antigravity" => {
            if managed.is_none()
                && env::var("AGY_ADC_AUTH")
                    .is_ok_and(|s| s == "1" || s.eq_ignore_ascii_case("true"))
            {
                return Value::Null;
            }
            let folder = managed
                .map(|d| d.join(".gemini/antigravity-cli"))
                .unwrap_or_else(|| {
                    dir(
                        "ANTIGRAVITY_CLI_DIR",
                        home,
                        home.join(".gemini/antigravity-cli"),
                    )
                });
            let auth = object(&folder.join("oauth_creds.json"), 524288);
            google_identity(&auth, false)
        }
        "codex" => {
            let folder = managed.unwrap_or_else(|| dir("CODEX_HOME", home, home.join(".codex")));
            let auth = object(&folder.join("auth.json"), 524288);
            let tokens = &auth["tokens"];
            let Some(info) = tokens["id_token"].as_str().and_then(|t| claims(t, false)) else {
                return Value::Null;
            };
            let email = info["email"].as_str();
            json!([
                key(
                    email.filter(|_| info["email_verified"] != false),
                    tokens["account_id"].as_str()
                ),
                mask(email)
            ])
        }
        "claude" => {
            let system = managed.is_none();
            let folder =
                managed.unwrap_or_else(|| dir("CLAUDE_CONFIG_DIR", home, home.join(".claude")));
            let mut auth = object(&folder.join(".claude.json"), 10_000_000);
            if system && !auth["oauthAccount"].is_object() {
                auth = object(&home.join(".claude.json"), 10_000_000);
            }
            let account = &auth["oauthAccount"];
            json!([
                key(
                    account["emailAddress"].as_str(),
                    account["accountUuid"].as_str()
                ),
                account["displayName"]
            ])
        }
        _ => Value::Null,
    }
}
fn cursor_home(home: &Path) -> PathBuf {
    let root = if cfg!(target_os = "macos") {
        home.join("Library/Application Support/Cursor")
    } else if cfg!(windows) {
        dir("APPDATA", home, home.join("AppData/Roaming")).join("Cursor")
    } else {
        dir("XDG_CONFIG_HOME", home, home.join(".config")).join("Cursor")
    };
    dir("CURSOR_USER_DATA_DIR", home, root).join("User/globalStorage/state.vscdb")
}
pub(crate) struct CursorSession {
    pub(crate) cookie: Option<String>,
    pub(crate) fingerprint: Option<String>,
    email: Option<String>,
    pub(crate) message: Option<&'static str>,
}
impl CursorSession {
    pub(crate) fn from_native(cookie: Option<&str>, message: Option<&str>) -> Self {
        let cookie = cookie
            .filter(|s| s.len() <= 32768 && !s.chars().any(char::is_control))
            .and_then(|s| {
                s.split(';').map(str::trim).find(|item| {
                    item.strip_prefix("WorkosCursorSessionToken=")
                        .is_some_and(|v| !v.is_empty())
                })
            })
            .map(str::to_owned);
        let message = if cookie.is_some() {
            None
        } else {
            Some(match message {
                Some("Allow Cursor sign-in access to load dashboard token usage.") => {
                    "Allow Cursor sign-in access to load dashboard token usage."
                }
                Some("The Cursor sign-in expired. Sign in again in Cursor.") => {
                    "The Cursor sign-in expired. Sign in again in Cursor."
                }
                Some(
                    "Account subscription quota is unavailable for this API or cloud credential.",
                ) => "Account subscription quota is unavailable for this API or cloud credential.",
                _ => "Sign in to Cursor to load dashboard token usage.",
            })
        };
        Self {
            fingerprint: cookie.as_deref().map(cursor_fingerprint),
            cookie,
            email: None,
            message,
        }
    }
}

pub(crate) fn cursor_fingerprint(cookie: &str) -> String {
    let mut hash = ring::digest::Context::new(&SHA256);
    hash.update(b"cursor-account-usage\0");
    hash.update(cookie.as_bytes());
    hash.finish()
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}
fn cursor_saved(token: &str, email: Option<&str>) -> Option<CursorSession> {
    let token = token.trim();
    if token.len() > 24000 {
        return None;
    }
    let payload = claims(token, false)?;
    let sub = payload["sub"].as_str()?.trim();
    if sub.is_empty() || sub.chars().count() > 512 || sub.chars().any(char::is_control) {
        return None;
    }
    let mut id = String::new();
    for b in sub.bytes() {
        if b.is_ascii_alphanumeric() || b"_.-~".contains(&b) {
            id.push(char::from(b));
        } else {
            id.push_str(&format!("%{b:02X}"));
        }
    }
    let cookie = format!("WorkosCursorSessionToken={id}%3A%3A{token}");
    Some(CursorSession {
        fingerprint: Some(cursor_fingerprint(&cookie)),
        cookie: Some(cookie),
        email: email.map(str::to_owned),
        message: None,
    })
}
fn cursor(root: &Path, home: &Path) -> CursorSession {
    let plan = object(&root.join("Credentials/plans.json"), 4_000_000);
    let env_cookie = env::var("CURSOR_USAGE_COOKIE").ok();
    let supplied = plan["cursor"]["cookie"]
        .as_str()
        .or(env_cookie.as_deref())
        .unwrap_or_default()
        .trim();
    let cookie = if supplied
        .get(..7)
        .is_some_and(|p| p.eq_ignore_ascii_case("cookie: "))
    {
        &supplied[7..]
    } else {
        supplied
    };
    if supplied.len() <= 32768
        && !supplied.chars().any(char::is_control)
        && let Some(v) = cookie.split(';').map(str::trim).find(|s| {
            s.strip_prefix("WorkosCursorSessionToken=")
                .is_some_and(|v| !v.is_empty())
        })
    {
        return CursorSession {
            fingerprint: Some(cursor_fingerprint(v)),
            cookie: Some(v.to_owned()),
            email: None,
            message: None,
        };
    }
    for folder in [
        dir("CURSOR_CONFIG_DIR", home, home.join(".cursor")),
        dir("XDG_CONFIG_HOME", home, home.join(".config")).join("cursor"),
    ] {
        let file = object(&folder.join("auth.json"), 128 * 1024);
        if let Some(value) = file["accessToken"]
            .as_str()
            .or(file["access_token"].as_str())
            .and_then(|t| cursor_saved(t, file["email"].as_str()))
        {
            return value;
        }
    }
    let mut message = "Sign in to Cursor or provide an authorized Cursor session cookie.";
    let db = cursor_home(home);
    if db.is_file()
        && let Ok(conn) = Connection::open_with_flags(
            &db,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )
    {
        let _ = conn.busy_timeout(std::time::Duration::from_millis(300));
        let get = |key: &str| {
            conn.query_row(
                "SELECT CAST(substr(value,1,24001) AS TEXT) FROM ItemTable WHERE key=?1 LIMIT 1",
                [key],
                |r| r.get::<_, String>(0),
            )
            .ok()
        };
        if let Some(token) = get("cursorAuth/accessToken") {
            let email = get("cursorAuth/cachedEmail");
            if let Some(value) = cursor_saved(&token, email.as_deref()) {
                return value;
            }
            if token.starts_with("cursor-safe-storage:") {
                message = "Cursor protects the locally stored sign-in. Save an authorized session cookie to check quota.";
                return CursorSession {
                    cookie: None,
                    fingerprint: None,
                    email,
                    message: Some(message),
                };
            }
        }
    }
    CursorSession {
        cookie: None,
        fingerprint: None,
        email: None,
        message: Some(message),
    }
}
pub(crate) fn selected_cursor_session(root: &Path) -> Result<CursorSession, String> {
    let home = store::home().map_err(|e| e.to_string())?;
    if crate::profiles::selected(root, "cursor", None)
        .map_err(|e| e.to_string())?
        .as_ref()
        .is_some_and(|p| p["loginMethod"] == "apiKey")
        || env::var("TOKEN_USAGE_PROFILE_AUTHENTICATION").is_ok_and(|v| v == "apiKey")
    {
        return Ok(CursorSession {
            cookie: None,
            fingerprint: None,
            email: None,
            message: Some(
                "Account subscription quota is unavailable for this API or cloud credential.",
            ),
        });
    }
    Ok(cursor(root, &home))
}

pub fn read(
    root: &Path,
    registry: &Value,
    need_cursor: bool,
    wanted: &serde_json::Map<String, Value>,
) -> Result<Value, String> {
    let home = store::home().map_err(|e| e.to_string())?;
    let mut result = json!({"host":{}});
    if need_cursor || wanted.contains_key("cursor") {
        let selected = &registry["active"]["cursor"];
        let api = array(&registry["profiles"]).iter().any(|r| {
            r["id"] == *selected && r["provider"] == "cursor" && r["loginMethod"] == "apiKey"
        }) || env::var("TOKEN_USAGE_PROFILE_AUTHENTICATION").is_ok_and(|v| v == "apiKey");
        let default = wanted
            .get("cursor")
            .is_some_and(|v| array(v).iter().any(|v| v == "default"));
        if !api || default {
            let reading = cursor(root, &home);
            if need_cursor && !api {
                result["cursorFingerprint"] = json!(reading.fingerprint);
                result["cursorMessage"] = json!(reading.message);
            }
            if default {
                result["host"]["cursor"]["default"] =
                    json!([key(reading.email.as_deref(), None), reading.email]);
            }
        }
        if api {
            result["cursorMessage"] = json!(
                "Account subscription quota is unavailable for this API or cloud credential."
            );
        }
    }
    for (provider, keys) in wanted.iter().filter(|(id, _)| id.as_str() != "cursor") {
        for id in array(keys).iter().filter_map(Value::as_str) {
            let profile = array(&registry["profiles"])
                .iter()
                .find(|r| r["provider"] == provider.as_str() && r["id"] == id);
            if id == "default" || profile.is_some() {
                result["host"][provider][id] = identity(provider, profile, root, &home);
            }
        }
    }
    Ok(result)
}
