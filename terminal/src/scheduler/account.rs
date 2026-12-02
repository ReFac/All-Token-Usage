use super::{LocalInputs, Readings, Result};
use crate::{
    agent,
    desktop_rpc::{provider_executable, quotas, selected_cursor_session},
    profiles, providers, store,
};
use serde_json::{Value, json};
use std::{
    path::Path,
    process::{Command, Stdio},
};

fn configure_plan(root: &Path, id: &str, child: &mut Command) -> Result<()> {
    let (key, mapping): (_, &[(&str, &str)]) = match id {
        "opencode" => (
            "opencode",
            &[
                ("apiKey", "OPENCODE_GO_API_KEY"),
                ("cookie", "OPENCODE_GO_COOKIE"),
                ("workspace", "OPENCODE_GO_WORKSPACE_ID"),
            ],
        ),
        "kimi" => (
            "kimi",
            &[
                ("apiKey", "KIMI_CODE_API_KEY"),
                ("region", "KIMI_CODE_BASE_URL"),
            ],
        ),
        "zcode" => (
            "glm",
            &[
                ("apiKey", "ZAI_CODING_PLAN_API_KEY"),
                ("region", "ZAI_CODING_PLAN_REGION"),
            ],
        ),
        "minimax" => (
            "minimax",
            &[
                ("apiKey", "MINIMAX_API_KEY"),
                ("cookie", "MINIMAX_COOKIE"),
                ("region", "MINIMAX_REGION"),
                ("group", "MINIMAX_GROUP_ID"),
                ("model", "MINIMAX_MODEL"),
            ],
        ),
        _ => return Ok(()),
    };
    let directory = root.join("Credentials");
    if !directory.join("plans.json").is_file() {
        return Ok(());
    }
    let directory = crate::plans::directory(root).map_err(|e| e.to_string())?;
    let plans: Value = store::read(&directory, "plans.json").map_err(|e| e.to_string())?;
    let Some(entry) = plans.get(key) else {
        return Ok(());
    };
    child.env(
        "TOKEN_USAGE_PLAN_AUTHENTICATION",
        entry["options"]["authentication"]
            .as_str()
            .unwrap_or("automatic"),
    );
    for &(field, var) in mapping {
        if let Some(value) = entry
            .get(field)
            .or_else(|| entry["options"].get(field))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
        {
            if id == "kimi" && field == "region" {
                child.env(
                    var,
                    if value == "cn" {
                        "https://api.kimi.com/coding/v1"
                    } else {
                        "https://api.kimi.ai/coding/v1"
                    },
                );
            } else {
                child.env(var, value);
            }
        }
    }
    Ok(())
}

/// Each provider subprocess receives only its own login and the platform/runtime settings it needs.
fn probe_environment(id: &str, command: &mut Command) {
    const COMMON: &[&str] = &[
        "HOME",
        "USERPROFILE",
        "CFFIXED_USER_HOME",
        "PATH",
        "PATHEXT",
        "SystemRoot",
        "WINDIR",
        "TEMP",
        "TMPDIR",
        "TMP",
        "APPDATA",
        "LOCALAPPDATA",
        "XDG_DATA_HOME",
        "XDG_CONFIG_HOME",
        "XDG_CACHE_HOME",
        "XDG_RUNTIME_DIR",
        "XDG_STATE_HOME",
        "DBUS_SESSION_BUS_ADDRESS",
        "SSH_AUTH_SOCK",
        "HTTPS_PROXY",
        "HTTP_PROXY",
        "NO_PROXY",
        "ALL_PROXY",
        "http_proxy",
        "https_proxy",
        "no_proxy",
        "all_proxy",
        "SSL_CERT_FILE",
        "SSL_CERT_DIR",
        "LANG",
        "LC_ALL",
        "TOKEN_USAGE_PLAN_AUTHENTICATION",
        "TOKEN_USAGE_PROFILE_AUTHENTICATION",
    ];
    let keys: &[&str] = match id {
        "claude" => &[
            "CLAUDE_CODE_OAUTH_TOKEN",
            "CLAUDE_CONFIG_DIR",
            "ANTHROPIC_BASE_URL",
            "ANTHROPIC_API_KEY",
            "ANTHROPIC_AUTH_TOKEN",
            "TOKEN_USAGE_CLAUDE_SESSION",
        ],
        "cursor" => &[
            "CURSOR_USAGE_COOKIE",
            "TOKEN_USAGE_CURSOR_PLAN",
            "TOKEN_USAGE_CURSOR_SUBJECT",
        ],
        "kimi" => &[
            "KIMI_CODE_BASE_URL",
            "KIMI_CODE_API_KEY",
            "KIMI_API_KEY",
            "KIMI_CODE_HOME",
            "KIMI_SHARE_DIR",
            "KIMI_HOME",
            "KIMI_CODE_OAUTH_HOST",
            "KIMI_OAUTH_HOST",
        ],
        "opencode" => &[
            "OPENCODE_AUTH_CONTENT",
            "OPENCODE_GO_API_KEY",
            "OPENCODE_API_KEY",
            "OPENCODE_GO_COOKIE",
            "OPENCODE_GO_WORKSPACE_ID",
        ],
        "zcode" => &[
            "ZAI_CODING_PLAN_REGION",
            "ZAI_CODING_PLAN_API_KEY",
            "ZAI_API_KEY",
            "BIGMODEL_API_KEY",
            "ZCODE_HOME",
        ],
        "minimax" => &[
            "MINIMAX_REGION",
            "MINIMAX_MODEL",
            "MINIMAX_API_KEY",
            "MINIMAX_COOKIE",
            "MINIMAX_GROUP_ID",
        ],
        "antigravity" => &[
            "ANTIGRAVITY_HOME",
            "ANTIGRAVITY_CLI_DIR",
            "ANTIGRAVITY_USER_DATA_DIR",
            "GEMINI_HOME",
            "GEMINI_CLI_HOME",
            "GEMINI_API_KEY",
            "GOOGLE_API_KEY",
            "GOOGLE_APPLICATION_CREDENTIALS",
            "CLOUDSDK_CONFIG",
        ],
        "grok" => &["GROK_HOME", "XAI_API_KEY", "GROK_API_KEY"],
        _ => &[],
    };
    command.env_clear();
    for &key in COMMON.iter().chain(keys) {
        if let Some(v) = std::env::var_os(key) {
            command.env(key, v);
        }
    }
}

