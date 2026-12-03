mod history;
mod originals;
mod protection;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::time::Duration;
use ureq::Agent;
use url::Url;

type Result<T> = crate::Result<T>;
const MEGABYTE: usize = 1024 * 1024;
const PACKAGE_LIMIT: usize = 24 * MEGABYTE;
const FILE_LIMIT: usize = 512;
const MANIFEST_LIMIT: usize = 256 * 1024;
const MARKER: &str = ".all-token-usage-managed-skill";

#[derive(Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Request {
    action: String,
    #[serde(default)]
    query: String,
    #[serde(default)]
    refresh: bool,
    #[serde(default)]
    repository: String,
    path: Option<String>,
    revision: Option<String>,
    slug: Option<String>,
    local_source: Option<String>,
    #[serde(default)]
    targets: Option<Vec<String>>,
    host: Option<String>,
    #[serde(default)]
    slugs: Vec<String>,
    #[serde(default)]
    entries: Vec<CatalogSelection>,
    #[serde(rename = "operationID")]
    operation_id: Option<String>,
    retention_hours: Option<u16>,
}

#[derive(Serialize, Deserialize)]
struct CatalogSelection {
    repository: String,
    path: Option<String>,
    revision: Option<String>,
    slug: Option<String>,
}

#[derive(Clone, Default, Serialize, Deserialize)]
struct Entry {
    id: String,
    slug: String,
    name: String,
    description: String,
    repository: Option<String>,
    path: Option<String>,
    revision: Option<String>,
    url: Option<String>,
    installs: Option<u64>,
}

#[derive(Clone)]
struct Target {
    id: &'static str,
    name: &'static str,
    available: bool,
    root: PathBuf,
    legacy: Option<PathBuf>,
    extra_roots: Vec<PathBuf>,
}

impl Target {
    fn all(home: &Path) -> Vec<Self> {
        let location = |variables: &[&str], default: &str| {
            variables
                .iter()
                .find_map(std::env::var_os)
                .filter(|p| !p.is_empty())
                .map(PathBuf::from)
                .filter(|p| p.is_absolute())
                .unwrap_or_else(|| home.join(default))
        };
        [
            (
                "claude",
                "Claude Code",
                location(&["CLAUDE_CONFIG_DIR"], ".claude"),
            ),
            ("codex", "Codex", location(&["CODEX_HOME"], ".codex")),
            (
                "acode",
                "AStudio",
                location(&["TOKENTRACKER_ACODE_HOME", "ACODE_HOME"], ".acode"),
            ),
            ("grok", "Grok Build", location(&["GROK_HOME"], ".grok")),
            ("antigravity", "Antigravity", home.join(".gemini/config")),
            (
                "gemini",
                "Gemini CLI",
                location(&["GEMINI_CLI_HOME", "GEMINI_HOME"], ".gemini"),
            ),
            (
                "opencode",
                "OpenCode",
                location(&["XDG_CONFIG_HOME"], ".config").join("opencode"),
            ),
            (
                "hermes",
                "Hermes Agent",
                location(&["HERMES_HOME"], ".hermes"),
            ),
        ]
        .into_iter()
        .map(|(id, name, base)| {
            let directory = base.join("skills");
            Self {
                id,
                name,
                available: crate::desktop_rpc::provider_executable(id).is_some(),
                root: if id == "codex" {
                    home.join(".agents/skills")
                } else {
                    directory.clone()
                },
                legacy: (id == "codex").then_some(directory),
                extra_roots: if id == "antigravity" {
                    ["antigravity-cli", "antigravity-ide", "antigravity"]
                        .into_iter()
                        .map(|profile| home.join(".gemini").join(profile).join("skills"))
                        .collect()
                } else {
                    Vec::new()
                },
            }
        })
        .collect()
    }

    fn install_roots(&self) -> impl Iterator<Item = &Path> + Clone {
        std::iter::once(self.root.as_path()).chain(self.legacy.as_deref())
    }

    fn location(&self, entry: &Entry) -> Location {
        let make = |root: &Path| Location {
            destination: root.join(&entry.slug),
            archive: root
                .with_file_name(".all-token-usage-skill-archive")
                .join(&entry.slug),
        };
        self.install_roots()
            .map(make)
            .find(|location| managed(&location.destination, &entry.id))
            .or_else(|| {
                self.install_roots()
                    .map(make)
                    .find(|location| managed(&location.archive, &entry.id))
            })
            .unwrap_or_else(|| make(&self.root))
    }
}

struct Location {
    destination: PathBuf,
    archive: PathBuf,
}

#[derive(Default, Serialize)]
struct Installed {
    entry: Entry,
    enabled: Vec<&'static str>,
    external: Vec<&'static str>,
    locked: Vec<&'static str>,
    managed: bool,
    #[serde(skip)]
    source: Option<PathBuf>,
    #[serde(skip)]
    external_paths: BTreeMap<&'static str, Vec<PathBuf>>,
}

#[derive(Serialize, Deserialize)]
struct Undo {
    #[serde(skip)]
    changes: Vec<history::Change>,
    slug: String,
    targets: Vec<String>,
}

#[derive(Serialize, Deserialize)]
#[serde(untagged)]
enum UndoRecord {
    Single(Undo),
    Batch(Vec<Undo>),
}

#[derive(Default, Serialize)]
#[serde(rename_all = "camelCase")]
struct SyncReport {
    skills: usize,
    installations: usize,
    errors: Vec<String>,
}

pub fn request(root: &Path, mut input: Request) -> Result<Value> {
    if let Some(host) = input.host.take() {
        if !crate::state::settings(root)?["remoteHosts"]
            .as_array()
            .is_some_and(|hosts| hosts.iter().any(|h| h["destination"] == host))
        {
            return Err("Choose a saved SSH host.".into());
        }
        return Ok(crate::ssh::skills(&host, &serde_json::to_value(input)?)?);
    }
    local_request(root, input)
}

pub(crate) fn local_request(root: &Path, input: Request) -> Result<Value> {
    if input.host.is_some() {
        return Err("Nested SSH skill requests are unsupported.".into());
    }
    let root = root.join("mini-apps/skills");
    let targets = Target::all(&crate::store::home()?);
    match input.action.as_str() {
        "list" => {
            let _lock = lock(&root)?;
            inventory(&root, &targets)
        }
        "configure" => {
            let _lock = lock(&root)?;
            let hidden = input
                .targets
                .as_ref()
                .map(|ids| selected(&targets, ids))
                .transpose()?;
            if let Some(hours) = input.retention_hours {
                history::retention(&root, &targets, hours)?;
            }
            if let Some(hidden) = hidden {
                write_json(&root, "hidden-targets.json", &hidden)?;
            }
            inventory(&root, &targets)
        }
        "syncAll" => sync_all(&root, &targets),
        "bulkInstall" | "bulkUninstall" => bulk(&root, &targets, &input),
        "discover" => {
            Ok(json!({"entries": discover(&root, &input)?, "targets": public_targets(&targets)}))
        }
        "inspect" => {
            let (entry, manifest) = if let Some(source) = &input.local_source {
                let skill = local_source(&targets, source, input.slug.as_deref())?;
                (skill.entry(), skill.manifest)
            } else {
                let skill = remote_skill(&http(), &input)?;
                (skill.entry, skill.manifest)
            };
            Ok(
                json!({"preview": {"entry": entry, "manifest": manifest}, "targets": public_targets(&targets)}),
            )
        }
        "install" => {
            let mut desired = selected(&targets, input.targets.as_deref().unwrap_or_default())?;
            if desired.is_empty() {
                return Err("Choose at least one tool.".into());
            }
            if desired.len() != input.targets.as_ref().map_or(0, Vec::len) {
                return Err("Invalid tool selection.".into());
            }
            let staged;
            let (entry, directory) = if let Some(source) = &input.local_source {
                let skill = local_source(&targets, source, input.slug.as_deref())?;
                (skill.entry(), skill.directory)
            } else {
                let client = http();
                let skill = remote_skill(&client, &input)?;
                staged = tempfile::tempdir()?;
                download(&client, &skill, staged.path())?;
                (skill.entry, staged.path().to_owned())
            };
            let _lock = lock(&root)?;
            publish(&root, &entry, |output| copy_package(&directory, output))?;
            desired.extend(
                targets
                    .iter()
                    .filter(|tool| managed(&tool.location(&entry).destination, &entry.id))
                    .map(|tool| tool.id),
            );
            apply(&root, &targets, &entry, desired, None, |step| {
                history::append(&root, &targets, &[step])
            })?;
            inventory(&root, &targets)
        }
        "set" => {
            let _lock = lock(&root)?;
            let slug = input.slug.ok_or("Select a skill.")?;
            let entry = package(&root, &slug)?.ok_or("This skill has no managed copy.")?;
            apply(
                &root,
                &targets,
                &entry,
                selected(&targets, input.targets.as_deref().unwrap_or_default())?,
                None,
                |step| history::append(&root, &targets, &[step]),
            )?;
            inventory(&root, &targets)
        }
        "undo" => history::undo(&root, &targets, input.operation_id.as_deref()),
        _ => Err("Unknown skill action.".into()),
    }
}

