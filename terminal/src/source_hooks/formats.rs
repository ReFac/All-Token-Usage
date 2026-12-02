use super::{Change, ID, MARKER, Object, Result, files};
use serde_json::{Value, json};
use std::path::Path;

type Plan = (bool, Option<&'static str>, Vec<Change>);
const STRUCTURE: &str = "The existing hook settings have an incompatible structure.";
const OPEN_CODE: &str = "Live notifications require a version of OpenCode with the v1 event API.";

fn child(parent: &Object, key: &str) -> Result<Object> {
    parent
        .get(key)
        .map(|v| v.as_object().cloned().ok_or_else(|| STRUCTURE.to_owned()))
        .transpose()
        .map(Option::unwrap_or_default)
}
fn list(parent: &Object, key: &str) -> Result<Vec<Value>> {
    parent
        .get(key)
        .map(|v| v.as_array().cloned().ok_or_else(|| STRUCTURE.to_owned()))
        .transpose()
        .map(Option::unwrap_or_default)
}
fn existing_config(config: &Object, receipt: &Object) -> Option<Vec<u8>> {
    (!config.is_empty() || receipt.get("hadConfig") == Some(&Value::Bool(true)))
        .then(|| files::dump(config))
}
fn keep_map(parent: &mut Object, key: &str, value: Object, had: bool) {
    if value.is_empty() && !had {
        parent.remove(key);
    } else {
        parent.insert(key.into(), Value::Object(value));
    }
}
fn keep_list(parent: &mut Object, key: &str, value: Vec<Value>, had: bool) {
    if value.is_empty() && !had {
        parent.remove(key);
    } else {
        parent.insert(key.into(), Value::Array(value));
    }
}
fn flag(receipt: &Object, key: &str) -> bool {
    receipt.get(key).and_then(Value::as_bool) == Some(true)
}

fn ascii(value: &str) -> String {
    let mut out = String::new();
    for ch in value.chars() {
        if (' '..='~').contains(&ch) {
            out.push(ch);
        } else {
            for word in ch.encode_utf16(&mut [0; 2]) {
                out.push_str(&format!("\\u{word:04x}"));
            }
        }
    }
    out
}
fn arguments(argv: &[String], ascii_only: bool) -> String {
    let values: Vec<_> = argv
        .iter()
        .map(|word| {
            let escaped = serde_json::to_string(word).unwrap();
            if ascii_only { ascii(&escaped) } else { escaped }
        })
        .collect();
    format!("[{}]", values.join(", "))
}
fn command(argv: &[String]) -> Result<String> {
    if cfg!(windows) {
        let mut parts = Vec::new();
        for word in argv {
            if word.contains(['%', '!', '"']) {
                return Err(
                    "The Windows launcher path contains unsupported shell characters.".into(),
                );
            }
            let extra = if word.contains([' ', '\t']) {
                word.chars().rev().take_while(|c| *c == '\\').count()
            } else {
                0
            };
            parts.push(format!("\"{word}{}\"", "\\".repeat(extra)));
        }
        Ok(parts.join(" "))
    } else {
        Ok(argv
            .iter()
            .map(|word| {
                if word
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || b"_@%+=:,./-".contains(&c))
                {
                    word.clone()
                } else {
                    format!("'{}'", word.replace('\'', "'\"'\"'"))
                }
            })
            .collect::<Vec<_>>()
            .join(" "))
    }
}
fn group(name: &str, argv: &[String]) -> Result<Value> {
    let hook = if cfg!(windows) && name == "claude" {
        json!({"type":"command","command":argv[0],"args":argv[1..],"timeout":10})
    } else if name == "gemini" {
        json!({"name":ID,"type":"command","command":command(argv)?,"timeout":10000})
    } else {
        json!({"type":"command","command":command(argv)?,"timeout":10})
    };
    Ok(json!({"hooks":[hook]}))
}

