//! Read-only account view for the native UI. It may contain local display names, so it is never used in an SSH response.
use super::{array, cursor, dir, google_identity, key, object};
use crate::{
    desktop_rpc::{PROVIDER_QUOTA, metadata},
    profiles, state, store,
};
use serde_json::{Value, json};
use std::path::Path;

fn label(v: &Value) -> Option<&str> {
    v.as_str()
        .map(str::trim)
        .filter(|v| !v.is_empty() && v.chars().count() <= 160 && !v.chars().any(char::is_control))
}
fn credential(v: &Value) -> bool {
    v.as_str().is_some_and(|v| {
        !v.trim().is_empty()
            && !v
                .trim()
                .chars()
                .any(|c| c.is_control() || c.is_whitespace())
    })
}
fn secrets(doc: &Value, names: &[&str]) -> bool {
    names.iter().any(|n| credential(&doc[n]))
}
fn system_key(names: &[&str]) -> bool {
    names.iter().any(|k| {
        std::env::var(k)
            .ok()
            .is_some_and(|val| credential(&json!(val)))
    })
}

struct Accounts<'a> {
    home: &'a Path,
    root: &'a Path,
    registry: &'a Value,
    observations: &'a Value,
    api: Value,
    gemini: Value,
}
impl Accounts<'_> {
    fn proof(&self, id: &str, p: Option<&Value>) -> (bool, Value, Value) {
        let profile = p.and_then(|r| r["id"].as_str());
        let path = profile.map(|id_| self.root.join("Account Homes").join(id).join(id_));
        let managed = path.as_deref();
        let home = managed.unwrap_or(self.home);
        let folder = |key: &str, system: &str, sub: &str| {
            managed
                .map(|p| p.join(sub))
                .unwrap_or_else(|| dir(key, home, home.join(system)))
        };
        let method = p
            .and_then(|p| p["loginMethod"].as_str())
            .unwrap_or("native");
        let confirmed = profile
            .is_some_and(|key| array(&self.registry["signedIn"]).iter().any(|v| v == key))
            && method == "native"
            && matches!(id, "claude" | "grok" | "antigravity" | "devin");
        if let Some(key) = profile {
            if method == "geminiKey" {
                return (credential(&self.gemini[key]), Value::Null, Value::Null);
            }
            if method == "apiKey" && matches!(id, "claude" | "grok" | "cursor") {
                return (credential(&self.api[key]), Value::Null, Value::Null);
            }
            if method == "gcloud" {
                return (
                    secrets(
                        &object(
                            &home.join("gcloud/application_default_credentials.json"),
                            1000000,
                        ),
                        &["refresh_token"],
                    ),
                    Value::Null,
                    Value::Null,
                );
            }
        }
        let mut display = Value::Null;
        let signed = match id {
            "cursor" => {
                let session = cursor(self.root, self.home);
                let email = session.email;
                return (
                    session.cookie.is_some()
                        || session.message.is_some_and(|m| {
                            m.starts_with("Cursor protects the locally stored sign-in.")
                        }),
                    json!(email),
                    json!(key(email.as_deref(), None)),
                );
            }
            "codex" => {
                let v = object(
                    &folder("CODEX_HOME", ".codex", "").join("auth.json"),
                    1000000,
                );
                secrets(&v, &["OPENAI_API_KEY"])
                    || secrets(&v["tokens"], &["refresh_token", "access_token"])
                    || managed.is_none() && system_key(&["OPENAI_API_KEY", "CODEX_API_KEY"])
            }
            "claude" => {
                let folder = folder("CLAUDE_CONFIG_DIR", ".claude", "");
                let override_auth = managed.is_none()
                    && system_key(&[
                        "CLAUDE_CODE_OAUTH_TOKEN",
                        "ANTHROPIC_API_KEY",
                        "ANTHROPIC_AUTH_TOKEN",
                    ]);
                let mut v = object(&folder.join(".claude.json"), 1000000);
                if managed.is_none() && !v["oauthAccount"].is_object() {
                    v = object(&home.join(".claude.json"), 1000000);
                }
                if !override_auth {
                    let account = &v["oauthAccount"];
                    display = json!([
                        key(
                            account["emailAddress"].as_str(),
                            account["accountUuid"].as_str()
                        ),
                        label(&account["displayName"]).or_else(|| label(&account["emailAddress"]))
                    ]);
                }
                override_auth
                    || v["oauthAccount"]["accountUuid"]
                        .as_str()
                        .is_some_and(|s| uuid::Uuid::parse_str(s).is_ok())
                    || secrets(
                        &object(&folder.join(".credentials.json"), 1000000)["claudeAiOauth"],
                        &["accessToken", "refreshToken"],
                    )
            }
            "antigravity" => {
                let auth = object(
                    &folder(
                        "ANTIGRAVITY_CLI_DIR",
                        ".gemini/antigravity-cli",
                        ".gemini/antigravity-cli",
                    )
                    .join("oauth_creds.json"),
                    1_000_000,
                );
                let uses_adc = managed.is_none()
                    && std::env::var("AGY_ADC_AUTH")
                        .is_ok_and(|v| v == "1" || v.eq_ignore_ascii_case("true"));
                if !uses_adc {
                    display = google_identity(&auth, true);
                }
                secrets(&auth, &["access_token", "refresh_token"])
            }
            "opencode" => object(
                &folder("XDG_DATA_HOME", ".local/share", "data").join("opencode/auth.json"),
                1000000,
            )
            .as_object()
            .is_some_and(|v| {
                v.values()
                    .any(|entry| secrets(entry, &["key", "access", "refresh"]))
            }),
            "kimi" => {
                crate::plan_quota::kimi_signed_in(home, managed)
                    || managed.is_none()
                        && system_key(&["KIMI_MODEL_API_KEY", "KIMI_CODE_API_KEY", "KIMI_API_KEY"])
            }
            "grok" | "devin" => {
                let folder = if id == "grok" {
                    folder("GROK_HOME", ".grok", ".grok")
                } else {
                    folder("DEVIN_HOME", ".devin", "")
                };
                secrets(
                    &object(&folder.join("auth.json"), 1000000),
                    &["access_token", "accessToken", "apiKey", "refresh_token"],
                )
            }
            _ => false,
        };
        (
            signed || confirmed,
            json!(label(&display[1])),
            display[0].clone(),
        )
    }

    fn rows(&self, config: &Value) -> Value {
        let mut accounts = vec![];
        let mut identities = vec![];
        let mut codex_rows = vec![];
        for &id in PROVIDER_QUOTA {
            let registered: Vec<_> = array(&self.registry["profiles"])
                .iter()
                .filter(|p| {
                    p["provider"] == id
                        && p["id"]
                            .as_str()
                            .is_some_and(|i| i.len() == 36 && uuid::Uuid::try_parse(i).is_ok())
                })
                .collect();
            let chosen = &self.registry["active"][id];
            let observed = &self.observations["accounts"][id];
            let quota_for = &self.observations["accountSelection"][id];
            let mut status = if chosen == quota_for && observed.is_object() {
                observed.clone()
            } else {
                json!({"provider":id,"windows":[],"message":"Account quota has not been checked."})
            };
            status["executablePath"] = json!(metadata::executable(id));
            if id == "codex" && !chosen.is_null() && !registered.iter().any(|p| p["id"] == *chosen)
            {
                status = json!({"provider":id,"windows":[],"message":"The selected account configuration is unavailable."});
            }
            for p in std::iter::once(None).chain(registered.iter().copied().map(Some)) {
                let pid = p.map(|p| &p["id"]).unwrap_or(&Value::Null);
                let selected = chosen == pid;
                let c = array(&self.observations["codexAccounts"])
                    .iter()
                    .find(|v| v["profileID"] == *pid)
                    .unwrap_or(&Value::Null);
                let mut confirmed = pid == quota_for
                    && (!array(&observed["windows"]).is_empty()
                        || observed["planName"].is_string());
                if id == "codex" {
                    let mut r = if c.is_object() {
                        c.clone()
                    } else {
                        json!({"status":{"provider":"codex","windows":[],"message":"Account quota has not been checked."}})
                    };
                    r["profileID"] = pid.clone();
                    r["isSelected"] = json!(selected);
                    r["profileName"] = p.map_or(Value::Null, |p| p["name"].clone());
                    r["label"] = json!(
                        label(&config["codexAccountAliases"][pid.as_str().unwrap_or("default")])
                            .or_else(|| label(&r["profileName"]))
                            .or_else(|| label(&r["maskedLogin"]))
                            .unwrap_or("System default")
                    );
                    if selected && !r["status"]["checkedAt"].is_null() {
                        status = r["status"].clone();
                    }
                    confirmed = c["authenticated"] == true
                        || !array(&c["status"]["windows"]).is_empty()
                        || c["status"]["planName"].is_string();
                    codex_rows.push(r);
                }
                if !matches!(
                    id,
                    "codex"
                        | "claude"
                        | "grok"
                        | "antigravity"
                        | "cursor"
                        | "opencode"
                        | "kimi"
                        | "devin"
                ) {
                    continue;
                }
                let (signed, name, hash) = if !registered.is_empty()
                    || matches!(id, "codex" | "claude" | "cursor" | "antigravity")
                {
                    self.proof(id, p)
                } else {
                    (false, Value::Null, Value::Null)
                };
                if signed || confirmed {
                    let fallback = (id == "codex")
                        .then(|| label(&c["loginName"]).or_else(|| label(&c["maskedLogin"])))
                        .flatten();
                    identities.push(json!({"provider":id,"profileID":pid,"isSelected":selected,"profileName":p.map(|p|&p["name"]),"loginName":label(&name).or(fallback),"hostIdentity":hash}));
                }
            }
            accounts.push(status);
        }
        json!({"registry":self.registry,"identities":identities,"accounts":accounts,"codexAccounts":codex_rows})
    }
}

pub(crate) fn native(root: &Path) -> crate::Result<Value> {
    let config = state::settings(root)?;
    let registry = profiles::registry(root)?;
    let home = store::home()?;
    let observations: Value = store::read(root, "observations.json")?;
    let dir = root.join("Credentials");
    Ok(Accounts {
        root,
        home: &home,
        registry: &registry,
        observations: &observations,
        api: object(&dir.join("profile-api-keys.json"), 4_000_000),
        gemini: object(&dir.join("gemini.json"), 4_000_000),
    }
    .rows(&config))
}
