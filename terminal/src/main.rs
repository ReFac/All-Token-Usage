mod backend;
mod claude;
mod codex;
mod desktop_rpc;
mod extended;
mod kimi;
mod lmstudio;
mod merge;
mod pricing;
mod providers;
mod report;
mod skills;
mod source_database;
mod speed;
mod state;
mod store;
mod transcript;

use backend::Backend;
use chrono::{DateTime, Days, Duration, Local, NaiveDate, TimeZone, Utc};
use pricing::{Catalog, Prices};
use report::{Families, Priced};
use serde::{Serialize, Serializer, ser::SerializeSeq};
use serde_json::Value;
use std::collections::HashMap;
use std::ffi::OsString;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use store::{Observations, Record, Records, Settings, Stamp};

#[cfg(all(target_os = "macos", not(target_arch = "aarch64")))]
compile_error!("The macOS Terminal edition requires Apple Silicon.");

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

fn main() -> std::process::ExitCode {
    match run() {
        Ok(code) => std::process::ExitCode::from(u8::try_from(code).unwrap_or(1)),
        Err(error) => {
            let broken_pipe = error
                .downcast_ref::<io::Error>()
                .is_some_and(|error| error.kind() == io::ErrorKind::BrokenPipe);
            if !broken_pipe {
                eprintln!("Error · {}", report::safe(&error.to_string()));
            }
            std::process::ExitCode::from(if broken_pipe { 0 } else { 1 })
        }
    }
}

fn run() -> Result<i32> {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let first = args
        .first()
        .and_then(|arg| arg.to_str())
        .unwrap_or("overview");
    if first == "__codex-file" {
        let path = args
            .get(1)
            .filter(|_| args.len() == 2)
            .ok_or("Supply the path to one Codex rollout.")?;
        write_json(io::stdout().lock(), &codex::read(Path::new(path))?)?;
        return Ok(0);
    }
    if first == "__read-transcripts" {
        let provider = args
            .get(1)
            .and_then(|name| name.to_str())
            .ok_or("Supply the transcript format.")?;
        let paths: Vec<PathBuf> = serde_json::from_reader(io::BufReader::new(io::stdin().lock()))?;
        write_json(io::stdout().lock(), &transcript::batch(provider, &paths))?;
        return Ok(0);
    }
    if first == "__desktop-rpc" {
        desktop_rpc::serve(&store::directory()?)?;
        return Ok(0);
    }
    if first == "__skills" {
        use std::io::Read;
        let reply = serde_json::from_reader(io::stdin().lock().take(256_000))
            .map_err(|error| error.into())
            .and_then(|request| skills::request(&store::directory()?, request));
        let reply = match reply {
            Ok(result) => serde_json::json!({"result": result}),
            Err(error) => serde_json::json!({"error": report::safe(&error.to_string())}),
        };
        write_json(io::stdout().lock(), &reply)?;
        return Ok(0);
    }
    if first == "__merge-usage" {
        let native = args.get(1).is_some_and(|mode| mode == "native");
        let records = serde_json::from_reader(io::BufReader::new(io::stdin().lock()))?;
        let updated = merge::records(&store::directory()?, records, native)?;
        write_json(io::stdout().lock(), &updated)?;
        return Ok(0);
    }
    if matches!(first, "--version" | "version" | "-V") {
        println!("token-usage {}", env!("CARGO_PKG_VERSION"));
        return Ok(0);
    }

    let root = store::directory();
    let backend = Backend::locate(root.as_deref().ok())?;
    let known = ["overview", "models", "sessions", "speed", "export"];
    let default = args.is_empty() || first.starts_with('-');
    let kind = if default { "overview" } else { first };
    let help = args
        .iter()
        .take_while(|option| *option != "--")
        .any(|option| option == "--help" || option == "-h");
    let live = kind == "speed"
        && args
            .iter()
            .any(|option| option == "--live" || option == "--follow");
    if !known.contains(&kind) || help || live {
        return backend.run(&args).map_err(Into::into);
    }

    let native = backend.native();
    let path = if kind == "export" {
        Some(PathBuf::from(
            args.get(1)
                .ok_or("Provide an export destination or - for stdout.")?,
        ))
    } else {
        None
    };
    let offset = if path.is_some() {
        2
    } else {
        usize::from(!default)
    };
    let query = Query::parse(&args[offset..], kind, native)?;
    let root = root?;
    let mut preparation = backend::Preparation::default();
    if !query.cached || (kind == "overview" && root.join("observations.json").is_file()) {
        let (status, metadata) =
            backend.prepare(kind, query.provider, query.cached, !query.json)?;
        if status != 0 {
            return Ok(status);
        }
        preparation = metadata;
    }

    let settings: Settings = store::read(&root, "settings.json")?;
    let records: Records = store::read(&root, "usage.json")?;
    let grouped = kind == "sessions" || query.session.is_some();
    let observations: Observations = if grouped || native && kind == "speed" {
        store::read(&root, "observations.json")?
    } else {
        Observations::default()
    };
    let inventory = observations.inventory.as_deref().unwrap_or_default();
    let indexed = inventory
        .iter()
        .map(|entry| {
            (
                (
                    &*entry.location.provider,
                    &*entry.location.id,
                    entry.location.origin.as_deref(),
                ),
                &entry.location,
            )
        })
        .collect::<HashMap<_, _>>();

    let mut candidates: Vec<_> = records
        .iter()
        .filter(|(_, row)| {
            let provider = row.location.provider.as_str();
            let visible = match (kind, native, row.location.origin.as_deref()) {
                ("speed", true, Some(host)) => {
                    !settings.has_host(host) || !observations.removed_remotely(host, provider)
                }
                ("overview" | "speed", _, _) => settings.visible(provider),
                _ => true,
            };
            visible
                && ((!native && kind == "export")
                    || settings.used(provider, row.location.origin.as_deref()))
        })
        .collect();
    if native {
        candidates.sort_by(|(a_id, a), (b_id, b)| b.stamp.cmp(&a.stamp).then(a_id.cmp(b_id)));
    }
    let mut families = if grouped {
        Families::new(candidates.iter().map(|(_, row)| *row), inventory)
    } else {
        Families::default()
    };
    let filtered = candidates.into_iter().map(|(_, row)| row).filter(|row| {
        let location = &row.location;
        let metadata = indexed
            .get(&(
                &*location.provider,
                &*location.id,
                location.origin.as_deref(),
            ))
            .copied();
        query.matches(row, metadata, &mut families)
    });
    let zh = settings.chinese(native);
    if let Some(path) = path {
        export(filtered, &path, native, zh)?;
        return Ok(0);
    }
    if kind == "speed" {
        let value = speed::recorded(filtered, native, query.json, zh);
        if query.json {
            write_json(io::stdout().lock(), &value)?;
        }
        return Ok(0);
    }

    let mut prices = Prices::new(store::read::<Catalog>(&root, "prices.json")?);
    let events: Vec<_> = filtered
        .map(|row| Priced::new(row, &mut prices, native))
        .collect();
    let (summary, rows) = report::build(
        kind,
        &events,
        inventory,
        &mut families,
        native,
        &settings,
        (&query.sort, query.ascending),
    );
    if query.json {
        let mut result = report::json(kind, &summary, &rows, native);
        if kind == "overview" {
            result["planQuota"] = Value::Array(preparation.plan_quota);
        }
        write_json(io::stdout().lock(), &result)?;
    } else {
        report::print(
            kind,
            &summary,
            &rows,
            native,
            zh,
            settings.model_usage_columns.as_deref(),
        );
        if !preparation.quota_text.is_empty() {
            print!("{}", preparation.quota_text);
        }
    }
    Ok(0)
}

