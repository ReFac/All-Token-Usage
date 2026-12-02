use crate::{providers, state, store};
use serde_json::{Value, json};
use std::collections::HashSet;
use std::path::{Path, PathBuf};

pub fn absolute_path(raw: &str) -> Result<PathBuf, String> {
    if raw.trim().is_empty() || raw.chars().count() > 4096 || raw.chars().any(char::is_control) {
        return Err("Invalid file path.".into());
    }
    let raw = Path::new(raw);
    let path = if let Ok(relative) = raw.strip_prefix("~") {
        store::home().map_err(|e| e.to_string())?.join(relative)
    } else {
        raw.to_owned()
    };
    if !path.is_absolute() {
        return Err("Choose an absolute file path.".into());
    }
    Ok(path)
}

pub fn preference(
    root: &Path,
    provider: &str,
    action: &str,
    value: Option<&str>,
) -> Result<Value, String> {
    if !providers::ALL.iter().any(|(id, _)| *id == provider) {
        return Err("Invalid provider.".into());
    }
    if !matches!(action, "add" | "remove" | "restore" | "path") {
        return Err("Unknown source action.".into());
    }
    if action == "path" && value.is_none() {
        return Err("Specify an absolute path or - to clear the override.".into());
    }
    if matches!(action, "remove" | "restore") && value.is_some() {
        return Err("This operation does not accept a source path.".into());
    }
    let path = value.filter(|v| *v != "-").map(absolute_path).transpose()?;
    let settings = state::change_settings(root, |settings| {
        let mut choices = state::merged(settings, "sourceOptions", Default::default());
        let mut entry = state::merged(
            &choices,
            provider,
            json!({"mode":"automatic"}).as_object().unwrap().clone(),
        );
        let mode = entry["mode"].as_str().unwrap_or("automatic");
        match action {
            "remove" if mode != "removed" => {
                entry.insert("restoreMode".into(), json!(mode));
                entry.insert("mode".into(), json!("removed"));
            }
            "restore" if mode == "removed" => {
                let mode = entry.remove("restoreMode").unwrap_or(json!("automatic"));
                entry.insert("mode".into(), mode);
            }
            "add" => {
                entry.insert("mode".into(), json!("added"));
                entry.remove("restoreMode");
            }
            _ => {}
        }
        if let Some(path) = path {
            entry.insert("path".into(), json!(path.canonicalize().unwrap_or(path)));
        }
        if value == Some("-") {
            entry.remove("path");
        }
        choices.insert(provider.into(), Value::Object(entry));
        settings.insert("sourceOptions".into(), Value::Object(choices));
        Ok(())
    })?;
    Ok(settings)
}

pub fn list(root: &Path, data: &super::analytics::Data) -> Result<Value, String> {
    #[derive(serde::Deserialize, Default)]
    #[serde(default)]
    struct Observed {
        sources: state::Object,
        accounts: state::Object,
    }
    let state: Observed = store::read(root, "observations.json").map_err(|e| e.to_string())?;
    let config = data.config();
    let mut seen: HashSet<&str> = data
        .counts()
        .get("")
        .into_iter()
        .flat_map(|rows| rows.keys().map(String::as_str))
        .collect();
    seen.extend(data.local_inventory_providers());
    seen.extend(
        state
            .sources
            .iter()
            .filter(|(_, row)| {
                row["detected"] == true
                    || row["files"].as_u64().unwrap_or(0) > 0
                    || row["events"].as_u64().unwrap_or(0) > 0
            })
            .map(|(key, _)| key.as_str()),
    );
    seen.extend(
        state
            .accounts
            .iter()
            .filter(|(_, row)| {
                row["executablePath"]
                    .as_str()
                    .is_some_and(|s| !s.is_empty())
                    || row["windows"].as_array().is_some_and(|w| !w.is_empty())
            })
            .map(|(key, _)| key.as_str()),
    );
    let mut rows = Vec::new();
    for id in data.settings().provider_order() {
        let mut row =
            json!({"provider":id,"name":providers::title(id),"files":0,"events":0,"failures":0});
        if let Some(saved) = state.sources.get(id).and_then(Value::as_object) {
            row.as_object_mut().unwrap().extend(saved.clone());
        }
        row["detected"] = json!(seen.contains(id));
        row["preference"] = config["sourceOptions"]
            .get(id)
            .cloned()
            .unwrap_or_else(|| json!({"mode":"automatic"}));
        row["supportsHooks"] = json!(crate::source_hooks::PROVIDERS.contains(&id));
        row["polling"] = config["polling"]
            .get(id)
            .map(|v| json!({"usageSeconds":v["usageSeconds"],"quotaSeconds":v["quotaSeconds"]}))
            .unwrap_or_else(|| json!({"usageSeconds":900,"quotaSeconds":900}));
        rows.push(row);
    }
    Ok(Value::Array(rows))
}
