use serde_json::{Map, Value, json};
use std::fs::{self, DirBuilder, OpenOptions};
use std::io::{self, Write};
use std::path::Path;

pub type Object = Map<String, Value>;

fn defaults() -> Object {
    json!({
        "language": "english", "appIcon": "light", "showMenuBar": true, "showDock": true,
        "refreshPricesAutomatically": true, "polling": {}, "remoteHosts": []
    })
    .as_object()
    .unwrap()
    .clone()
}

fn menu_defaults() -> Object {
    json!({
        "label": "quota", "density": "compact", "measure": "used", "order": "configured",
        "quotaWindowPreference": "fiveHour"
    })
    .as_object()
    .unwrap()
    .clone()
}

pub fn merged(parent: &Object, key: &str, mut base: Object) -> Object {
    if let Some(value) = parent.get(key).and_then(Value::as_object) {
        base.extend(value.clone());
    }
    base
}

pub(crate) fn menu_trend(value: &Value) -> Option<&'static str> {
    match value.as_str()? {
        "day" | "last24h" => Some("last24h"),
        "week" => Some("week"),
        "total" | "month" => Some("month"),
        _ => None,
    }
}

pub fn menu_options(fields: &Object) -> Object {
    let mut menu = merged(fields, "menuBarOptions", menu_defaults());
    if matches!(
        menu.get("label").and_then(Value::as_str),
        Some("tokensToday" | "spendToday")
    ) {
        menu.insert("label".into(), json!("quota"));
    }
    if let Some(trend) = menu.get("tokenTrend") {
        menu.insert(
            "tokenTrend".into(),
            json!(menu_trend(trend).unwrap_or("week")),
        );
    }
    menu
}

fn display(mut fields: Object) -> Object {
    fields.insert(
        "menuBarOptions".into(),
        Value::Object(menu_options(&fields)),
    );
    crate::performance::describe(&mut fields);
    fields
}

pub fn settings(root: &Path) -> io::Result<Value> {
    let mut fields = defaults();
    fields.extend(crate::store::read::<Object>(root, "settings.json")?);
    Ok(Value::Object(display(fields)))
}

pub fn change_settings(
    root: &Path,
    apply: impl FnOnce(&mut Object) -> Result<(), String>,
) -> Result<Value, String> {
    update(root, "settings.json", defaults(), |fields| {
        apply(fields)?;
        Ok(true)
    })
    .map(|saved| Value::Object(display(saved)))
}

pub fn update(
    root: &Path,
    name: &str,
    fallback: Object,
    apply: impl FnOnce(&mut Object) -> Result<bool, String>,
) -> Result<Object, String> {
    update_document(root, name, fallback, apply)
}

pub(crate) fn update_document<T: serde::de::DeserializeOwned + serde::Serialize + Default>(
    root: &Path,
    name: &str,
    fallback: T,
    apply: impl FnOnce(&mut T) -> Result<bool, String>,
) -> Result<T, String> {
    update_json(root, name, fallback, false, apply)
}

pub(crate) fn update_cache<T: serde::de::DeserializeOwned + serde::Serialize + Default>(
    root: &Path,
    name: &str,
    apply: impl FnOnce(&mut T) -> Result<bool, String>,
) -> Result<T, String> {
    update_json(root, name, T::default(), true, apply)
}

pub(crate) fn lock(root: &Path, name: &str) -> io::Result<fs::File> {
    let mut directory = DirBuilder::new();
    directory.recursive(true);
    let mut open = OpenOptions::new();
    open.create(true).read(true).write(true).truncate(false);
    #[cfg(unix)]
    {
        use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
        directory.mode(0o700);
        open.mode(0o600);
    }
    directory.create(root)?;
    let file = open.open(root.join(name))?;
    file.lock()?;
    Ok(file)
}

