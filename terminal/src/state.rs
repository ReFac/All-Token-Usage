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

pub fn menu_defaults() -> Object {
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

fn display(mut fields: Object) -> Object {
    fields.insert(
        "menuBarOptions".into(),
        Value::Object(merged(&fields, "menuBarOptions", menu_defaults())),
    );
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
    mut fallback: Object,
    apply: impl FnOnce(&mut Object) -> Result<bool, String>,
) -> Result<Object, String> {
    fn write(root: &Path, name: &str, value: &Object) -> io::Result<()> {
        let mut temporary = tempfile::NamedTempFile::new_in(root)?;
        serde_json::to_writer(&mut temporary, value)?;
        temporary.flush()?;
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

    fn lock(root: &Path) -> io::Result<fs::File> {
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
        let file = open.open(root.join(".lock"))?;
        file.lock()?;
        Ok(file)
    }

    // Swift and Python also lock this file before replacing a shared JSON document.
    let _lock = lock(root).map_err(|error| error.to_string())?;
    if root.join(name).is_file() {
        fallback = crate::store::read(root, name).map_err(|error| error.to_string())?;
    }
    if apply(&mut fallback)? {
        write(root, name, &fallback).map_err(|error| error.to_string())?;
    }
    Ok(fallback)
}