fn probe(
    root: &Path,
    home: &Path,
    id: &str,
    row: Option<&Value>,
    credential: &mut Option<String>,
    native_session: Option<&crate::desktop_rpc::CursorSession>,
    grants: &Value,
) -> Result<Value> {
    let path = provider_executable(id);
    let method = row
        .and_then(|v| v["loginMethod"].as_str())
        .map(str::to_owned)
        .or_else(|| std::env::var("TOKEN_USAGE_PROFILE_AUTHENTICATION").ok());
    let excluded = matches!(method.as_deref(), Some("apiKey") if matches!(id,"codex"|"claude"|"grok"|"cursor"))
        || matches!(method.as_deref(),Some("geminiKey"|"gcloud") if id=="antigravity");
    let mut result = json!({"windows":[]});
    if excluded {
        result["message"] =
            json!("Account subscription quota is unavailable for this API or cloud credential.");
    } else if id != "devin" && (!matches!(id, "antigravity" | "grok") || path.is_some()) {
        let mut command = Command::new(std::env::current_exe().map_err(|e| e.to_string())?);
        probe_environment(id, &mut command);
        command
            .arg("__plan-quota")
            .arg(id)
            .env("TOKEN_USAGE_DATA_DIR", root);
        configure_plan(root, id, &mut command)?;
        let mut effective_home = home.to_path_buf();
        if let Some(row) = row {
            let vars = profiles::scoped(root, row).map_err(|e| e.to_string())?;
            profiles::apply_env(&mut command, &vars);
            if let Some(home) = vars["set"]["HOME"].as_str() {
                effective_home = home.into();
            }
        }
        let mut should_fetch = true;
        if id == "cursor" {
            let found;
            let session = if let Some(s) = native_session {
                s
            } else {
                found = selected_cursor_session(root)?;
                &found
            };
            *credential = session.fingerprint.clone();
            if let Some(cookie) = &session.cookie {
                command.env("CURSOR_USAGE_COOKIE", cookie);
                if native_session.is_some() {
                    for (field, var) in [
                        ("subject", "TOKEN_USAGE_CURSOR_SUBJECT"),
                        ("plan", "TOKEN_USAGE_CURSOR_PLAN"),
                    ] {
                        if let Some(v) = grants["cursor"][field]
                            .as_str()
                            .filter(|v| v.len() <= 512 && !v.chars().any(char::is_control))
                        {
                            command.env(var, v);
                        }
                    }
                }
            } else {
                should_fetch = false;
                result["message"] = json!(session.message.map(|m| {
                    if m == "Allow Cursor sign-in access to load dashboard token usage." {
                        "Allow Cursor sign-in access to load account quota."
                    } else {
                        m
                    }
                }));
            }
        }
        let claude = &grants["claude"];
        if id == "claude"
            && claude["profile"] == row.map_or(Value::Null, |r| r["id"].clone())
            && let Some(token) = claude["session"]
                .as_str()
                .filter(|s| !s.is_empty() && s.len() < 24576 && !s.chars().any(char::is_control))
        {
            command.env("TOKEN_USAGE_CLAUDE_SESSION", token);
        }
        if matches!(id, "antigravity" | "grok") {
            command.arg("cli").arg(path.as_ref().unwrap());
        } else {
            command.arg("fetch").arg(effective_home);
        }
        if should_fetch {
            // The child isolates credentials across concurrently scanned profiles and applies provider timeouts.
            let output = command
                .stdin(Stdio::null())
                .stderr(Stdio::null())
                .output()
                .map_err(|e| e.to_string())?;
            result = if output.status.success() {
                serde_json::from_slice(&output.stdout)
                    .map_err(|_| "Invalid account quota response.")?
            } else {
                json!({"windows":[],"message":"The provider did not return account quota. Check your sign-in or API key."})
            };
        }
    }
    if quotas::array(&result["windows"]).is_empty() && result["message"].is_null() {
        result["message"] = json!(format!(
            "{} did not expose quota for this sign-in on this platform.",
            providers::title(id)
        ));
    }
    result["provider"] = json!(id);
    result["checkedAt"] = json!(quotas::now());
    result["executablePath"] = json!(path);
    if let Some(windows) = result["windows"].as_array_mut() {
        for window in windows {
            if !window["resetsAt"].is_null() {
                window["resetsAt"] = quotas::reference(&window["resetsAt"]);
            }
        }
    }
    Ok(result)
}