fn selected<'a>(targets: &'a [Target], ids: &[String]) -> Result<BTreeSet<&'a str>> {
    ids.iter()
        .map(|id| {
            targets
                .iter()
                .find(|x| x.id == id)
                .map(|x| x.id)
                .ok_or_else(|| "Unknown skill target.".into())
        })
        .collect()
}

fn lock(root: &Path) -> Result<File> {
    fs::create_dir_all(root)?;
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(root.join("skills.lock"))?;
    file.lock()?;
    Ok(file)
}

fn read_json<T: serde::de::DeserializeOwned>(path: &Path) -> Result<Option<T>> {
    match File::open(path) {
        Ok(file) => Ok(Some(serde_json::from_reader(io::BufReader::new(file))?)),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error.into()),
    }
}

fn write_json(root: &Path, name: &str, value: &impl Serialize) -> Result<()> {
    let mut file = tempfile::NamedTempFile::new_in(root)?;
    {
        let mut buffer = io::BufWriter::new(&mut file);
        serde_json::to_writer(&mut buffer, value)?;
        buffer.flush()?;
    }
    file.as_file().sync_all()?;
    file.persist(root.join(name))?;
    Ok(())
}

fn package(root: &Path, slug: &str) -> Result<Option<Entry>> {
    if !valid_slug(slug) {
        return Err("Invalid skill name.".into());
    }
    read_json(&root.join("library").join(slug).join("entry.json"))
}

fn exists(location: &Path) -> bool {
    fs::symlink_metadata(location).is_ok()
}

fn managed(location: &Path, id: &str) -> bool {
    fs::symlink_metadata(location).is_ok_and(|meta| meta.is_dir())
        && fs::read(location.join(MARKER)).is_ok_and(|marker| marker == id.as_bytes())
}

fn publish(
    root: &Path,
    entry: &Entry,
    write_files: impl FnOnce(&Path) -> Result<()>,
) -> Result<()> {
    if let Some(existing) = package(root, &entry.slug)? {
        if existing.id == entry.id && existing.revision == entry.revision {
            return Ok(());
        }
        return Err("A different skill with this name already has a managed copy.".into());
    }
    let library = root.join("library");
    fs::create_dir_all(&library)?;
    let temporary = tempfile::tempdir_in(&library)?;
    let files = temporary.path().join("files");
    fs::create_dir(&files)?;
    write_files(&files)?;
    write_json(temporary.path(), "entry.json", entry)?;
    fs::rename(temporary.path(), library.join(&entry.slug))?;
    Ok(())
}

fn apply(
    root: &Path,
    targets: &[Target],
    entry: &Entry,
    desired: BTreeSet<&str>,
    locked: Option<&[&str]>,
    record: impl FnOnce(Undo) -> Result<()>,
) -> Result<usize> {
    let locations: Vec<_> = targets
        .iter()
        .map(|target| (target, target.location(entry)))
        .collect();
    let before: BTreeSet<_> = locations
        .iter()
        .filter(|(_, location)| managed(&location.destination, &entry.id))
        .map(|(target, _)| target.id)
        .collect();
    if before == desired {
        return Ok(0);
    }
    let changed: Vec<_> = locations
        .into_iter()
        .filter(|(target, _)| before.contains(target.id) != desired.contains(target.id))
        .collect();
    // Migrate a legacy receipt before any files move so its old state is accurate.
    history::migrate(root, targets)?;
    let busy = locked.is_none().then(|| {
        protection::active(
            changed
                .iter()
                .filter(|(tool, _)| !desired.contains(tool.id))
                .map(|(_, loc)| loc.destination.as_path()),
        )
    });
    for (target, location) in &changed {
        let (destination, archive) = (&location.destination, &location.archive);
        if desired.contains(target.id) {
            if target
                .install_roots()
                .any(|folder| exists(&folder.join(&entry.slug)))
                || exists(archive) && !managed(archive, &entry.id)
            {
                return Err(format!("{} already has a skill with this name.", target.name).into());
            }
        } else if busy
            .as_ref()
            .is_some_and(|paths| paths.contains(destination))
            || locked.is_some_and(|ids| ids.contains(&target.id))
            || !protection::can_move(destination)
        {
            return Err(format!(
                "{} is using this skill or its directory is locked.",
                target.name
            )
            .into());
        } else if exists(archive) {
            return Err(format!("A saved copy for {} is already present.", target.name).into());
        } else if !managed(destination, &entry.id) {
            return Err(format!("The {} skill changed outside the app.", target.name).into());
        }
    }
    let mut committed = 0;
    let result: Result<()> = (|| {
        for (target, location) in &changed {
            change(root, location, entry, desired.contains(target.id))?;
            committed += 1;
        }
        record(Undo {
            changes: changed
                .iter()
                .map(|(tool, _)| history::Change {
                    slug: entry.slug.clone(),
                    target: tool.id.into(),
                    installed: desired.contains(tool.id),
                    original: None,
                })
                .collect(),
            slug: entry.slug.clone(),
            targets: before.iter().map(ToString::to_string).collect(),
        })
    })();
    if let Err(error) = result {
        for (target, location) in changed[..committed].iter().rev() {
            change(root, location, entry, before.contains(target.id))?;
        }
        return Err(error);
    }
    Ok(committed)
}

fn change(root: &Path, location: &Location, entry: &Entry, enable: bool) -> Result<()> {
    let (destination, archive) = (&location.destination, &location.archive);
    if enable {
        if exists(destination) {
            return Err("The tool's skill directory is already occupied.".into());
        }
        let folder = destination.parent().unwrap();
        fs::create_dir_all(folder)?;
        if managed(archive, &entry.id) {
            fs::rename(archive, destination)?;
        } else {
            let staging = tempfile::Builder::new()
                .prefix(".atu-skill-")
                .tempdir_in(folder)?;
            copy_package(
                &root.join("library").join(&entry.slug).join("files"),
                staging.path(),
            )?;
            fs::write(staging.path().join(MARKER), &entry.id)?;
            fs::rename(staging.path(), destination)?;
        }
    } else {
        if !managed(destination, &entry.id) || exists(archive) {
            return Err("The skill directory changed outside the app.".into());
        }
        fs::create_dir_all(archive.parent().unwrap())?;
        fs::rename(destination, archive)?;
    }
    Ok(())
}