fn update_json<T: serde::de::DeserializeOwned + serde::Serialize + Default>(
    root: &Path,
    name: &str,
    mut fallback: T,
    cache: bool,
    apply: impl FnOnce(&mut T) -> Result<bool, String>,
) -> Result<T, String> {
    fn write(root: &Path, name: &str, value: &impl serde::Serialize) -> io::Result<()> {
        let mut temporary = tempfile::NamedTempFile::new_in(root)?;
        let mut buffer = io::BufWriter::new(temporary.as_file_mut());
        serde_json::to_writer(&mut buffer, value)?;
        buffer.flush()?;
        drop(buffer);
        let path = root.join(name);
        for attempt in 0..6 {
            match temporary.persist(&path) {
                Ok(_) => return Ok(()),
                Err(error)
                    if cfg!(windows)
                        && error.error.kind() == io::ErrorKind::PermissionDenied
                        && attempt < 5 =>
                {
                    temporary = error.file;
                    std::thread::sleep(std::time::Duration::from_millis(20 * (attempt + 1)));
                }
                Err(error) => return Err(error.error),
            }
        }
        unreachable!()
    }

    // All writers of the shared JSON store use this lock before replacing a document.
    let _lock = lock(root, ".lock").map_err(|error| error.to_string())?;
    if root.join(name).is_file() {
        match crate::store::read(root, name) {
            Ok(saved) => fallback = saved,
            Err(error) if cache && error.kind() == io::ErrorKind::InvalidData => {}
            Err(error) => return Err(error.to_string()),
        }
    }
    if apply(&mut fallback)? {
        write(root, name, &fallback).map_err(|error| error.to_string())?;
    }
    Ok(fallback)
}

/// Swift's Codable projection intentionally omits fields added by other clients.
fn mac_settings(fields: &Object) -> Object {
    let mut result = defaults();
    result.remove("appIcon");
    result.extend(fields.clone());
    if fields.get("menuBarOptions").is_some_and(Value::is_object) {
        let options = menu_options(fields);
        result.insert("menuBarOptions".into(), Value::Object(options));
    }
    crate::performance::describe(&mut result);
    result
}

pub fn macos_read(root: &Path) -> io::Result<Object> {
    Ok(mac_settings(&crate::store::read(root, "settings.json")?))
}

fn apply_projection(fields: &mut Object, before: &Object, after: &Object) {
    for key in before
        .keys()
        .chain(after.keys().filter(|key| !before.contains_key(*key)))
    {
        let old = before.get(key);
        let new = after.get(key);
        if old == new {
            continue;
        }
        if matches!(
            (old, new),
            (Some(Value::Object(_)), None | Some(Value::Object(_)))
                | (None, Some(Value::Object(_)))
        ) {
            let empty = Object::new();
            let mut child = match fields.remove(key) {
                Some(Value::Object(existing)) => existing,
                _ => Object::new(),
            };
            apply_projection(
                &mut child,
                old.and_then(Value::as_object).unwrap_or(&empty),
                new.and_then(Value::as_object).unwrap_or(&empty),
            );
            if new.is_some() || !child.is_empty() {
                fields.insert(key.clone(), Value::Object(child));
            }
            continue;
        }
        match new {
            Some(Value::Array(hosts)) if key == "remoteHosts" => {
                // Existing SSH entries may also carry configuration unknown to this GUI.
                let existing: std::collections::HashMap<&str, &Value> = fields
                    .get(key)
                    .and_then(Value::as_array)
                    .into_iter()
                    .flatten()
                    .filter_map(|v| Some((v["destination"].as_str()?, v)))
                    .collect();
                let hosts = hosts
                    .iter()
                    .map(|v| {
                        v["destination"]
                            .as_str()
                            .and_then(|name| existing.get(name).copied())
                            .unwrap_or(v)
                            .clone()
                    })
                    .collect();
                fields.insert(key.clone(), Value::Array(hosts));
            }
            Some(value) => {
                fields.insert(key.clone(), value.clone());
            }
            None => {
                fields.remove(key);
            }
        }
    }
}

pub fn macos_edit(root: &Path) -> Result<(), String> {
    update(root, "settings.json", Object::new(), |fields| {
        let snapshot = mac_settings(fields);
        {
            let mut out = io::stdout().lock();
            serde_json::to_writer(&mut out, &snapshot).map_err(|e| e.to_string())?;
            out.write_all(b"\n")
                .and_then(|_| out.flush())
                .map_err(|e| e.to_string())?;
        }
        // EOF without a complete pair aborts the transaction, including on GUI exit.
        let [mut before, mut after]: [Object; 2] =
            serde_json::from_reader(io::stdin().lock()).map_err(|e| e.to_string())?;
        for key in [
            crate::performance::POLLING_KEY,
            crate::performance::LIVE_KEY,
        ] {
            before.remove(key);
            after.remove(key);
        }
        if before == after {
            return Ok(false);
        }
        *fields = snapshot;
        fields.remove(crate::performance::POLLING_KEY);
        fields.remove(crate::performance::LIVE_KEY);
        apply_projection(fields, &before, &after);
        Ok(true)
    })?;
    Ok(())
}
