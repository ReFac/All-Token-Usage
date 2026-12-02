mod agent;
mod backend;
mod claude;
mod codex;
mod codex_account;
mod cursor_billing;
mod desktop_rpc;
mod extended;
mod help;
mod import;
mod kimi;
mod live;
mod lmstudio;
mod merge;
mod plan_quota;
mod plans;
mod preferences;
mod price_catalog;
mod price_feed;
mod pricing;
mod profiles;
mod providers;
mod report;
mod scheduler;
mod skills;
mod source_database;
mod source_hooks;
mod speed;
mod ssh;
mod state;
mod store;
mod transcript;
mod ui_analysis;
mod updates;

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
    if first == "__native-accounts" {
        write_json(
            io::stdout().lock(),
            &desktop_rpc::native_accounts(&store::directory()?)?,
        )?;
        return Ok(0);
    }
    if first == "__native-scheduler" {
        scheduler::serve(&store::directory()?)?;
        return Ok(0);
    }
    if first == "agent" || first == "__agent" {
        agent::cli(&args[1..])?;
        return Ok(0);
    }
    if first == "__cursor-billing" {
        use std::io::Read;
        let request = serde_json::from_reader(io::stdin().lock().take(64_000_000))?;
        write_json(io::stdout().lock(), &cursor_billing::request(&request)?)?;
        return Ok(0);
    }
    if first == "__scan-primary" {
        let request = serde_json::from_reader(io::BufReader::new(io::stdin().lock()))?;
        write_json(io::stdout().lock(), &agent::scan(&request)?)?;
        return Ok(0);
    }
    if first == "__source-hook" {
        use std::io::Read;
        let request = serde_json::from_reader(io::stdin().lock().take(1_048_576))?;
        write_json(io::stdout().lock(), &source_hooks::request(request)?)?;
        return Ok(0);
    }
    if first == "__review-session" {
        codex_account::serve_review(&store::directory()?)?;
        return Ok(0);
    }
    if first == "__codex-account" {
        let result = if let Some(command) = args.get(1) {
            codex_account::read(command)?
        } else {
            use std::io::Read;
            let request: Value = serde_json::from_reader(io::stdin().lock().take(1_048_577))?;
            codex_account::summary(&request["limits"], &request["identity"])
        };
        write_json(io::stdout().lock(), &result)?;
        return Ok(0);
    }
    if first == "__profiles" {
        use std::io::Read;
        let params = serde_json::from_reader(io::stdin().lock().take(256_000))?;
        let reply = match profiles::request(&store::directory()?, &params) {
            Ok(result) => serde_json::json!({"result":result}),
            Err(err) => serde_json::json!({"error":err.to_string()}),
        };
        write_json(io::stdout().lock(), &reply)?;
        return Ok(0);
    }
    if first == "__plan" {
        use std::io::Read;
        let request = serde_json::from_reader(io::stdin().lock().take(256_000))?;
        let result = plans::request(
            &store::directory()?,
            &request,
            args.get(1).is_some_and(|a| a == "replace"),
        )?;
        write_json(io::stdout().lock(), &result)?;
        return Ok(0);
    }
    if first == "__import-file" {
        let path = args.get(2).ok_or("Supply an import file.")?;
        let provider = args.get(3).and_then(|s| s.to_str());
        let result = import::file(
            &store::directory()?,
            Path::new(path),
            provider,
            args[1] == "native",
        )?;
        write_json(io::stdout().lock(), &result)?;
        return Ok(0);
    }
    if first == "__refresh-prices" {
        let catalog = price_catalog::catalog(&store::directory()?, true)?;
        write_json(io::stdout().lock(), &catalog)?;
        return Ok(0);
    }
    if matches!(first, "__scan-logs" | "__scan-sqlite" | "__scan-extended") {
        let request = serde_json::from_reader(io::BufReader::new(io::stdin().lock()))?;
        let mut out = io::BufWriter::new(io::stdout().lock());
        match first {
            "__scan-logs" => serde_json::to_writer(&mut out, &extended::scan_logs(&request)?)?,
            "__scan-sqlite" => {
                serde_json::to_writer(&mut out, &source_database::scan_extended(&request)?)?
            }
            _ => {
                use serde::ser::SerializeMap;
                let logs = extended::scan_logs(&request)?;
                let sql = source_database::scan_extended(&request)?;
                let mut encoder = serde_json::Serializer::new(&mut out);
                let mut map = serde::Serializer::serialize_map(&mut encoder, None)?;
                for (key, row) in logs {
                    map.serialize_entry(&key, &row)?;
                }
                if let Value::Object(rows) = sql {
                    for (key, row) in rows {
                        map.serialize_entry(&key, &row)?;
                    }
                }
                SerializeMap::end(map)?;
            }
        }
        out.flush()?;
        return Ok(0);
    }
    if first == "__parse-prices" {
        use std::io::Read;
        let vendor = args
            .get(1)
            .and_then(|a| a.to_str())
            .ok_or("Provide a price source.")?;
        let as_of = args
            .get(2)
            .and_then(|a| a.to_str())
            .map(date_bound)
            .transpose()?
            .unwrap_or_else(Utc::now);
        let mut page = Vec::new();
        io::stdin().lock().take(12_000_001).read_to_end(&mut page)?;
        if page.len() > 12_000_000 {
            return Err("Pricing page exceeds 12 MB.".into());
        }
        write_json(
            io::stdout().lock(),
            &price_feed::parse(vendor, &String::from_utf8_lossy(&page), as_of),
        )?;
        return Ok(0);
    }
    if first == "cursor-hooks" && args.len() == 2 && args[1] == "record" {
        extended::record_cursor_hook(&store::directory()?.join("CursorHooks"))?;
        println!("{{}}");
        return Ok(0);
    }
    if first == "__settings-read" {
        write_json(
            io::stdout().lock(),
            &state::macos_read(&store::directory()?)?,
        )?;
        return Ok(0);
    }
    if first == "__settings-edit" {
        state::macos_edit(&store::directory()?)?;
        return Ok(0);
    }
    if first == "__ui-analysis" {
        ui_analysis::command(&args[1..])?;
        return Ok(0);
    }
    if first == "__release" {
        updates::command(&args[1..])?;
        return Ok(0);
    }
    if first == "__plan-quota" {
        write_json(io::stdout().lock(), &plan_quota::command(&args[1..])?)?;
        return Ok(0);
    }
    if first == "__cursor" {
        write_json(io::stdout().lock(), &extended::cursor_command(&args[1..])?)?;
        return Ok(0);
    }
    if first == "__codex-file" {
        let path = args
            .get(1)
            .filter(|_| args.len() == 2)
            .ok_or("Supply the path to one Codex rollout.")?;
        write_json(io::stdout().lock(), &codex::read(Path::new(path))?)?;
        return Ok(0);
    }
    if first == "__antigravity-summaries" {
        let roots: Vec<PathBuf> = serde_json::from_reader(io::BufReader::new(io::stdin().lock()))?;
        write_json(
            io::stdout().lock(),
            &extended::antigravity_summaries(&roots),
        )?;
        return Ok(0);
    }
    if first == "__codex-history" {
        let request = serde_json::from_reader(io::BufReader::new(io::stdin().lock()))?;
        write_json(io::stdout().lock(), &extended::codex_history(&request)?)?;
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
    if first == "__ssh" {
        ssh::serve()?;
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

    if help::requested(&args) {
        let settings = store::directory()
            .ok()
            .and_then(|root| store::read::<Settings>(&root, "settings.json").ok())
            .unwrap_or_default();
        help::display(&args, settings.chinese(cfg!(target_os = "macos")))?;
        return Ok(0);
    }
    let root = store::directory();
    let backend = Backend::locate(root.as_deref().ok())?;
    if first == "cursor-usage" {
        cursor_billing::cli(&root?, &args[1..], backend.native())?;
        return Ok(0);
    }
    if first == "updates" {
        #[cfg(target_os = "macos")]
        if args.iter().any(|a| a == "install") && backend.has_macos_installer() {
            return Ok(backend.run(&args)?);
        }
        let root = root?;
        let chinese = store::read::<Settings>(&root, "settings.json")?.chinese(backend.native());
        updates::cli(&root, &args[1..], chinese)?;
        return Ok(0);
    }
    let is_help = args.iter().skip(1).any(|a| a == "--help" || a == "-h");
    if first == "remote"
        && !is_help
        && !args
            .get(1)
            .is_some_and(|action| action == "scan" || action == "check")
    {
        ssh::cli(&root?, &args[1..], backend.native())?;
        return Ok(0);
    }
    if first == "sources"
        && args.get(1).is_some_and(|action| {
            (action == "notify" && args.len() >= 3) || (action == "hooks" && !is_help)
        })
    {
        source_hooks::cli(&root?, &args[1..], backend.native())?;
        return Ok(0);
    }
    if first == "account" && !is_help && args.get(1).is_some_and(|a| a == "quotas" || a == "reset")
    {
        codex_account::cli(&root?, &args[1..], backend.native())?;
        return Ok(0);
    }
    if first == "account"
        && (args
            .get(1)
            .is_some_and(|a| a == "run" || (a == "login" && !is_help))
            || (args.get(1).is_some_and(|a| a == "add")
                && args.iter().any(|a| a == "--login")
                && !is_help))
    {
        return profiles::interactive(&root?, &args[1..], backend.native());
    }
    if first == "account"
        && !is_help
        && args
            .get(1)
            .and_then(|s| s.to_str())
            .is_some_and(|a| matches!(a, "list" | "add" | "use" | "remove" | "alias"))
        && !args.iter().any(|a| a == "--login")
    {
        profiles::command(&root?, &args[1..], backend.native())?;
        return Ok(0);
    }
    if first == "plan"
        && !is_help
        && args
            .get(1)
            .is_some_and(|arg| arg == "configure" || arg == "status")
    {
        plans::command(&root?, &args[1..], backend.native())?;
        return Ok(0);
    }
    if matches!(first, "import" | "capture") && !is_help {
        import::command(&root?, &args[1..], first == "capture", backend.native())?;
        return Ok(0);
    }
    if first == "sources"
        && !is_help
        && let Some(action @ ("add" | "remove" | "restore" | "path")) =
            args.get(1).and_then(|s| s.to_str())
    {
        let mut values = args[2..].iter().filter(|a| *a != "--json");
        let provider = values
            .next()
            .and_then(|s| s.to_str())
            .and_then(providers::identify)
            .ok_or("Specify a source.")?;
        let value = values
            .next()
            .map(|s| s.to_str().ok_or("Invalid source path."))
            .transpose()?;
        if values.next().is_some() {
            return Err("Unexpected source argument.".into());
        }
        let root = root?;
        desktop_rpc::source_preference(&root, provider, action, value)?;
        let chinese = store::read::<Settings>(&root, "settings.json")?.chinese(backend.native());
        println!(
            "{}",
            if chinese {
                "数据源设置已保存。"
            } else {
                "Source preference saved."
            }
        );
        return Ok(0);
    }
    if first == "cursor-hooks" && !is_help {
        let action = match &args[1..] {
            [] => "status",
            [a] => a.to_str().ok_or("Invalid hook action.")?,
            _ => return Err("Run token-usage help cursor-hooks.".into()),
        };
        let enabled = extended::cursor_setting(action)?;
        let zh = store::read::<Settings>(&root?, "settings.json")?.chinese(backend.native());
        println!(
            "{}",
            match (enabled, zh) {
                (true, true) => "Cursor 桌面端采集已启用。",
                (false, true) => "Cursor 桌面端采集已关闭。",
                (true, false) => "Cursor desktop tracking enabled.",
                (false, false) => "Cursor desktop tracking disabled.",
            }
        );
        return Ok(0);
    }
    if first == "settings"
        && !is_help
        && args
            .iter()
            .any(|a| a == "--host" || a.to_str().is_some_and(|s| s.starts_with("--host=")))
    {
        preferences::remote_polling(&root?, &args[1..], backend.native())?;
        return Ok(0);
    }
    if first == "settings"
        && !is_help
        && !args
            .iter()
            .any(|a| a == "--host" || a.to_str().is_some_and(|a| a.starts_with("--host=")))
    {
        preferences::run(&root?, &args[1..], backend.native())?;
        return Ok(0);
    }
    if first == "pricing"
        && !args
            .iter()
            .skip(1)
            .any(|arg| arg == "--help" || arg == "-h")
    {
        let mut action = None;
        let mut json = false;
        for arg in &args[1..] {
            match arg.to_str() {
                Some("--json") => json = true,
                Some(command @ ("refresh" | "sources")) if action.is_none() => {
                    action = Some(command)
                }
                _ => return Err("Usage: token-usage pricing [sources|refresh] [--json]".into()),
            }
        }
        price_catalog::print(&root?, action == Some("refresh"), json, backend.native())?;
        return Ok(0);
    }
    if first == "speed" && !is_help && args.iter().any(|v| v == "--live" || v == "--follow") {
        live::cli(&root?, &args[1..], backend.native())?;
        return Ok(0);
    }
    if (first == "remote" && args.get(1).is_some_and(|v| v == "scan" || v == "check"))
        || (first == "plan" && args.get(1).is_some_and(|v| v == "check"))
    {
        let native = backend.native();
        let root = root?;
        let remote = first == "remote";
        let mut query = Query::parse(
            args.get(if remote { 2.. } else { 3.. })
                .ok_or("Specify a plan.")?,
            if remote { "sources" } else { "accounts" },
            native,
        )?;
        if !remote {
            query.provider = Some(match args.get(2).and_then(|v| v.to_str()) {
                Some("glm") => "zcode",
                Some("kimi") => "kimi",
                Some("minimax") => "minimax",
                Some("opencode") => "opencode",
                Some("cursor") => "cursor",
                _ => return Err("Choose a supported plan.".into()),
            });
        }
        scheduler::Scheduler::default().tick(&root,&serde_json::json!({"kind":if remote{"usage"}else{"quota"},"provider":query.provider,"force":true,"pricing":false}),native)?;
        scheduler::output::print_readings(
            &root,
            &query,
            if remote { "sources" } else { "accounts" },
            native,
        )?;
        return Ok(0);
    }
    let known = [
        "overview", "models", "sessions", "speed", "export", "refresh", "scan", "watch", "sources",
        "accounts",
    ];
    let default = args.is_empty() || first.starts_with('-');
    let kind = if default { "overview" } else { first };
    if !known.contains(&kind) {
        return Err(format!("Unknown command {kind}. Run token-usage help.").into());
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
    let root = root?;
    let query = Query::parse(&args[offset..], kind, native)?;
    if kind == "watch" {
        agent::enable_cache();
    }
    let mut scheduler = scheduler::Scheduler::default();
    let mut previous = None;
    loop {
        if !query.cached {
            let mode = match kind {
                "accounts" => "quota",
                "overview" | "scan" | "refresh" | "watch" => "all",
                _ => "usage",
            };
            scheduler.tick(&root,&serde_json::json!({"kind":mode,"provider":query.provider,
                "force":matches!(kind,"scan"|"refresh"|"accounts"|"sources"),"pricing":kind!="refresh"}),native)?;
        }
        if kind == "sources" || kind == "accounts" {
            scheduler::output::print_readings(&root, &query, kind, native)?;
            return Ok(0);
        }
        let changed = if kind == "watch" && native {
            let current = desktop_rpc::store_revision(&root)?;
            let changed = previous.as_ref() != Some(&current);
            previous = Some(current);
            changed
        } else {
            true
        };
        if changed {
            render(&root, kind, &query, path.as_deref(), native)?;
        }
        if kind != "watch" {
            return Ok(0);
        }
        io::stdout().lock().flush()?;
        std::thread::sleep(std::time::Duration::from_secs(query.every));
    }
}

fn render(
    root: &Path,
    command: &str,
    query: &Query,
    path: Option<&Path>,
    native: bool,
) -> Result<i32> {
    let kind = if matches!(command, "scan" | "refresh" | "watch") {
        "overview"
    } else {
        command
    };
    let settings: Settings = store::read(root, "settings.json")?;
    let records: Records = store::read(root, "usage.json")?;
    let grouped = kind == "sessions" || query.session.is_some();
    let observations: Observations = if grouped || native && kind == "speed" {
        store::read(root, "observations.json")?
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
        export(filtered, path, native, zh)?;
        return Ok(0);
    }
    if kind == "speed" {
        let value = speed::recorded(filtered, native, query.json, zh);
        if query.json {
            write_json(io::stdout().lock(), &value)?;
        }
        return Ok(0);
    }

    let mut prices = Prices::new(store::read::<Catalog>(root, "prices.json")?);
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
            let watch = command == "watch";
            let (accounts, plans) =
                scheduler::output::account_rows(root, query.provider, native, false)?;
            result["planQuota"] = Value::Array(plans);
            if watch || command == "refresh" {
                let state: Value = store::read(root, "observations.json")?;
                result["accounts"] = Value::Array(accounts);
                result["remote"] = state
                    .get("remoteStatus")
                    .cloned()
                    .unwrap_or_else(|| serde_json::json!({}));
                if command == "refresh" {
                    result["sources"] = serde_json::json!(
                        settings
                            .provider_order()
                            .filter(|id| settings.visible(id)
                                && query.provider.is_none_or(|p| p == *id))
                            .filter_map(|id| state["sources"].get(id))
                            .collect::<Vec<_>>()
                    );
                }
                if watch && native {
                    let fields = result.as_object_mut().unwrap();
                    fields.remove("rows");
                    fields.remove("planQuota");
                    fields.insert(
                        "timestamp".into(),
                        serde_json::json!(store::wire_date(Utc::now(), true, false)),
                    );
                }
            }
            if watch {
                println!("{}", serde_json::to_string(&result)?);
                return Ok(0);
            }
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
        if kind == "overview" {
            let (accounts, plans) =
                scheduler::output::account_rows(root, query.provider, native, false)?;
            if command == "refresh" {
                println!("{}", if zh { "数据源" } else { "Usage sources" });
                scheduler::output::print_readings(root, query, "sources", native)?;
                println!("{}", if zh { "账户配额" } else { "Account quota" });
                print!(
                    "{}",
                    scheduler::output::account_text(&accounts, native, zh, false)
                );
            } else {
                print!(
                    "{}",
                    scheduler::output::account_text(&plans, native, zh, true)
                );
                if command == "watch" && native {
                    print!(
                        "{}",
                        scheduler::output::account_text(&accounts, native, zh, false)
                    );
                }
            }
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
    every: u64,
    all_sources: bool,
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
            every: 5,
            all_sources: false,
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
            if kind == "refresh" && !matches!(option, "--json" | "--provider") {
                return Err("Run token-usage help refresh.".into());
            }
            match option {
                "--all" if kind == "sources" && inline.is_none() => query.all_sources = true,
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
                "--every" if native || kind == "watch" => {
                    query.every = value()?
                        .parse()
                        .ok()
                        .filter(|n| (1..=60).contains(n))
                        .ok_or("Watch display interval must be 1–60 seconds.")?;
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