fn export<'a>(
    rows: impl Iterator<Item = &'a Record>,
    path: &Path,
    native: bool,
    zh: bool,
) -> Result<()> {
    if path == Path::new("-") {
        write_records(io::stdout().lock(), rows, native)?;
    } else {
        let parent = path
            .parent()
            .filter(|dir| !dir.as_os_str().is_empty())
            .unwrap_or(Path::new("."));
        let mut temporary = tempfile::NamedTempFile::new_in(parent)?;
        let count = write_records(&mut temporary, rows, native)?;
        temporary.persist(path)?;
        println!(
            "{} · {}",
            if zh {
                "已导出用量记录"
            } else {
                "Usage records exported"
            },
            count
        );
    }
    Ok(())
}

fn write_records<'a>(
    mut output: impl Write,
    records: impl Iterator<Item = &'a Record>,
    native: bool,
) -> Result<usize> {
    #[derive(Serialize)]
    struct ExportedRow<'a> {
        #[serde(flatten)]
        record: &'a Record,
        #[serde(skip_serializing_if = "Option::is_none")]
        timestamp: Option<String>,
    }
    let mut encoder = serde_json::Serializer::pretty(&mut output);
    let mut items = encoder.serialize_seq(None)?;
    let mut count = 0;
    for record in records {
        items.serialize_element(&ExportedRow {
            record,
            timestamp: record
                .stamp
                .map(|date| store::wire_date(date, native, true)),
        })?;
        count += 1;
    }
    items.end()?;
    output.write_all(b"\n")?;
    Ok(count)
}

fn write_json(mut destination: impl Write, value: &impl serde::Serialize) -> Result<()> {
    serde_json::to_writer_pretty(&mut destination, value)?;
    destination.write_all(b"\n")?;
    Ok(())
}

struct Query {
    provider: Option<&'static str>,
    model: Option<String>,
    search: Option<String>,
    session: Option<String>,
    since: Option<Stamp>,
    until: Option<Stamp>,
    json: bool,
    cached: bool,
    sort: String,
    ascending: Option<bool>,
    native: bool,
}

