//! Terminal help is available without a configured provider, desktop app or collector.
use std::ffi::OsString;

type Topic = (&'static str, &'static str, &'static str);
const REPORT: &str = "[--provider ID] [--model NAME] [--session ID] [--days N | --from DATE --until DATE] [--search TEXT] [--cached] [--json]";
const USAGE: &[Topic] = &[
    (
        "overview",
        "Total tokens, cost and plan quotas",
        "Token 总量、估算成本和套餐配额",
    ),
    (
        "sessions",
        "Conversation and model usage",
        "按对话和模型查看用量",
    ),
    (
        "models",
        "Sort models by a usage metric",
        "按用量指标为模型排序",
    ),
    (
        "speed",
        "Recorded and live CLI output speed",
        "查看历史和实时 CLI 输出速度",
    ),
    (
        "refresh",
        "Refresh usage and quotas immediately",
        "立即刷新用量和配额",
    ),
    (
        "scan",
        "Refresh local and configured remote readings",
        "刷新本地及远程主机的数据",
    ),
    ("watch", "Continuously refresh the report", "持续刷新报告"),
    (
        "sources",
        "Discover, configure and enable collection sources",
        "检测并管理采集来源",
    ),
    (
        "accounts",
        "View account quota windows",
        "查看账户配额与重置周期",
    ),
    (
        "account",
        "Manage isolated provider profiles",
        "管理独立的提供商账户",
    ),
    (
        "plan",
        "Configure coding plan access and read quotas",
        "设置编程套餐并获取配额",
    ),
    (
        "settings",
        "Read or change shared preferences",
        "查看或修改共享设置",
    ),
    (
        "remote",
        "Discover or manage SSH hosts",
        "发现并管理 SSH 主机",
    ),
    (
        "pricing",
        "View or refresh model prices",
        "查看或刷新模型价格",
    ),
    (
        "cursor-usage",
        "Read Grok Build desktop dashboard billing",
        "查看 Grok Build 桌面账户用量",
    ),
    (
        "cursor-hooks",
        "Manage Grok Build desktop turn capture",
        "管理 Grok Build 桌面对话采集",
    ),
    (
        "import",
        "Import usage records or a billing CSV",
        "导入用量记录或账单 CSV",
    ),
    (
        "export",
        "Export normalized usage records",
        "导出标准格式用量记录",
    ),
    (
        "capture",
        "Read structured CLI output from stdin",
        "从标准输入读取 CLI 输出",
    ),
    (
        "updates",
        "Check for and install signed releases",
        "检查并安装经过签名验证的版本",
    ),
    (
        "agent",
        "Run the headless collection worker",
        "运行无界面采集程序",
    ),
    ("version", "Show installed version", "显示已安装版本"),
    (
        "help",
        "Show command or subcommand help",
        "显示命令或子命令的帮助",
    ),
];

const SETTINGS: &[(&str, &str)] = &[
    ("language", "system|en|zh-CN"),
    ("theme", "dark|light|system"),
    (
        "surface-theme",
        "app|menu|sidebar|widgets dark|light|system",
    ),
    (
        "surface",
        "app|menu|sidebar|widgets theme|standard|glass|clearGlass",
    ),
    ("activity-calendar", "MONTHS (3–12)"),
    ("menu-activity-calendar", "MONTHS (3–12)"),
    ("logo-style", "official|monochrome"),
    ("app-icon", "dark|light"),
    ("claude-switch", "ask|nextLaunch"),
    (
        "polling",
        "PROVIDER|all usage|quota|both MINUTES|off|default [--host SSH_HOST]",
    ),
    ("live-speed", "MINUTES (0.25–10)|default [--host SSH_HOST]"),
    ("provider-order", "ID,ID,…|default"),
    ("model-columns", "FIELD,FIELD,…|default"),
    ("menu-bar", "on|off"),
    ("menu-quota", "on|off"),
    ("menu-status-quota", "on|off"),
    ("menu-live-speed", "on|off"),
    ("dock", "on|off"),
    ("price-auto", "on|off"),
    ("menu-providers", "ID,ID,…|all|none"),
    ("menu-status-providers", "ID,ID,…|default|none"),
    ("menu-custom-order", "ID,ID,…|default"),
    ("menu-label", "iconOnly|spendTotal|quota"),
    ("quota-window", "fiveHour|other"),
    ("menu-layout", "compact|detailed"),
    ("menu-account-labels", "on|off"),
    ("menu-tab", "plans|tokens"),
    ("menu-token-host", "all|local|remote:SSH_HOST"),
    ("menu-token-sections", "cards,heatmap,trend,models|all"),
    ("menu-trend", "day|last24h|week|month|total"),
    ("menu-order", "configured|mostUsed|nearestReset|name"),
    ("update-feed", "HTTPS_URL|off"),
    ("update-auto", "on|off"),
];
const SOURCES: &[(&str, &str)] = &[
    ("add", "ID [PATH]"),
    ("remove", "ID"),
    ("restore", "ID"),
    ("path", "ID PATH|-"),
    ("hooks", "ID status|enable|disable"),
    ("notify", "ID"),
];
const ACCOUNTS: &[(&str, &str)] = &[
    ("list", "PROVIDER [--json]"),
    (
        "add",
        "PROVIDER NAME [--method native|apiKey|geminiKey|gcloud] [--login]",
    ),
    ("login", "PROVIDER ID_OR_NAME"),
    ("use", "PROVIDER ID_OR_NAME|default"),
    ("remove", "PROVIDER ID_OR_NAME"),
    ("run", "PROVIDER -- [PROVIDER_ARGUMENTS…]"),
    ("alias", "PROVIDER ID_OR_NAME|default NAME|-"),
    ("quotas", "codex [--cached] [--json]"),
    ("reset", "codex ID_OR_NAME|default"),
];
const PLANS: &[(&str, &str)] = &[
    ("status", "PLAN [--json]"),
    ("check", "PLAN [--json]"),
    (
        "configure",
        "PLAN [--auth automatic|account|apiKey] [--region global|cn] [--workspace ID] [--group ID] [--model NAME] [--key|--clear-key] [--cookie|--clear-cookie]",
    ),
];
const REMOTE: &[(&str, &str)] = &[
    ("list", "[--json]"),
    ("discover", "[--json]"),
    ("add", "SSH_HOST"),
    ("remove", "SSH_HOST"),
    ("install", "SSH_HOST"),
    ("deploy", "SSH_HOST"),
    ("check", "[--provider ID] [--json]"),
    ("scan", "[--provider ID] [--json]"),
];
const PRICING: &[(&str, &str)] = &[("sources", "[--json]"), ("refresh", "[--json]")];
const UPDATES: &[(&str, &str)] = &[("check", "[--json]"), ("install", "[--json]")];
const HOOKS: &[(&str, &str)] = &[
    ("enable", ""),
    ("disable", ""),
    ("status", ""),
    ("record", "< hook.json"),
];

pub fn requested(args: &[OsString]) -> bool {
    if args.first().is_some_and(|a| a == "account")
        && args.get(1).is_some_and(|a| a == "run")
        && args
            .get(2)
            .is_some_and(|a| !a.to_string_lossy().starts_with('-'))
    {
        return false;
    }
    args.first().is_some_and(|a| a == "help")
        || args
            .iter()
            .take_while(|a| *a != "--")
            .any(|a| a == "--help" || a == "-h")
}

pub fn display(args: &[OsString], chinese: bool) -> crate::Result<()> {
    let explicit = args.first().is_some_and(|a| a == "help");
    let mut topics = args
        .iter()
        .skip(usize::from(explicit))
        .take_while(|a| *a != "--")
        .filter_map(|a| a.to_str())
        .take_while(|a| !a.starts_with('-'));
    let label = |en, zh| if chinese { zh } else { en };
    let Some(topic) = topics.next() else {
        println!(
            "All Token Usage {}\n{}",
            env!("CARGO_PKG_VERSION"),
            label(
                "Usage: token-usage [COMMAND] [OPTIONS]",
                "用法：token-usage [命令] [选项]"
            )
        );
        for (name, en, zh) in USAGE {
            println!("  {name:15} {}", label(en, zh));
        }
        println!("\ntoken-usage help COMMAND [SUBCOMMAND]");
        if let Ok(root) = crate::store::directory() {
            println!(
                "{} {} (TOKEN_USAGE_DATA_DIR)",
                label("Data directory:", "数据目录："),
                root.display()
            );
        }
        return Ok(());
    };
    let mut sub = topics.next();
    if explicit && topics.next().is_some() {
        return Err("Too many help topics.".into());
    }
    let &(name, en, zh) = USAGE
        .iter()
        .find(|v| v.0 == topic)
        .ok_or("Unknown help topic.")?;
    println!("{}", label(en, zh));
    let options = match name {
        "agent" => &[
            ("protocol", "[skills]"),
            ("skills", "< REQUEST.json"),
            ("scan", "[--provider ID]"),
            ("batch", "ID [ID…]"),
            ("live", ""),
            ("inventory", "[--provider cursor]"),
            (
                "metadata",
                "[--refresh] [--force-quota ID|all] [--polling-provider ID|all [--usage-seconds N|off] [--quota-seconds N|off]]",
            ),
        ] as &[(&str, &str)],
        "settings" => SETTINGS,
        "sources" => SOURCES,
        "remote" => REMOTE,
        "account" => ACCOUNTS,
        "plan" => PLANS,
        "updates" => UPDATES,
        "pricing" => PRICING,
        "cursor-hooks" => HOOKS,
        _ => &[],
    };
    // A filename or provider preceding --help is an operand, not a help topic.
    if !explicit && sub.is_some_and(|s| !options.iter().any(|&(key, _)| key == s)) {
        sub = None;
    }
    if sub.is_some_and(|s| !options.iter().any(|&(key, _)| key == s)) {
        return Err("Unknown help subcommand.".into());
    }
    if sub.is_none() {
        let args = match name {
            "overview" | "speed" | "sessions" | "models" | "scan" | "watch" => REPORT,
            "sources" => "[--all] [--search TEXT] [--provider ID] [--cached] [--json]",
            "settings" => "[--json]",
            "accounts" => "[--provider ID] [--cached] [--json]",
            "pricing" => "[--json]",
            "refresh" => "[--provider ID] [--json]",
            "cursor-usage" => "[--days N] [--cached|--imported] [--json]",
            "capture" => "cursor|grok < output.jsonl",
            "import" => "FILE [--provider ID]",
            "export" => "FILE|-",
            "help" => "COMMAND [SUBCOMMAND]",
            "version" => "",
            _ => "<SUBCOMMAND>",
        };
        println!(
            "  token-usage {name} {args}{}",
            if name == "export" {
                format!(" {REPORT}")
            } else {
                String::new()
            }
        );
        match name {
            "models" => println!(
                "  --sort tokens|cost|cacheHitRate|name|recent|input|output|cacheHit|cacheMiss|cacheWrite|cacheTokens|reasoning|events\n  --ascending | --descending"
            ),
            "speed" => println!(
                "  token-usage speed --live [--follow] [--origin all|local|remote:HOST] [--provider ID] [--model NAME] [--session ID] [--json]"
            ),
            "watch" => println!("  --every DISPLAY_SECONDS (1–60)"),
            _ => {}
        }
    }
    for &(item, syntax) in options
        .iter()
        .filter(|&&(item, _)| sub.is_none_or(|s| s == item))
    {
        println!("  token-usage {name} {item} {syntax}");
    }
    match (name, sub) {
        ("settings", Some("polling")) => println!(
            "{}\n  token-usage settings polling codex quota 4.5\n  token-usage settings polling all both default",
            label(
                "The default is 15 minutes, 30 minutes on hosts with up to 4 GiB of memory, and 45 minutes below 2 GiB. Both 4.5 and '4\"30' mean 4 minutes 30 seconds.",
                "默认间隔为 15 分钟，内存不高于 4 GiB 时为 30 分钟，低于 2 GiB 时为 45 分钟。4.5 和 '4\"30' 均表示 4 分 30 秒。"
            )
        ),
        ("settings", Some("live-speed")) => println!(
            "{}\n  token-usage settings live-speed 0.75\n  token-usage settings live-speed default --host build-host",
            label(
                "Live output defaults to 15 seconds, 30 seconds on hosts with up to 4 GiB of memory, and 60 seconds below 2 GiB.",
                "实时输出默认每 15 秒采样。内存不超过 4 GiB 的主机默认为 30 秒，低于 2 GiB 默认为 60 秒。",
            )
        ),
        ("plan", _) => println!("  PLAN = opencode | kimi | glm | minimax | cursor"),
        ("account", Some("reset")) => println!(
            "{}",
            label(
                "Using a reset credit requires two confirmations.",
                "使用重置卡需要两次确认。"
            )
        ),
        ("overview" | "sessions" | "models" | "export", None) => println!(
            "{}",
            label(
                "The start is inclusive and the end is exclusive. Enter a local date or an ISO 8601 timestamp with timezone.",
                "时间范围包含开始时间，截止时间除外。可输入本地日期或含时区的 ISO 8601 时间。"
            )
        ),
        _ => {}
    }
    Ok(())
}