fn scan_inventory(root: &Path, targets: &[Target]) -> Result<BTreeMap<String, Installed>> {
    let mut rows = BTreeMap::new();
    if let Ok(library) = fs::read_dir(root.join("library")) {
        for dir in library.flatten().take(10_000) {
            if let Some(slug) = dir.file_name().to_str().filter(|name| valid_slug(name))
                && let Some(mut entry) = package(root, slug)?
            {
                if entry.description.is_empty()
                    && let Ok(manifest) = read_manifest(&dir.path().join("files/SKILL.md"))
                {
                    entry.description = front_matter(&manifest, slug).1;
                }
                rows.insert(
                    slug.to_string(),
                    Installed {
                        entry,
                        managed: true,
                        ..Installed::default()
                    },
                );
            }
        }
    }
    for target in targets {
        for skill in local_entries(target) {
            let is_managed = rows
                .get(&skill.slug)
                .is_some_and(|row| managed(&skill.directory, &row.entry.id));
            let row = rows.entry(skill.slug.clone()).or_insert_with(|| Installed {
                entry: skill.entry(),
                source: Some(skill.directory.clone()),
                ..Installed::default()
            });
            let found = if is_managed {
                &mut row.enabled
            } else {
                row.external_paths
                    .entry(target.id)
                    .or_default()
                    .push(skill.directory);
                &mut row.external
            };
            if !found.contains(&target.id) {
                found.push(target.id);
            }
        }
    }
    protection::mark(&mut rows, targets);
    Ok(rows)
}

fn public_targets(targets: &[Target]) -> Vec<Value> {
    targets
        .iter()
        .map(|target| json!({"id": target.id, "name": target.name, "available": target.available}))
        .collect()
}

fn inventory(root: &Path, targets: &[Target]) -> Result<Value> {
    let rows = scan_inventory(root, targets)?;
    let mut result = history::summary(root, targets)?;
    result["installed"] = Value::Array(
        rows.into_values()
            .map(serde_json::to_value)
            .collect::<serde_json::Result<_>>()?,
    );
    result["targets"] = Value::Array(public_targets(targets));
    result["hiddenTargets"] = json!(hidden_targets(root)?);
    Ok(result)
}

fn hidden_targets(root: &Path) -> Result<BTreeSet<String>> {
    Ok(read_json(&root.join("hidden-targets.json"))?.unwrap_or_default())
}

fn restore(
    root: &Path,
    targets: &[Target],
    step: Undo,
    record: impl FnOnce(Undo) -> Result<()>,
) -> Result<usize> {
    let entry = package(root, &step.slug)?.ok_or("This skill has no managed copy.")?;
    apply(
        root,
        targets,
        &entry,
        selected(targets, &step.targets)?,
        None,
        record,
    )
}

fn rollback(root: &Path, targets: &[Target], steps: Vec<Undo>) -> Result<()> {
    for step in steps.into_iter().rev() {
        if let Some(pair) = step.changes.first().filter(|p| p.original.is_some()) {
            originals::reverse(targets, pair)?;
        } else {
            restore(root, targets, step, |_| Ok(()))?;
        }
    }
    Ok(())
}

fn sync_all(root: &Path, targets: &[Target]) -> Result<Value> {
    let _lock = lock(root)?;
    let hidden = hidden_targets(root)?;
    let visible: BTreeSet<_> = targets
        .iter()
        .filter(|target| target.available && !hidden.contains(target.id))
        .map(|target| target.id)
        .collect();
    if visible.is_empty() {
        return Err("Choose at least one tool.".into());
    }
    let rows = scan_inventory(root, targets)?.into_values().collect();
    bulk_apply(root, targets, rows, &visible, true, Vec::new())
}

fn bulk(root: &Path, targets: &[Target], input: &Request) -> Result<Value> {
    let install = input.action == "bulkInstall";
    let tools = selected(targets, input.targets.as_deref().unwrap_or_default())?;
    if tools.is_empty() {
        return Err("Choose at least one tool.".into());
    }
    if input.slugs.len() + input.entries.len() > 10_000
        || input.slugs.iter().any(|s| !valid_slug(s))
    {
        return Err("Invalid skill selection.".into());
    }
    if (input.slugs.is_empty() && input.entries.is_empty())
        || (!install && !input.entries.is_empty())
    {
        return Err("Choose at least one installed or available skill.".into());
    }
    let mut errors = Vec::new();
    let mut slugs: BTreeSet<_> = input.slugs.iter().cloned().collect();
    let mut fetched = Vec::new();
    let client = http();
    for entry in &input.entries {
        let req = Request {
            repository: entry.repository.clone(),
            path: entry.path.clone(),
            revision: entry.revision.clone(),
            slug: entry.slug.clone(),
            ..Request::default()
        };
        let fetch = || -> Result<_> {
            let skill = remote_skill(&client, &req)?;
            let tmp = tempfile::tempdir()?;
            download(&client, &skill, tmp.path())?;
            Ok((skill.entry, tmp))
        };
        match fetch() {
            Ok(ready) => fetched.push(ready),
            Err(e) => errors.push(format!(
                "{} · {e}",
                entry.slug.as_ref().unwrap_or(&entry.repository)
            )),
        }
    }
    let _lock = lock(root)?;
    for (entry, tmp) in fetched {
        match publish(root, &entry, |dest| copy_package(tmp.path(), dest)) {
            Ok(()) => {
                slugs.insert(entry.slug);
            }
            Err(e) => errors.push(format!("{} · {e}", entry.slug)),
        }
    }
    let mut inventory = scan_inventory(root, targets)?;
    let mut rows = Vec::new();
    for slug in slugs {
        if let Some(row) = inventory.remove(&slug) {
            rows.push(row);
        } else {
            errors.push(format!("{slug} · This skill is no longer available."));
        }
    }
    bulk_apply(root, targets, rows, &tools, install, errors)
}

fn bulk_apply(
    root: &Path,
    targets: &[Target],
    rows: Vec<Installed>,
    tools: &BTreeSet<&str>,
    install: bool,
    errors: Vec<String>,
) -> Result<Value> {
    let mut report = SyncReport {
        errors,
        ..SyncReport::default()
    };
    let mut applied = Vec::new();
    for row in rows {
        let mut desired: BTreeSet<_> = row.enabled.iter().copied().collect();
        let before = desired.clone();
        let previous_count = report.installations;
        for target in targets.iter().filter(|t| tools.contains(t.id)) {
            if !install {
                if row.locked.contains(&target.id) {
                    report.errors.push(format!(
                        "{} · {} is in use or protected.",
                        row.entry.name, target.name
                    ));
                } else if let Some(dirs) = row.external_paths.get(target.id) {
                    match originals::remove(target, &dirs[0], &row.entry.slug) {
                        Ok(step) => {
                            applied.push(step);
                            report.installations += 1;
                        }
                        Err(error) => report.errors.push(format!("{} · {error}", row.entry.name)),
                    }
                } else {
                    desired.remove(target.id);
                }
                continue;
            }
            if desired.contains(target.id) || row.external.contains(&target.id) {
                continue;
            }
            if target
                .install_roots()
                .any(|folder| exists(&folder.join(&row.entry.slug)))
            {
                report.errors.push(format!(
                    "{} · {} already has a skill with this name.",
                    row.entry.name, target.name
                ));
            } else {
                desired.insert(target.id);
            }
        }
        if before == desired {
            report.skills += usize::from(previous_count < report.installations);
            continue;
        }
        let result: Result<usize> = (|| {
            if install && let Some(source) = &row.source {
                publish(root, &row.entry, |staging| copy_package(source, staging))?;
            }
            apply(
                root,
                targets,
                &row.entry,
                desired,
                Some(&row.locked),
                |step| {
                    applied.push(step);
                    Ok(())
                },
            )
        })();
        match result {
            Ok(count) => report.installations += count,
            Err(error) => report.errors.push(format!("{} · {error}", row.entry.name)),
        }
        report.skills += usize::from(previous_count < report.installations);
    }
    if !applied.is_empty()
        && let Err(error) = history::append(root, targets, &applied)
    {
        rollback(root, targets, applied)?;
        return Err(error);
    }
    let mut result = inventory(root, targets)?;
    result["syncReport"] = json!(report);
    Ok(result)
}