impl Query {
    fn parse(args: &[OsString], kind: &str, native: bool) -> Result<Self> {
        let mut query = Self {
            provider: None,
            model: None,
            search: None,
            session: None,
            since: None,
            until: None,
            json: false,
            cached: false,
            sort: "tokens".into(),
            ascending: None,
            native,
        };
        let mut days = None;
        let mut arguments = args.iter();
        while let Some(argument) = arguments.next() {
            let argument = argument
                .to_str()
                .ok_or("Enter options and search terms as UTF-8 text.")?;
            let (option, inline) = argument
                .split_once('=')
                .map_or((argument, None), |(key, value)| (key, Some(value)));
            let mut value = || {
                inline
                    .or_else(|| arguments.next().and_then(|argument| argument.to_str()))
                    .ok_or_else(|| format!("Missing value for {option}."))
            };
            match option {
                "--json" if inline.is_none() => query.json = true,
                "--cached" if inline.is_none() => query.cached = true,
                "--provider" => {
                    let text = value()?;
                    query.provider = Some(
                        providers::identify(text)
                            .ok_or_else(|| format!("Unknown CLI provider {text}."))?,
                    );
                }
                "--model" => query.model = Some(value()?.into()),
                "--search" => query.search = Some(value()?.to_lowercase()),
                "--session" => query.session = Some(value()?.into()),
                "--from" => query.since = Some(date_bound(value()?)?),
                "--until" => query.until = Some(date_bound(value()?)?),
                "--days" => {
                    let n = value()?
                        .parse::<u32>()
                        .ok()
                        .filter(|days| (1..=36_500).contains(days))
                        .ok_or("Days must be an integer from 1 to 36500.")?;
                    days = Some(n);
                }
                "--sort" if kind == "models" => {
                    let sort = value()?;
                    if !report::MODEL_SORT.contains(&sort) {
                        return Err(format!("Unknown model sort field {sort}.").into());
                    }
                    query.sort = sort.into();
                }
                "--ascending" | "--descending" if kind == "models" && inline.is_none() => {
                    let direction = option == "--ascending";
                    if query.ascending.is_some_and(|first| first != direction) {
                        return Err("Choose one sort direction.".into());
                    }
                    query.ascending = Some(direction);
                }
                "--every" if native => {
                    if !value()?
                        .parse::<u32>()
                        .is_ok_and(|seconds| (1..=60).contains(&seconds))
                    {
                        return Err("Watch display interval must be 1–60 seconds.".into());
                    }
                }
                _ => {
                    return Err(
                        format!("Unknown option {option}. Run token-usage help {kind}.").into(),
                    );
                }
            }
        }
        if let Some(days) = days {
            if query.since.is_some() || query.until.is_some() {
                return Err("Choose --days or a date range.".into());
            }
            query.since = if native {
                Local::now()
                    .checked_sub_days(Days::new(u64::from(days)))
                    .map(|date| date.to_utc())
            } else {
                Some(Utc::now() - Duration::days(i64::from(days)))
            };
        }
        if query
            .since
            .zip(query.until)
            .is_some_and(|(from, until)| from >= until)
        {
            return Err("The start must precede the end.".into());
        }
        Ok(query)
    }

    fn matches<'a>(
        &self,
        row: &'a Record,
        metadata: Option<&store::Conversation>,
        families: &mut Families<'a>,
    ) -> bool {
        let location = &row.location;
        if self
            .provider
            .is_some_and(|provider| provider != location.provider)
            || self
                .model
                .as_deref()
                .is_some_and(|model| model != row.model.as_deref().unwrap_or("Unknown model"))
            || self
                .since
                .is_some_and(|since| row.stamp.is_none_or(|date| date < since))
            || self
                .until
                .is_some_and(|until| row.stamp.is_none_or(|date| date >= until))
        {
            return false;
        }
        if let Some(session) = self.session.as_deref()
            && session != location.id
            && Some(session) != row.agent_id.as_deref()
            && (self.native || Some(session) != location.parent.as_deref())
            && session != families.family(row).id()
        {
            return false;
        }
        let Some(search) = self.search.as_deref().filter(|search| !search.is_empty()) else {
            return true;
        };
        let title = location
            .title
            .as_deref()
            .or(metadata.and_then(|row| row.title.as_deref()));
        let project = location
            .project
            .as_deref()
            .or(metadata.and_then(|row| row.project.as_deref()));
        let core = [
            row.model
                .as_deref()
                .or(self.native.then_some("Unknown model")),
            Some(location.id.as_str()),
            title,
            project,
            location.origin.as_deref(),
        ];
        let additional = [
            location.parent.as_deref(),
            row.parent_title.as_deref(),
            row.agent_id.as_deref(),
        ];
        core.into_iter()
            .chain(additional.into_iter().filter(|_| !self.native))
            .flatten()
            .any(|field| field.to_lowercase().contains(search))
    }
}

fn date_bound(raw: &str) -> Result<Stamp> {
    if let Ok(date) = DateTime::parse_from_rfc3339(raw) {
        return Ok(date.to_utc());
    }
    if let Ok(day) = NaiveDate::parse_from_str(raw, "%Y-%m-%d")
        && let Some(date) = Local
            .from_local_datetime(&day.and_hms_opt(0, 0, 0).unwrap())
            .earliest()
    {
        return Ok(date.to_utc());
    }
    Err("Enter YYYY-MM-DD or an ISO 8601 timestamp with a timezone.".into())
}