fn json_hook(
    name: &str,
    path: &Path,
    action: &str,
    prior: Option<&[String]>,
    argv: Option<&[String]>,
    receipt: &mut Object,
) -> Result<Plan> {
    let original = files::read(path)?;
    let mut config = files::object(original.as_deref())?;
    let mut hooks = child(&config, "hooks")?;
    let mut entries = list(&hooks, "SessionEnd")?;
    let expected = prior.map(|args| group(name, args)).transpose()?;
    let index = expected
        .as_ref()
        .and_then(|e| entries.iter().position(|v| v == e));
    if let Some(old) = expected.as_ref() {
        if entries.iter().filter(|v| *v == old).count() > 1 {
            return Err("Multiple identical hook entries exist.".into());
        }
        if index.is_none()
            && entries
                .iter()
                .flat_map(|g| g["hooks"].as_array().into_iter().flatten())
                .any(|entry| {
                    entry.is_object()
                        && (entry["name"] == ID || entry["command"] == old["hooks"][0]["command"])
                })
        {
            return Err("The installed hook was modified.".into());
        }
    }
    let disabled = config.get("disableAllHooks") == Some(&json!(true))
        || name == "gemini"
            && config
                .get("hooksConfig")
                .is_some_and(|v| v["enabled"] == false);
    let warning = disabled
        .then_some("The provider's settings disable hooks. Passive collection remains available.");
    if action == "status" {
        return Ok((index.is_some(), warning, vec![]));
    }
    if let Some(args) = argv {
        if let Some(warning) = warning {
            return Err(warning.into());
        }
        let entry = group(name, args)?;
        if let Some(i) = index {
            entries[i] = entry;
        } else if entries.contains(&entry) {
            return Err("An identical unmanaged hook already exists.".into());
        } else {
            entries.push(entry);
        }
        if prior.is_none() {
            receipt.insert("hadConfig".into(), json!(original.is_some()));
            receipt.insert("hadHooks".into(), json!(config.contains_key("hooks")));
            receipt.insert("hadEvent".into(), json!(hooks.contains_key("SessionEnd")));
        }
        hooks.insert("SessionEnd".into(), entries.into());
        config.insert("hooks".into(), hooks.into());
    } else if let Some(i) = index {
        entries.remove(i);
        keep_list(&mut hooks, "SessionEnd", entries, flag(receipt, "hadEvent"));
        keep_map(&mut config, "hooks", hooks, flag(receipt, "hadHooks"));
    } else {
        return Ok((false, warning, vec![]));
    }
    Ok((
        argv.is_some(),
        warning,
        vec![Change::new(
            path,
            original,
            existing_config(&config, receipt),
        )],
    ))
}

fn toml_hook(
    name: &str,
    path: &Path,
    action: &str,
    prior: Option<&[String]>,
    argv: Option<&[String]>,
    receipt: &mut Object,
) -> Result<Plan> {
    let original = files::read(path)?;
    let data = std::str::from_utf8(original.as_deref().unwrap_or_default())
        .map_err(|_| "Invalid UTF-8 TOML configuration.")?;
    let body = data.strip_prefix('\u{feff}').unwrap_or(data);
    let marker = format!("# {MARKER} ({name})");
    let block = |args: &[String], eol: &str| {
        format!("{marker}{eol}notify = {}{eol}", arguments(args, false))
    };
    let blocks: Vec<_> = prior
        .into_iter()
        .flat_map(|args| ["\n", "\r\n"].into_iter().map(|eol| block(args, eol)))
        .collect();
    let matched: Vec<_> = blocks
        .iter()
        .filter(|block| {
            body.matches(block.as_str()).count() == 1
                && (body.starts_with(block.as_str()) || body.contains(&format!("\n{block}")))
        })
        .collect();
    let existing = (matched.len() == 1).then(|| matched[0]);
    // Validate before modifying and detect an existing root notify key, including quoted names.
    let parsed = body
        .parse::<toml_edit::DocumentMut>()
        .map_err(|_| "The existing TOML configuration is invalid.")?;
    if existing.is_none() && (parsed.contains_key("notify") || body.contains(&marker)) {
        return Err("The TOML notify setting is already in use or has been modified.".into());
    }
    if action == "status" {
        return Ok((existing.is_some(), None, vec![]));
    }
    let next = if let Some(args) = argv {
        if prior.is_none() {
            receipt.insert("hadConfig".into(), json!(original.is_some()));
        }
        let replacement = block(args, if body.contains("\r\n") { "\r\n" } else { "\n" });
        existing.map_or_else(
            || format!("{replacement}{body}"),
            |old| body.replacen(old, &replacement, 1),
        )
    } else if let Some(old) = existing {
        body.replacen(old, "", 1)
    } else {
        return Ok((false, None, vec![]));
    };
    let next = format!(
        "{}{}",
        if data.len() != body.len() {
            "\u{feff}"
        } else {
            ""
        },
        next
    );
    let after = (!next.is_empty() || flag(receipt, "hadConfig")).then(|| next.into_bytes());
    Ok((
        argv.is_some(),
        None,
        vec![Change::new(path, original, after)],
    ))
}