fn local_source(targets: &[Target], source: &str, slug: Option<&str>) -> Result<LocalSkill> {
    targets
        .iter()
        .find(|x| x.id == source)
        .and_then(|target| {
            slug.filter(|name| valid_slug(name))
                .and_then(|slug| local_entries(target).find(|skill| skill.slug == slug))
        })
        .ok_or_else(|| "The local skill is no longer available.".into())
}

struct LocalSkill {
    target: &'static str,
    slug: String,
    directory: PathBuf,
    manifest: String,
}

impl LocalSkill {
    fn entry(&self) -> Entry {
        let (name, description) = front_matter(&self.manifest, &self.slug);
        Entry {
            id: format!("local/{}/{}", self.target, self.slug),
            slug: self.slug.clone(),
            name,
            description,
            ..Entry::default()
        }
    }
}

fn local_entries(target: &Target) -> impl Iterator<Item = LocalSkill> {
    let id = target.id;
    let mut queue: Vec<_> = target
        .extra_roots
        .iter()
        .rev()
        .map(|path| (path.clone(), 0))
        .collect();
    queue.extend(target.legacy.iter().map(|path| (path.clone(), 0)));
    if target.id == "codex"
        && let Some(legacy) = &target.legacy
    {
        // Codex's built-ins live one level below a hidden namespace. Other
        // hidden folders remain excluded from discovery.
        let system = legacy.join(".system");
        if fs::symlink_metadata(&system).is_ok_and(|m| m.is_dir()) {
            queue.push((system, 1));
        }
    }
    queue.push((target.root.clone(), 0));
    let mut visited = 0;
    std::iter::from_fn(move || {
        while let Some((path, depth)) = queue.pop() {
            visited += 1;
            if visited > 5_000 {
                break;
            }
            if depth > 0
                && let Some(slug) = path
                    .file_name()
                    .and_then(|name| name.to_str())
                    .filter(|name| valid_slug(name))
                && let Ok(manifest) = read_manifest(&path.join("SKILL.md"))
            {
                return Some(LocalSkill {
                    target: id,
                    slug: slug.to_owned(),
                    directory: path,
                    manifest,
                });
            }
            if depth >= 5 {
                continue;
            }
            if let Ok(children) = fs::read_dir(path) {
                queue.extend(
                    children
                        .flatten()
                        .take(1200)
                        .filter(|item| {
                            !item.file_name().to_string_lossy().starts_with('.')
                                && item.file_type().is_ok_and(|meta| {
                                    meta.is_dir()
                                        || (meta.is_symlink()
                                            && item.path().join("SKILL.md").is_file())
                                })
                        })
                        .map(|item| (item.path(), depth + 1)),
                );
            }
        }
        None
    })
}

fn read_manifest(path: &Path) -> Result<String> {
    let metadata = fs::symlink_metadata(path)?;
    if !metadata.is_file() || metadata.len() > MANIFEST_LIMIT as u64 {
        return Err("The skill manifest is missing or too large.".into());
    }
    let mut manifest = String::with_capacity(metadata.len() as usize + 1);
    let mut file = File::open(path)?.take(MANIFEST_LIMIT as u64 + 1);
    file.read_to_string(&mut manifest)?;
    if file.limit() == 0 {
        return Err("The skill manifest is missing or too large.".into());
    }
    Ok(manifest)
}

fn front_matter(manifest: &str, slug: &str) -> (String, String) {
    let mut lines = manifest.lines();
    let mut name = slug.to_owned();
    let mut description = String::new();
    if lines.next().is_some_and(|line| line.trim() == "---") {
        let mut header = lines
            .take(100)
            .take_while(|line| line.trim() != "---")
            .peekable();
        while let Some(line) = header.next() {
            if let Some(value) = line.strip_prefix("name:").and_then(text_field) {
                name = value;
            }
            if let Some(value) = line.strip_prefix("description:") {
                let marker = value.split_ascii_whitespace().next().unwrap_or_default();
                if matches!(marker.as_bytes(), [b'>' | b'|', ..])
                    && marker.as_bytes()[1..]
                        .iter()
                        .all(|byte| matches!(byte, b'+' | b'-' | b'1'..=b'9'))
                {
                    description = std::iter::from_fn(|| {
                        header.next_if(|line| line.starts_with(' ') || line.trim().is_empty())
                    })
                    .map(str::trim)
                    .filter(|line| !line.is_empty())
                    .flat_map(|line| line.chars().chain(std::iter::once(' ')))
                    .filter(|ch| !ch.is_control())
                    .take(400)
                    .collect::<String>();
                    description.truncate(description.trim_end().len());
                } else if let Some(value) = text_field(value) {
                    description = value;
                }
            }
        }
    }
    (name, description)
}

fn text_field(value: &str) -> Option<String> {
    let value = value.trim().trim_matches(['"', '\'']);
    (!value.is_empty() && !matches!(value, "|" | ">" | "|-" | ">-")).then(|| {
        value
            .chars()
            .filter(|x| !x.is_control())
            .take(400)
            .collect()
    })
}

fn valid_slug(s: &str) -> bool {
    (1..=100).contains(&s.len())
        && s.starts_with(|c: char| c.is_ascii_alphanumeric())
        && s.bytes()
            .all(|x| x.is_ascii_alphanumeric() || matches!(x, b'-' | b'_'))
        && valid_part(s)
}