pub(super) fn collect(
    readings: &mut Readings,
    source: LocalInputs<'_>,
    ids: &[&str],
    cursor: Option<&crate::desktop_rpc::CursorSession>,
    grants: &Value,
) -> Result<()> {
    let LocalInputs {
        root,
        home,
        env,
        config,
        registry,
    } = source;
    let read = |id: &str| -> Result<(Option<Value>, Option<String>)> {
        let mut credential = None;
        let selected = &registry["active"][id];
        let profile = quotas::array(&registry["profiles"])
            .iter()
            .find(|p| p["provider"] == id && &p["id"] == selected);
        let status = match id {
            "codex"
                if !selected.is_null()
                    && profile.is_none_or(|p| profiles::scoped(root, p).is_err()) =>
            {
                Some(
                    json!({"provider":id,"windows":[],"checkedAt":quotas::now(),"message":"The selected account configuration is unavailable."}),
                )
            }
            "codex" => crate::codex_account::quota_rows(root, true)
                .map_err(|e| e.to_string())?
                .into_iter()
                .find(|r| r["isSelected"] == true)
                .map(|mut r| r["status"].take()),
            "qoder" | "qoder-cn" => {
                let response = agent::scan(
                    &json!({"home":home,"environment":env,"dataDirectory":root,"sources":[{"id":id,"path":config["sourceOptions"][id]["path"],"read":false,"quota":true}]}),
                )?;
                response[id].get("quota").filter(|v| v.is_object()).cloned()
            }
            _ => Some(if selected.is_null() || profile.is_some() {
                probe(root,home,id,profile,&mut credential,cursor,grants).unwrap_or_else(|_|json!({"provider":id,"windows":[],"checkedAt":quotas::now(),"message":"The selected account configuration is unavailable."}))
            } else {
                json!({"provider":id,"windows":[],"checkedAt":quotas::now(),"message":"The selected account configuration is unavailable."})
            }),
        };
        Ok((status, credential))
    };
    for batch in ids.chunks(4) {
        let found = std::thread::scope(|scope| {
            let work: Vec<_> = batch
                .iter()
                .map(|&id| (id, scope.spawn(move || read(id))))
                .collect();
            work.into_iter()
                .map(|(id, worker)| {
                    let (status, credential) =
                        worker.join().map_err(|_| "Account probe interrupted.")??;
                    Ok((id, status, credential))
                })
                .collect::<Result<Vec<_>>>()
        })?;
        for (id, status, credential) in found {
            if id == "cursor" {
                readings.cursor_credential = credential;
            }
            if let Some(mut status) = status {
                if status["checkedAt"].is_string() {
                    status["checkedAt"] = quotas::reference(&status["checkedAt"]);
                }
                readings.accounts.insert(id.to_owned(), status);
            }
        }
    }
    Ok(())
}