fn plugin(name: &str, args: &[String], legacy: bool) -> Vec<u8> {
    let runner = include_str!("runner.js.in")
        .replace(
            "__DETACH_OPTION__",
            if legacy {
                ""
            } else {
                ", detached: globalThis.process.platform === 'win32'"
            },
        )
        .replacen("__ARGUMENTS__", &arguments(args, true), 1);
    let tail = match name {
        "omp" => include_str!("omp-notify.ts"),
        "opencode" => include_str!("opencode-notify.js"),
        _ => include_str!("openclaw-notify.js"),
    };
    (runner + tail).into_bytes()
}
fn grok_plugin(args: &[String]) -> Result<Vec<u8>> {
    // Keep byte compatibility with files installed by the Python releases (including key order).
    let command = ascii(&serde_json::to_string(&command(args)?).unwrap());
    Ok(format!("{{\n  \"hooks\": {{\n    \"SessionEnd\": [\n      {{\n        \"hooks\": [\n          {{\n            \"type\": \"command\",\n            \"command\": {command},\n            \"timeout\": 10\n          }}\n        ]\n      }}\n    ]\n  }}\n}}\n").into_bytes())
}
fn standalone(
    name: &str,
    path: &Path,
    action: &str,
    prior: Option<&[String]>,
    argv: Option<&[String]>,
) -> Result<Plan> {
    let content = |args: &[String], legacy| {
        if name == "grok" {
            grok_plugin(args)
        } else {
            Ok(plugin(name, args, legacy))
        }
    };
    let original = files::read(path)?;
    if let Some(old) = &original {
        let args = prior.ok_or("An unmanaged file occupies the hook path.")?;
        if *old != content(args, false)? && *old != content(args, true)? {
            return Err("The installed hook file was modified.".into());
        }
    } else if name == "omp" && action != "disable" {
        let parent = path.parent().ok_or("Invalid extension path.")?;
        if [
            "tokentracker-notify.ts",
            "tokentracker-notify.js",
            "clis-token-usage-notify.js",
        ]
        .iter()
        .any(|file| std::fs::symlink_metadata(parent.join(file)).is_ok())
        {
            return Err("An existing pi/oh-my-pi usage extension was left unchanged.".into());
        }
    }
    let warning = (name == "opencode").then_some(OPEN_CODE);
    if action == "status" {
        return Ok((original.is_some(), warning, vec![]));
    }
    Ok((
        argv.is_some(),
        warning,
        vec![Change::new(
            path,
            original,
            argv.map(|args| content(args, false)).transpose()?,
        )],
    ))
}