fn valid_part(s: &str) -> bool {
    let stem = s.split('.').next().unwrap_or_default().to_ascii_lowercase();
    !s.is_empty()
        && !s.ends_with(['.', ' '])
        && !s.eq_ignore_ascii_case(".git")
        && !s.eq_ignore_ascii_case(MARKER)
        && !matches!(
            stem.as_str(),
            "con" | "aux" | "prn" | "nul" | "conin$" | "conout$"
        )
        && !(stem.len() == 4
            && (stem.starts_with("com") || stem.starts_with("lpt"))
            && stem.as_bytes()[3].is_ascii_digit())
        && !s
            .chars()
            .any(|c| c.is_control() || r#"\/:*?"<>|"#.contains(c))
}

fn valid_path(path: &str) -> bool {
    path.len() <= 800 && path.split('/').all(valid_part)
}

fn copy_package(source: &Path, destination: &Path) -> Result<()> {
    let mut visits = 0;
    let mut bytes = 0;
    let mut pending = vec![(source.to_path_buf(), destination.to_path_buf(), 0)];
    while let Some((from, to, depth)) = pending.pop() {
        if depth > 16 {
            return Err("The skill package contains too many nested folders.".into());
        }
        for child in fs::read_dir(from)? {
            let child = child?;
            let name = child.file_name();
            let name = name.to_str().ok_or("Invalid skill filename.")?;
            if name == MARKER || name == ".DS_Store" || name.eq_ignore_ascii_case(".git") {
                continue;
            }
            if !valid_part(name) {
                return Err("Invalid path in the skill package.".into());
            }
            visits += 1;
            let metadata = fs::symlink_metadata(child.path())?;
            bytes += metadata.len().min(PACKAGE_LIMIT as u64 + 1);
            if visits > FILE_LIMIT || bytes > PACKAGE_LIMIT as u64 {
                return Err("The skill package is too large.".into());
            }
            let path = to.join(name);
            if metadata.is_dir() {
                fs::create_dir(&path)?;
                pending.push((child.path(), path, depth + 1));
            } else if metadata.is_file() {
                fs::copy(child.path(), path)?;
            } else {
                return Err("The skill package contains a symbolic link or special file.".into());
            }
        }
    }
    read_manifest(&destination.join("SKILL.md"))?;
    Ok(())
}

fn http() -> Agent {
    Agent::config_builder()
        .timeout_global(Some(Duration::from_secs(10)))
        .max_redirects(0)
        .build()
        .into()
}

fn response(client: &Agent, url: Url, limit: usize) -> Result<io::Take<impl Read>> {
    let body = client
        .get(url.as_str())
        .header("User-Agent", "All-Token-Usage-Skills")
        .call()?
        .into_body()
        .into_reader();
    Ok(body.take(limit as u64 + 1))
}

fn download_size(remaining: u64) -> Result<()> {
    if remaining == 0 {
        return Err("The skill download is too large.".into());
    }
    Ok(())
}

fn fetch_json<T: serde::de::DeserializeOwned>(client: &Agent, url: Url, limit: usize) -> Result<T> {
    let mut body = response(client, url, limit)?;
    let result = serde_json::from_reader(io::BufReader::new(&mut body));
    download_size(body.limit())?;
    Ok(result?)
}

fn github_key(repository: &str) -> Result<String> {
    let parts: Vec<_> = repository.trim_end_matches(".git").split('/').collect();
    if parts.len() != 2
        || !parts.iter().all(|p| {
            valid_part(p)
                && p.len() <= 100
                && p.bytes()
                    .all(|x| x.is_ascii_alphanumeric() || matches!(x, b'.' | b'_' | b'-'))
        })
    {
        return Err("Enter a public GitHub repository as owner/repository or a GitHub URL.".into());
    }
    Ok(parts.join("/"))
}

struct Source {
    repo: String,
    revision: String,
    path: Option<String>,
    slug: Option<String>,
}

impl Source {
    fn parse(input: &Request) -> Result<Self> {
        let repository = input.repository.trim();
        let mut revision = input.revision.clone();
        let mut path = input.path.clone();
        let mut slug = input.slug.clone();
        let repo = if repository.contains("://") {
            let url = Url::parse(repository)?;
            if url.scheme() != "https"
                || url.port().is_some()
                || !url.username().is_empty()
                || url.password().is_some()
            {
                return Err("Enter a public HTTPS GitHub or skills.sh link.".into());
            }
            let parts: Vec<_> = url
                .path_segments()
                .into_iter()
                .flatten()
                .filter(|s| !s.is_empty())
                .collect();
            if parts.len() < 2 {
                return Err("This link is missing a repository name.".into());
            }
            match url.host_str() {
                Some("github.com") if parts.len() == 2 => (),
                Some("github.com") if parts.len() >= 4 && matches!(parts[2], "tree" | "blob") => {
                    revision = Some(parts[3].to_owned());
                    path = Some(parts[4..].join("/"));
                }
                Some("skills.sh" | "www.skills.sh") if parts.len() == 3 => {
                    slug = Some(parts[2].to_owned())
                }
                _ => return Err(
                    "Enter a GitHub repository, a GitHub skill folder, or a skills.sh skill link."
                        .into(),
                ),
            }
            github_key(&parts[..2].join("/"))?
        } else {
            github_key(repository)?
        };
        let revision = revision.unwrap_or_else(|| "HEAD".into());
        if !valid_path(&revision)
            || revision.len() > 150
            || !revision
                .bytes()
                .all(|x| x.is_ascii_alphanumeric() || matches!(x, b'-' | b'_' | b'.' | b'/'))
        {
            return Err("Invalid GitHub branch or revision.".into());
        }
        path = path.map(|mut path| {
            if path == "SKILL.md" {
                path.clear();
            } else if path.ends_with("/SKILL.md") {
                path.truncate(path.len() - "/SKILL.md".len());
            }
            path
        });
        if path
            .as_ref()
            .is_some_and(|path| !path.is_empty() && !valid_path(path))
            || slug.as_ref().is_some_and(|slug| !valid_slug(slug))
        {
            return Err("Invalid skill path or name.".into());
        }
        Ok(Self {
            repo,
            revision,
            path,
            slug,
        })
    }
}

#[derive(Deserialize)]
struct Commit {
    sha: String,
    commit: CommitInfo,
}
#[derive(Deserialize)]
struct CommitInfo {
    tree: TreeRef,
}
#[derive(Deserialize)]
struct TreeRef {
    sha: String,
}
#[derive(Deserialize)]
struct Tree {
    tree: Vec<FileEntry>,
    truncated: bool,
}
#[derive(Deserialize)]
struct FileEntry {
    path: String,
    mode: String,
    size: Option<usize>,
}

fn api_base(repo: &str) -> Result<Url> {
    Ok(Url::parse(&format!(
        "https://api.github.com/repos/{repo}/"
    ))?)
}

fn tree(client: &Agent, source: &Source) -> Result<(String, Vec<FileEntry>)> {
    let api = api_base(&source.repo)?;
    let mut commit_url = api.join("commits/")?;
    commit_url
        .path_segments_mut()
        .unwrap()
        .pop_if_empty()
        .push(&source.revision);
    let commit: Commit = fetch_json(client, commit_url, 6 * MEGABYTE)?;
    if [&commit.sha, &commit.commit.tree.sha]
        .into_iter()
        .any(|sha| sha.len() != 40 || !sha.bytes().all(|byte| byte.is_ascii_hexdigit()))
    {
        return Err("GitHub did not return a valid revision.".into());
    }
    let tree_url = api.join(&format!("git/trees/{}?recursive=1", commit.commit.tree.sha))?;
    let tree: Tree = fetch_json(client, tree_url, 16 * MEGABYTE)?;
    if tree.truncated {
        return Err("GitHub could not return the full tree for this repository.".into());
    }
    Ok((commit.sha, tree.tree))
}

fn raw(repo: &str, revision: &str, path: &str) -> Result<Url> {
    if !valid_path(path) {
        return Err("Invalid file location in skill package.".into());
    }
    let mut url = Url::parse(&format!(
        "https://raw.githubusercontent.com/{repo}/{revision}/"
    ))?;
    url.path_segments_mut()
        .unwrap()
        .pop_if_empty()
        .extend(path.split('/'));
    Ok(url)
}

fn candidates<'a>(
    files: &'a [FileEntry],
    source: &Source,
) -> impl Iterator<Item = (&'a FileEntry, &'a str)> {
    files.iter().filter_map(move |file| {
        if file.mode != "100644" && file.mode != "100755" {
            return None;
        }
        let folder = if file.path == "SKILL.md" {
            ""
        } else {
            file.path.strip_suffix("/SKILL.md")?
        };
        if !folder.is_empty() && !valid_path(folder) {
            return None;
        }
        if source.path.as_ref().is_some_and(|path| path != folder) {
            return None;
        }
        Some((file, folder))
    })
}

fn candidate_entry(source: &Source, folder: &str, revision: &str) -> Option<Entry> {
    let slug = if folder.is_empty() {
        source.repo.rsplit('/').next()?
    } else {
        folder.rsplit('/').next()?
    };
    if !valid_slug(slug) {
        return None;
    }
    let mut url = Url::parse(&format!(
        "https://github.com/{}/tree/{revision}",
        source.repo
    ))
    .ok()?;
    if !folder.is_empty() {
        url.path_segments_mut().ok()?.extend(folder.split('/'));
    }
    Some(Entry {
        id: format!("{}/{folder}", source.repo),
        slug: slug.to_owned(),
        name: slug.to_owned(),
        description: String::new(),
        repository: Some(source.repo.clone()),
        path: Some(folder.to_owned()),
        revision: Some(revision.to_owned()),
        url: Some(url.to_string()),
        installs: None,
    })
}

struct RemoteSkill {
    entry: Entry,
    manifest: String,
    files: Vec<FileEntry>,
}

fn remote_skill(client: &Agent, input: &Request) -> Result<RemoteSkill> {
    let source = Source::parse(input)?;
    let (revision, files) = tree(client, &source)?;
    select_remote_skill(client, &source, &revision, files)
}

fn select_remote_skill(
    client: &Agent,
    source: &Source,
    revision: &str,
    files: Vec<FileEntry>,
) -> Result<RemoteSkill> {
    let ambiguous_folder = source.path.is_none() && source.slug.is_some();
    let exact = |folder: &str| folder.rsplit('/').next() == source.slug.as_deref();
    let prefer_exact = ambiguous_folder && candidates(&files, source).any(|(_, path)| exact(path));
    let limit = if ambiguous_folder && !prefer_exact {
        12
    } else {
        usize::MAX
    };
    let mut matching = None;
    for (file, folder) in candidates(&files, source)
        .filter(|(_, folder)| !prefer_exact || exact(folder))
        .take(limit)
    {
        let Some(mut entry) = candidate_entry(source, folder, revision) else {
            continue;
        };
        let mut body = response(
            client,
            raw(&source.repo, revision, &file.path)?,
            MANIFEST_LIMIT,
        )?;
        let mut manifest = String::new();
        body.read_to_string(&mut manifest)?;
        download_size(body.limit())?;
        let (name, description) = front_matter(&manifest, &entry.slug);
        if source.path.is_none()
            && source
                .slug
                .as_ref()
                .is_some_and(|slug| slug != &entry.slug && !slug.eq_ignore_ascii_case(&name))
        {
            continue;
        }
        entry.name = name;
        entry.description = description;
        if matching.replace((entry, manifest)).is_some() {
            return Err(
                "Several skills match. Browse the repository and choose a specific folder.".into(),
            );
        }
    }
    let (entry, manifest) =
        matching.ok_or("This repository does not contain the selected skill.")?;
    Ok(RemoteSkill {
        entry,
        manifest,
        files,
    })
}

fn download(client: &Agent, skill: &RemoteSkill, output: &Path) -> Result<()> {
    let folder = skill.entry.path.as_deref().unwrap_or_default();
    let repository = skill.entry.repository.as_deref().unwrap_or_default();
    let revision = skill.entry.revision.as_deref().unwrap_or_default();
    let prefix = format!("{folder}/");
    let mut files = Vec::new();
    let mut names = HashSet::new();
    let mut bytes = 0usize;
    for file in &skill.files {
        let relative = if folder.is_empty() {
            &file.path
        } else if let Some(value) = file.path.strip_prefix(&prefix) {
            value
        } else {
            continue;
        };
        if relative
            .split('/')
            .any(|name| matches!(name, ".github" | ".DS_Store"))
            || file.mode == "040000"
        {
            continue;
        }
        if !valid_path(relative)
            || !names.insert(relative.to_lowercase())
            || !matches!(file.mode.as_str(), "100644" | "100755")
        {
            return Err("The skill package contains an unsafe or duplicate file path.".into());
        }
        bytes = bytes.saturating_add(file.size.unwrap_or(PACKAGE_LIMIT + 1));
        files.push((file, relative));
    }
    if files.len() > FILE_LIMIT || bytes > PACKAGE_LIMIT {
        return Err("The skill package is too large.".into());
    }
    let start = std::time::Instant::now();
    for (file, relative) in files {
        if start.elapsed() >= Duration::from_secs(70) {
            return Err("The skill download took too long.".into());
        }
        let path = output.join(relative);
        fs::create_dir_all(path.parent().unwrap())?;
        if relative == "SKILL.md" {
            fs::write(&path, &skill.manifest)?;
        } else {
            let mut body = response(
                client,
                raw(repository, revision, &file.path)?,
                file.size.unwrap_or_default(),
            )?;
            io::copy(&mut body, &mut File::create(&path)?)?;
            download_size(body.limit())?;
        }
        #[cfg(unix)]
        if file.mode == "100755" {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&path, fs::Permissions::from_mode(0o755))?;
        }
    }
    Ok(())
}

fn discover(root: &Path, input: &Request) -> Result<Vec<Entry>> {
    let query = input.query.trim();
    if query.contains('/') {
        let source = Source::parse(&Request {
            repository: query.to_owned(),
            ..Request::default()
        })?;
        let client = http();
        let (revision, files) = tree(&client, &source)?;
        let rows = candidates(&files, &source)
            .filter_map(|(_, folder)| candidate_entry(&source, folder, &revision))
            .filter(|entry| source.slug.as_ref().is_none_or(|slug| &entry.slug == slug))
            .collect::<Vec<_>>();
        if rows.is_empty() && source.slug.is_some() {
            return Ok(vec![
                select_remote_skill(&client, &source, &revision, files)?.entry,
            ]);
        }
        return Ok(rows);
    }
    if !query.is_empty() {
        return search(query);
    }
    let cache = root.join("public-catalog.json");
    let recent = fs::metadata(&cache)
        .and_then(|item| item.modified())
        .ok()
        .and_then(|stamp| stamp.elapsed().ok())
        .is_some_and(|age| age < Duration::from_secs(12 * 3600));
    if !input.refresh
        && recent
        && let Ok(Some(rows)) = read_json(&cache)
    {
        return Ok(rows);
    }
    let mut rows = Vec::new();
    let mut seen = HashSet::new();
    std::thread::scope(|scope| {
        let tasks: Vec<_> = ["skills", "code", "design", "test"]
            .into_iter()
            .map(|term| scope.spawn(move || search(term).ok()))
            .collect();
        for task in tasks {
            if let Ok(Some(entries)) = task.join() {
                rows.extend(
                    entries
                        .into_iter()
                        .filter(|entry| seen.insert(entry.id.clone())),
                );
            }
        }
    });
    if rows.is_empty() {
        if let Ok(Some(rows)) = read_json(&cache) {
            return Ok(rows);
        }
        return Err(
            "The public skills catalog is unavailable. Try again or search a GitHub repository."
                .into(),
        );
    }
    rows.sort_by(|a, b| b.installs.cmp(&a.installs).then(a.id.cmp(&b.id)));
    if fs::create_dir_all(root).is_ok() {
        let _ = write_json(root, "public-catalog.json", &rows);
    }
    Ok(rows)
}