fn openclaw(
    path: &Path,
    action: &str,
    prior: Option<&[String]>,
    argv: Option<&[String]>,
    receipt: &mut Object,
) -> Result<Plan> {
    let folder = path
        .parent()
        .ok_or("Invalid OpenClaw path.")?
        .join("extensions")
        .join(ID);
    let original = files::read(path)?;
    let mut config = files::object(original.as_deref())?;
    let mut plugins = child(&config, "plugins")?;
    let mut entries = child(&plugins, "entries")?;
    let mut loading = child(&plugins, "load")?;
    let mut paths = list(&loading, "paths")?;
    let mut allow = list(&plugins, "allow")?;
    let deny = list(&plugins, "deny")?;
    let installed = prior.is_some();
    let expected = json!({"enabled":true});
    let location = json!(folder);
    if entries
        .get(ID)
        .is_some_and(|v| !installed || v != &expected)
    {
        return Err("The OpenClaw plugin entry is unmanaged or was modified.".into());
    }
    let external = |list: &[Value], item: &Value| {
        list.iter().filter(|v| *v == item).count() > usize::from(installed)
    };
    if external(&paths, &location) || external(&allow, &json!(ID)) {
        return Err("The OpenClaw plugin has an unmanaged registration.".into());
    }
    let disabled = plugins.get("enabled") == Some(&json!(false)) || deny.contains(&json!(ID));
    let warning = if disabled {
        Some("OpenClaw's plugin policy disables this hook. Passive collection remains available.")
    } else if installed && plugins.contains_key("allow") && !allow.contains(&json!(ID)) {
        Some("OpenClaw's allowlist omits this hook. Passive collection remains available.")
    } else {
        None
    };
    let mut changes = Vec::new();
    for (file, known) in [
        (
            "openclaw.plugin.json",
            Some(include_bytes!("openclaw.plugin.json").as_slice()),
        ),
        (
            "package.json",
            Some(include_bytes!("package.json").as_slice()),
        ),
        ("index.js", None),
    ] {
        let dest = folder.join(file);
        let old = files::read(&dest)?;
        if let Some(data) = old.as_ref() {
            let args = prior.ok_or("An unmanaged file occupies the OpenClaw plugin path.")?;
            let matches = if let Some(known) = known {
                data == known
            } else {
                *data == plugin("openclaw", args, false) || *data == plugin("openclaw", args, true)
            };
            if !matches {
                return Err("An OpenClaw plugin file was modified.".into());
            }
        }
        let next =
            argv.map(|args| known.map_or_else(|| plugin("openclaw", args, false), <[u8]>::to_vec));
        changes.push(Change::new(&dest, old, next));
    }
    if action == "status" {
        return Ok((
            installed
                && entries.contains_key(ID)
                && paths.contains(&location)
                && changes.iter().all(|entry| entry.before.is_some()),
            warning,
            vec![],
        ));
    }
    if argv.is_some() {
        if disabled {
            return Err(warning.unwrap_or("Plugin disabled.").into());
        }
        if !installed {
            for (key, had) in [
                ("hadConfig", original.is_some()),
                ("hadPlugins", config.contains_key("plugins")),
                ("hadEntries", plugins.contains_key("entries")),
                ("hadLoad", plugins.contains_key("load")),
                ("hadPaths", loading.contains_key("paths")),
            ] {
                receipt.insert(key.into(), json!(had));
            }
        }
        if !paths.contains(&location) {
            paths.push(location);
        }
        if plugins.contains_key("allow") && !allow.contains(&json!(ID)) {
            allow.push(json!(ID));
            plugins.insert("allow".into(), allow.into());
        }
        entries.insert(ID.into(), expected);
        loading.insert("paths".into(), paths.into());
        plugins.insert("entries".into(), entries.into());
        plugins.insert("load".into(), loading.into());
        config.insert("plugins".into(), plugins.into());
    } else if installed {
        entries.remove(ID);
        paths.retain(|v| v != &location);
        allow.retain(|v| v != ID);
        if plugins.contains_key("allow") {
            plugins.insert("allow".into(), allow.into());
        }
        keep_list(&mut loading, "paths", paths, flag(receipt, "hadPaths"));
        keep_map(&mut plugins, "load", loading, flag(receipt, "hadLoad"));
        keep_map(
            &mut plugins,
            "entries",
            entries,
            flag(receipt, "hadEntries"),
        );
        keep_map(&mut config, "plugins", plugins, flag(receipt, "hadPlugins"));
    } else {
        return Ok((false, None, vec![]));
    }
    let change = Change::new(path, original, existing_config(&config, receipt));
    if installed && argv.is_none() {
        changes.insert(0, change);
    } else {
        changes.push(change);
    }
    Ok((
        argv.is_some(),
        if argv.is_some() { None } else { warning },
        changes,
    ))
}

pub fn plan(
    name: &str,
    path: &Path,
    action: &str,
    prior: Option<&[String]>,
    argv: Option<&[String]>,
    receipt: &mut Object,
) -> Result<Plan> {
    match name {
        "claude" | "gemini" | "codebuddy" | "workbuddy" | "workbuddy-ai" => {
            json_hook(name, path, action, prior, argv, receipt)
        }
        "codex" | "acode" | "every-code" => toml_hook(name, path, action, prior, argv, receipt),
        "openclaw" => openclaw(path, action, prior, argv, receipt),
        _ => standalone(name, path, action, prior, argv),
    }
}