fn search(term: &str) -> Result<Vec<Entry>> {
    #[derive(Deserialize)]
    struct Search {
        skills: Vec<Hit>,
    }
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Hit {
        source: String,
        skill_id: String,
        name: String,
        installs: Option<u64>,
    }
    if term.len() > 160 {
        return Err("Enter a shorter search.".into());
    }
    let mut url = Url::parse("https://skills.sh/api/search")?;
    url.query_pairs_mut()
        .append_pair("q", term)
        .append_pair("limit", "128");
    let hits: Search = fetch_json(&http(), url, MEGABYTE)?;
    Ok(hits
        .skills
        .into_iter()
        .filter_map(|hit| {
            let repo = github_key(&hit.source).ok()?;
            let slug = hit.skill_id;
            if !valid_slug(&slug) {
                return None;
            }
            let id = format!("{repo}/{slug}");
            Some(Entry {
                url: Some(format!("https://skills.sh/{id}")),
                id,
                slug,
                name: hit.name,
                description: String::new(),
                repository: Some(repo),
                path: None,
                revision: None,
                installs: hit.installs,
            })
        })
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn multiline_skill_descriptions_stop_at_the_end_of_the_field() {
        let manifest = "---\nname: example\ndescription: >-\n  First line\n  second line.\nmetadata: test\n---\nBody";
        assert_eq!(
            front_matter(manifest, "fallback"),
            ("example".into(), "First line second line.".into())
        );
        let literal = "---\ndescription: |2+\n  Example text\n\n  Another line.\n---\nBody";
        assert_eq!(
            front_matter(literal, "fallback"),
            ("fallback".into(), "Example text Another line.".into())
        );
    }

    #[test]
    fn syncing_and_undo_preserve_existing_skills_and_local_edits() -> Result<()> {
        let home = tempfile::tempdir()?;
        let root = home.path().join("manager");
        let targets = [
            Target {
                id: "codex",
                name: "Codex",
                root: home.path().join(".agents/skills"),
                legacy: Some(home.path().join(".codex/skills")),
                available: true,
                extra_roots: Vec::new(),
            },
            Target {
                id: "claude",
                name: "Claude Code",
                root: home.path().join("claude/skills"),
                legacy: None,
                available: true,
                extra_roots: Vec::new(),
            },
        ];
        fs::create_dir_all(&root)?;
        let mut entry = candidate_entry(
            &Source {
                repo: "example/repository".to_owned(),
                path: None,
                revision: "HEAD".to_owned(),
                slug: None,
            },
            "skills/task",
            "0123456789",
        )
        .unwrap();
        entry.name = "Task".into();
        publish(&root, &entry, |location| {
            fs::write(
                location.join("SKILL.md"),
                "---\nname: task\ndescription: Sample\n---\n",
            )?;
            fs::write(location.join("reference.md"), "Some reference data")?;
            Ok(())
        })?;
        let codex = targets[0].root.join("task");
        let claude = targets[1].root.join("task");
        fs::create_dir_all(&claude)?;
        fs::write(claude.join("SKILL.md"), "Existing user skill")?;
        assert!(
            apply(
                &root,
                &targets,
                &entry,
                BTreeSet::from(["codex", "claude"]),
                None,
                |step| history::append(&root, &targets, &[step])
            )
            .is_err()
        );
        assert!(!codex.exists());
        assert_eq!(
            fs::read_to_string(claude.join("SKILL.md"))?,
            "Existing user skill"
        );
        apply(
            &root,
            &targets,
            &entry,
            BTreeSet::from(["codex"]),
            None,
            |step| history::append(&root, &targets, &[step]),
        )?;
        assert!(managed(&codex, &entry.id));
        let legacy = targets[0].legacy.as_ref().unwrap().join("task");
        fs::create_dir_all(legacy.parent().unwrap())?;
        fs::rename(&codex, &legacy)?;
        fs::write(legacy.join("reference.md"), "User edit")?;
        apply(&root, &targets, &entry, BTreeSet::new(), None, |step| {
            history::append(&root, &targets, &[step])
        })?;
        assert!(!legacy.exists());
        assert_eq!(history::undo(&root, &targets, None)?["canUndo"], true);
        assert_eq!(
            fs::read_to_string(legacy.join("reference.md"))?,
            "User edit"
        );
        Ok(())
    }

    #[test]
    fn bulk_sync_respects_hidden_targets_and_undoes_one_batch() -> Result<()> {
        let home = tempfile::tempdir()?;
        let root = home.path().join("manager");
        fs::create_dir(&root)?;
        let targets = [
            Target {
                id: "claude",
                name: "Claude Code",
                root: home.path().join("claude/skills"),
                legacy: None,
                available: true,
                extra_roots: Vec::new(),
            },
            Target {
                id: "codex",
                name: "Codex",
                root: home.path().join(".agents/skills"),
                legacy: Some(home.path().join(".codex/skills")),
                available: true,
                extra_roots: Vec::new(),
            },
            Target {
                id: "gemini",
                name: "Gemini CLI",
                root: home.path().join("gemini/skills"),
                legacy: None,
                available: true,
                extra_roots: Vec::new(),
            },
            Target {
                id: "hermes",
                name: "Hermes Agent",
                root: home.path().join("hermes/skills"),
                legacy: None,
                available: false,
                extra_roots: Vec::new(),
            },
        ];
        // The name of the source folder is also the package name.
        for slug in ["first", "second"] {
            let source = targets[0].root.join(slug);
            fs::create_dir_all(&source)?;
            fs::write(
                source.join("SKILL.md"),
                format!("---\nname: {slug}\ndescription: Example\n---\n"),
            )?;
        }
        write_json(&root, "hidden-targets.json", &["gemini"])?;
        let result = sync_all(&root, &targets)?;
        assert_eq!(result["hiddenTargets"], json!(["gemini"]));
        assert_eq!(result["targets"][3]["available"], false);
        assert_eq!(
            result["syncReport"],
            json!({"skills": 2, "installations": 2, "errors": []})
        );
        assert!(!targets[2].root.exists());
        assert!(!targets[3].root.exists());
        for slug in ["first", "second"] {
            let path = targets[1].root.join(slug);
            assert!(path.join(MARKER).exists());
            assert_eq!(
                fs::read_to_string(path.join("SKILL.md"))?,
                fs::read_to_string(targets[0].root.join(slug).join("SKILL.md"))?
            );
        }
        assert_eq!(sync_all(&root, &targets)?["syncReport"]["installations"], 0);
        assert_eq!(history::undo(&root, &targets, None)?["canUndo"], false);
        for slug in ["first", "second"] {
            assert!(!targets[1].root.join(slug).exists());
            assert!(targets[0].root.join(slug).join("SKILL.md").exists());
        }
        Ok(())
    }

    #[cfg(unix)]
    fn isolated_targets(home: &Path) -> [Target; 2] {
        [
            Target {
                id: "claude",
                name: "Claude",
                root: home.join(".claude/skills"),
                legacy: None,
                available: true,
                extra_roots: vec![],
            },
            Target {
                id: "codex",
                name: "Codex",
                root: home.join(".agents/skills"),
                legacy: Some(home.join(".codex/skills")),
                available: true,
                extra_roots: vec![],
            },
        ]
    }

    #[cfg(unix)]
    #[test]
    fn codex_discovers_symlinked_user_skills() -> Result<()> {
        let home = tempfile::tempdir()?;
        let external = home.path().join("shared");
        fs::create_dir(&external)?;
        fs::write(
            external.join("SKILL.md"),
            "---\nname: Example\ndescription: Local skill\n---\n",
        )?;
        let targets = isolated_targets(home.path());
        let codex = targets.iter().find(|target| target.id == "codex").unwrap();
        fs::create_dir_all(&codex.root)?;
        std::os::unix::fs::symlink(external, codex.root.join("linked"))?;
        let builtin = codex.legacy.as_ref().unwrap().join(".system/builtin");

        fs::create_dir_all(&builtin)?;
        fs::write(builtin.join("SKILL.md"), "Built in")?;
        let state = home.path().join("state");
        fs::create_dir(&state)?;
        assert_eq!(
            scan_inventory(&state, &targets)?["builtin"].locked,
            ["codex"]
        );
        let entry = local_source(&targets, "codex", Some("linked"))?.entry();
        assert_eq!(entry.name, "Example");
        Ok(())
    }

    #[test]
    fn selected_skills_targets_history_and_rollback_are_independent() -> Result<()> {
        let home = tempfile::tempdir()?;
        let root = home.path().join("manager");
        let tools: Vec<_> = [
            ("claude", "Claude"),
            ("codex", "Codex"),
            ("gemini", "Gemini"),
        ]
        .into_iter()
        .map(|(id, name)| Target {
            id,
            name,
            root: home.path().join(id).join("skills"),
            legacy: None,
            available: true,
            extra_roots: vec![],
        })
        .collect();
        for slug in ["one", "two", "untouched"] {
            let dir = tools[0].root.join(slug);
            fs::create_dir_all(&dir)?;
            fs::write(dir.join("SKILL.md"), format!("---\nname: {slug}\n---\n"))?;
        }
        let request = |action: &str, names: &[&str], ids: &[&str]| Request {
            action: action.into(),
            slugs: names.iter().map(|s| s.to_string()).collect(),
            targets: Some(ids.iter().map(|s| s.to_string()).collect()),
            ..Request::default()
        };
        let first = bulk(
            &root,
            &tools,
            &request("bulkInstall", &["one", "two"], &["codex"]),
        )?;
        assert_eq!(first["retentionHours"], 24);
        assert_eq!(first["syncReport"]["installations"], 2);
        assert!(!tools[1].root.join("untouched").exists());
        assert!(!tools[2].root.exists());
        let id = first["history"][0]["id"].as_str().unwrap();
        bulk(
            &root,
            &tools,
            &request("bulkInstall", &["one"], &["gemini"]),
        )?;
        let undone = history::undo(&root, &tools, Some(id))?;
        assert!(tools[2].root.join("one/SKILL.md").is_file());
        assert!(!tools[1].root.join("one").exists() && !tools[1].root.join("two").exists());
        assert_eq!(undone["history"][0]["kind"], "rollback");
        assert!(history::undo(&root, &tools, Some(id)).is_err());
        let remove = bulk(
            &root,
            &tools,
            &request("bulkUninstall", &["one"], &["gemini", "claude"]),
        )?;
        assert_eq!(remove["syncReport"]["installations"], 2);
        assert_eq!(remove["syncReport"]["errors"], json!([]));
        assert_eq!(remove["history"][0]["kind"], "uninstall");
        assert!(!tools[0].root.join("one/SKILL.md").exists());
        assert!(!tools[2].root.join("one").exists());
        history::undo(&root, &tools, None)?;
        assert!(tools[2].root.join("one/SKILL.md").exists());
        Ok(())
    }

    #[test]
    fn standalone_user_skill_is_restored_verbatim_without_replacing_a_conflict() -> Result<()> {
        let home = tempfile::tempdir()?;
        let state = home.path().join("manager");
        let tool = Target {
            id: "claude",
            name: "Claude",
            root: home.path().join(".claude/skills"),
            legacy: None,
            available: true,
            extra_roots: vec![],
        };
        let dir = tool.root.join("demo");
        fs::create_dir_all(dir.join("notes"))?;
        fs::write(dir.join("SKILL.md"), "user-authored instructions")?;
        fs::write(dir.join("notes/edits"), [0, 255, 42])?;
        fs::write(dir.join(".hidden"), "custom setting")?;
        let tools = [tool];
        let req = Request {
            action: "bulkUninstall".into(),
            slugs: vec!["demo".into()],
            targets: Some(vec!["claude".into()]),
            ..Request::default()
        };
        let removed = bulk(&state, &tools, &req)?;
        assert_eq!(removed["syncReport"]["installations"], 1);
        assert!(!dir.exists());
        let op = removed["history"][0]["id"].as_str().unwrap();
        fs::create_dir(&dir)?;
        fs::write(dir.join("SKILL.md"), "replacement")?;
        assert!(history::undo(&state, &tools, Some(op)).is_err());
        assert_eq!(fs::read_to_string(dir.join("SKILL.md"))?, "replacement");
        fs::remove_file(dir.join("SKILL.md"))?;
        fs::remove_dir(&dir)?;
        let restored = history::undo(&state, &tools, Some(op))?;
        assert_eq!(restored["installed"][0]["external"], json!(["claude"]));
        assert_eq!(restored["installed"][0]["locked"], json!([]));
        assert_eq!(
            fs::read_to_string(dir.join("SKILL.md"))?,
            "user-authored instructions"
        );
        assert_eq!(fs::read(dir.join("notes/edits"))?, [0, 255, 42]);
        assert_eq!(fs::read_to_string(dir.join(".hidden"))?, "custom setting");
        assert!(!dir.join(MARKER).exists());
        Ok(())
    }

    #[cfg(unix)]
    #[test]
    fn shared_linked_in_use_and_third_party_installations_remain_protected() -> Result<()> {
        let home = tempfile::tempdir()?;
        let state = home.path().join("manager");
        fs::create_dir(&state)?;
        let tools = isolated_targets(home.path());
        let claude = tools.iter().find(|t| t.id == "claude").unwrap();
        let codex = tools.iter().find(|t| t.id == "codex").unwrap();
        for slug in ["linked", "plugin", "busy"] {
            let dir = claude.root.join(slug);
            fs::create_dir_all(&dir)?;
            fs::write(dir.join("SKILL.md"), slug)?;
        }
        fs::create_dir(claude.root.join("plugin/.git"))?;
        fs::create_dir_all(&codex.root)?;
        std::os::unix::fs::symlink(claude.root.join("linked"), codex.root.join("alias"))?;
        let _held = File::open(claude.root.join("busy/SKILL.md"))?;
        let removed = bulk(
            &state,
            &tools,
            &Request {
                action: "bulkUninstall".into(),
                slugs: vec![
                    "linked".into(),
                    "plugin".into(),
                    "busy".into(),
                    "alias".into(),
                ],
                targets: Some(vec!["claude".into(), "codex".into()]),
                ..Request::default()
            },
        )?;
        assert_eq!(removed["syncReport"]["installations"], 0);
        assert_eq!(removed["syncReport"]["errors"].as_array().unwrap().len(), 4);
        assert!(claude.root.join("linked/SKILL.md").is_file());
        assert!(codex.root.join("alias").is_symlink());
        Ok(())
    }

    #[test]
    fn history_retention_prunes_expired_operations_from_disk() -> Result<()> {
        let root = tempfile::tempdir()?;
        let old = chrono::Utc::now() - chrono::TimeDelta::hours(30);
        write_json(
            root.path(),
            "operations.json",
            &json!({"retentionHours":168,"history":[{
            "id":"previous","timestamp":old,"kind":"install","changes":[{"slug":"test","target":"codex","installed":true}],"canUndo":true}]}),
        )?;
        assert_eq!(
            history::summary(root.path(), &[])?["history"]
                .as_array()
                .unwrap()
                .len(),
            1
        );
        history::retention(root.path(), &[], 720)?;
        assert_eq!(history::summary(root.path(), &[])?["retentionHours"], 720);
        assert!(history::retention(root.path(), &[], 23).is_err());
        history::retention(root.path(), &[], 24)?;
        assert_eq!(
            read_json::<Value>(&root.path().join("operations.json"))?.unwrap()["history"],
            json!([])
        );
        assert!(history::undo(root.path(), &[], Some("previous")).is_err());
        Ok(())
    }

    #[cfg(unix)]
    #[test]
    fn open_skill_is_protected_until_its_files_close() -> Result<()> {
        let home = tempfile::tempdir()?;
        let root = home.path().join("manager");
        let tools: Vec<_> = [("claude", "Claude"), ("codex", "Codex")]
            .into_iter()
            .map(|(id, name)| Target {
                id,
                name,
                root: home.path().join(id).join("skills"),
                legacy: None,
                available: true,
                extra_roots: vec![],
            })
            .collect();
        let external = tools[0].root.join("busy");
        fs::create_dir_all(&external)?;
        fs::write(external.join("SKILL.md"), "busy")?;
        sync_all(&root, &tools)?;
        let held = File::open(tools[1].root.join("busy/SKILL.md"))?;
        let req = Request {
            action: "bulkUninstall".into(),
            slugs: vec!["busy".into()],
            targets: Some(vec!["codex".into()]),
            ..Request::default()
        };
        let pending = bulk(&root, &tools, &req)?;
        assert_eq!(pending["syncReport"]["installations"], 0);
        assert!(
            pending["installed"][0]["locked"]
                .as_array()
                .unwrap()
                .contains(&json!("codex"))
        );
        drop(held);
        assert_eq!(bulk(&root, &tools, &req)?["syncReport"]["installations"], 1);
        Ok(())
    }

    #[test]
    fn installers_accept_github_skill_folders_and_reject_unsuitable_paths() -> Result<()> {
        let source = Source::parse(&Request {
            repository: "https://github.com/example/repo/blob/main/skills/demo/SKILL.md".into(),
            ..Request::default()
        })?;
        assert_eq!(source.path.as_deref(), Some("skills/demo"));
        assert_eq!(source.revision, "main");
        for source in [
            "https://example.org/user/demo",
            "https://github.com@others.invalid/demo/test",
        ] {
            assert!(
                Source::parse(&Request {
                    repository: source.into(),
                    ..Request::default()
                })
                .is_err()
            );
        }
        for path in [
            "a/../b",
            ".git/hooks",
            "con.txt",
            "normal/another\\file",
            "nested/../name",
        ] {
            assert!(!valid_path(path));
        }
        Ok(())
    }
}
