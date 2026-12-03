use crate::store;
use crate::{Result, desktop_rpc, providers, report, state};
use serde_json::{Value, json};
use std::{ffi::OsString, path::Path};

fn on(raw: &str) -> Result<bool> {
    match raw.to_ascii_lowercase().as_str() {
        "on" => Ok(true),
        "off" => Ok(false),
        _ => Err("Choose on or off.".into()),
    }
}

fn patch(fields: &mut state::Object, args: &[&str], native: bool) -> Result<()> {
    let mut patch = json!({});
    match args {
        ["language", raw] => {
            patch["language"] = json!(match raw.to_ascii_lowercase().as_str() {
                "zh-cn" | "simplifiedchinese" => "simplifiedChinese",
                "en" | "english" => "english",
                _ => *raw,
            })
        }
        [
            "surface",
            surface @ ("app" | "menu" | "sidebar" | "widgets"),
            "theme",
        ] => {
            if let Some(materials) = fields
                .get_mut("surfaceAppearance")
                .and_then(Value::as_object_mut)
            {
                materials.remove(*surface);
                if materials.is_empty() {
                    fields.remove("surfaceAppearance");
                }
            }
        }
        ["surface", surface, value] => patch["surfaceAppearance"][*surface] = json!(value),
        ["theme", value] | ["surface-theme", "app", value] => {
            if args[0] == "theme" && *value == "glass" {
                fields.insert("theme".into(), json!("glass"));
                return Ok(());
            }
            let previous = fields
                .get("theme")
                .and_then(Value::as_str)
                .unwrap_or("system")
                .to_owned();
            for key in ["menuTheme", "sidebarTheme", "widgetTheme"] {
                let current = fields.get(key).and_then(Value::as_str).unwrap_or(&previous);
                patch[key] = json!(if current == "glass" {
                    "system"
                } else {
                    current
                });
            }
            if previous == "glass" {
                let mut materials = state::merged(fields, "surfaceAppearance", Default::default());
                for key in ["app", "menu", "sidebar", "widgets"] {
                    materials.entry(key).or_insert(json!("glass"));
                }
                patch["surfaceAppearance"] = Value::Object(materials);
            }
            patch["theme"] = json!(value);
        }
        ["surface-theme", surface, value] => {
            let key = match *surface {
                "menu" => "menuTheme",
                "sidebar" => "sidebarTheme",
                "widgets" => "widgetTheme",
                _ => return Err("Choose app, menu, sidebar or widgets.".into()),
            };
            patch[key] = json!(value);
        }
        ["activity-calendar" | "menu-activity-calendar", value] => {
            patch[if args[0] == "activity-calendar" {
                "calendarMonths"
            } else {
                "menuCalendarMonths"
            }] = json!(value.parse::<u64>()?)
        }
        ["model-columns", value] => {
            patch["modelUsageColumns"] = if *value == "default" {
                Value::Null
            } else {
                json!(value.split(',').collect::<Vec<_>>())
            }
        }
        [
            "provider-order" | "menu-custom-order" | "menu-providers" | "menu-status-providers",
            values @ ..,
        ] if !values.is_empty() => {
            let list = if values
                == [if args[0] == "menu-providers" {
                    "all"
                } else {
                    "default"
                }] {
                Value::Null
            } else if matches!(args[0], "menu-providers" | "menu-status-providers")
                && values == ["none"]
            {
                json!([])
            } else {
                let ids = values
                    .iter()
                    .flat_map(|s| s.split(','))
                    .map(|s| {
                        providers::identify(s).ok_or_else(|| format!("Unknown CLI provider {s}."))
                    })
                    .collect::<std::result::Result<Vec<_>, _>>()?;
                json!(ids)
            };
            match args[0] {
                "provider-order" => patch["providerOrder"] = list,
                key => {
                    patch["menuBarOptions"][match key {
                        "menu-custom-order" => "customOrder",
                        "menu-providers" => "visibleProviders",
                        _ => "statusQuotaProviders",
                    }] = list
                }
            }
        }
        ["menu-token-sections", value] => {
            let keys = ["cards", "heatmap", "trend", "models"];
            let selected: Vec<_> = value.split(',').collect();
            if *value != "all" && !selected.iter().all(|key| keys.contains(key)) {
                return Err("Choose cards,heatmap,trend,models or all.".into());
            }
            for key in keys {
                patch["menuBarOptions"]["tokenDisplay"][key] =
                    json!(*value == "all" || selected.contains(&key));
            }
        }
        ["menu-token-host", "all"] => {
            if let Some(menu) = fields
                .get_mut("menuBarOptions")
                .and_then(Value::as_object_mut)
            {
                menu.remove("tokenHost");
            }
        }
        ["polling", id, kind, value] => {
            let all = id.eq_ignore_ascii_case("all");
            let selected = if all {
                None
            } else {
                Some(providers::identify(id).ok_or("Unknown CLI provider.")?)
            };
            let kind = kind.to_ascii_lowercase();
            if !matches!(kind.as_str(), "usage" | "quota" | "both") {
                return Err("Choose usage, quota or both.".into());
            }
            for &(id, _) in providers::ALL
                .iter()
                .filter(|(id, _)| selected.is_none_or(|s| s == *id))
            {
                if kind != "quota" && (!all || id != "minimax") {
                    patch["polling"][id]["usageSeconds"] = json!(value);
                }
                if kind != "usage" && (!all || native || desktop_rpc::PROVIDER_QUOTA.contains(&id))
                {
                    patch["polling"][id]["quotaSeconds"] = json!(value);
                }
            }
        }
        [key, value] => {
            let (field, val, menu) = match *key {
                "logo-style" => ("logoStyle", json!(value), false),
                "app-icon" => ("appIcon", json!(value), false),
                "claude-switch" => ("claudeSwitchPreference", json!(value), false),
                "menu-bar" => ("showMenuBar", json!(on(value)?), false),
                "dock" => ("showDock", json!(on(value)?), false),
                "price-auto" => ("refreshPricesAutomatically", json!(on(value)?), false),
                "update-auto" => ("installUpdatesAutomatically", json!(on(value)?), false),
                "update-feed" => (
                    "updateManifestURL",
                    if value.eq_ignore_ascii_case("off") {
                        Value::Null
                    } else {
                        json!(value)
                    },
                    false,
                ),
                "live-speed" => ("liveSpeedSeconds", json!(value), false),
                "menu-label" => ("label", json!(value), true),
                "quota-window" => ("quotaWindowPreference", json!(value), true),
                "menu-layout" => ("density", json!(value), true),
                "menu-tab" => ("menuTab", json!(value), true),
                "menu-token-host" => ("tokenHost", json!(value), true),
                "menu-trend" => ("tokenTrend", json!(value), true),
                "menu-order" => ("order", json!(value), true),
                "menu-account-labels" => ("showMultipleAccountLabels", json!(on(value)?), true),
                "menu-quota" => ("showPlanQuota", json!(on(value)?), true),
                "menu-status-quota" => ("showStatusQuota", json!(on(value)?), true),
                "menu-live-speed" => ("showLiveSpeed", json!(on(value)?), true),
                _ => return Err("Run token-usage help settings for supported settings.".into()),
            };
            if menu {
                if field == "label" && val == "quota" {
                    patch["menuBarOptions"]["showStatusQuota"] = json!(true);
                }
                if field == "showStatusQuota" && val == true {
                    patch["menuBarOptions"]["label"] = json!("quota");
                }
                patch["menuBarOptions"][field] = val;
            } else {
                patch[field] = val;
            }
        }
        _ => return Err("Run token-usage help settings for settings and their arguments.".into()),
    }
    Ok(desktop_rpc::apply(fields, patch.as_object().unwrap())?)
}

fn text<'a>(strings: (&'a str, &'a str), zh: bool) -> &'a str {
    if zh { strings.1 } else { strings.0 }
}
fn describe(settings: &Value, zh: bool) {
    let val = |k: &str, default: &str| report::safe(settings[k].as_str().unwrap_or(default));
    let status = |active: bool| {
        text(
            if active {
                ("On", "开启")
            } else {
                ("Off", "关闭")
            },
            zh,
        )
    };
    let today = val("theme", "system");
    let menu = &settings["menuBarOptions"];
    println!(
        "{} · {}",
        text(("Language", "语言"), zh),
        val("language", "english")
    );
    println!(
        "{} · {}",
        text(("Provider logos", "提供商图标"), zh),
        val("logoStyle", "official")
    );
    println!(
        "{} · {}",
        text(("App icon", "应用图标"), zh),
        val("appIcon", "light")
    );
    for (surface, key) in [
        ("app", "theme"),
        ("menu", "menuTheme"),
        ("sidebar", "sidebarTheme"),
        ("widgets", "widgetTheme"),
    ] {
        let theme = val(key, &today);
        let material =
            settings["surfaceAppearance"][surface]
                .as_str()
                .unwrap_or(if today == "glass" {
                    "glass"
                } else {
                    "standard"
                });
        println!(
            "{surface} · {} / {}",
            if theme == "glass" { "system" } else { &theme },
            report::safe(material)
        );
    }
    let calendar = settings["calendarMonths"]
        .as_u64()
        .filter(|m| (3..=12).contains(m))
        .unwrap_or(5);
    for (label, months) in [
        (("Overview activity calendar", "概览活动日历"), calendar),
        (
            ("Menu bar activity calendar", "菜单栏活动日历"),
            settings["menuCalendarMonths"].as_u64().unwrap_or(calendar),
        ),
    ] {
        println!(
            "{} · {} {}",
            text(label, zh),
            months,
            text(("months", "个月"), zh)
        );
    }
    for (label, key) in [
        (("Menu bar", "菜单栏"), "showMenuBar"),
        (("Dock", "程序坞"), "showDock"),
        (
            ("Automatic pricing refresh", "自动刷新价格"),
            "refreshPricesAutomatically",
        ),
        (
            ("Automatic updates", "自动更新"),
            "installUpdatesAutomatically",
        ),
    ] {
        println!(
            "{} · {}",
            text(label, zh),
            status(settings[key].as_bool().unwrap_or(true))
        );
    }
    let plan = menu["showPlanQuota"].as_bool().unwrap_or(true);
    for (label, active) in [
        (("Show plans in menu", "在弹出菜单中显示套餐"), plan),
        (
            ("Show quota in menu bar", "在菜单栏显示配额"),
            menu["showStatusQuota"].as_bool().unwrap_or(plan),
        ),
    ] {
        println!("{} · {}", text(label, zh), status(active));
    }
    let ids = |v: &Value, def: &str| {
        v.as_array().map_or_else(
            || def.to_owned(),
            |rows| {
                if rows.is_empty() {
                    text(("None", "无"), zh).into()
                } else {
                    rows.iter()
                        .filter_map(Value::as_str)
                        .map(report::safe)
                        .collect::<Vec<_>>()
                        .join(", ")
                }
            },
        )
    };
    println!(
        "{} · {}",
        text(("Quota labels beside the icon", "图标旁显示配额的 CLI"), zh),
        ids(&menu["statusQuotaProviders"], text(("Default", "默认"), zh))
    );
    println!(
        "{} · {}",
        text(("Menu providers", "菜单栏提供商"), zh),
        ids(&menu["visibleProviders"], text(("All", "全部"), zh))
    );
    let layout = ["label", "density", "menuTab", "order"]
        .map(|k| report::safe(menu[k].as_str().unwrap_or("plans")))
        .join(" / ");
    println!("{} · {layout}", text(("Menu layout", "菜单栏布局"), zh));
    println!(
        "{} · {}",
        text(("Menu token host", "菜单栏 Token 主机"), zh),
        report::safe(menu["tokenHost"].as_str().unwrap_or("all"))
    );
    println!(
        "{} · {}",
        text(("Preferred quota window", "优先显示的配额周期"), zh),
        text(
            if menu["quotaWindowPreference"] == "other" {
                ("Other periods", "其他周期")
            } else {
                ("5 hours", "5 小时")
            },
            zh
        )
    );
    println!(
        "{} · {}",
        text(("Update feed", "更新源"), zh),
        val("updateManifestURL", "GitHub Releases")
    );
    println!(
        "{} · {} {}",
        text(("Live output interval", "实时输出检测间隔"), zh),
        crate::live::interval(settings),
        text(("s", "秒"), zh)
    );
    let configured: crate::store::Settings =
        serde_json::from_value(settings.clone()).unwrap_or_default();
    let order = configured.provider_order().collect::<Vec<_>>();
    println!(
        "{} · {}",
        text(("Provider order", "提供商顺序"), zh),
        order.join(", ")
    );
    for id in order {
        let duration = |field: &str| {
            let Some(s) = desktop_rpc::quotas::polling_seconds(settings, id, field) else {
                return status(false).to_owned();
            };
            let value = if s % 3 == 0 {
                (rust_decimal::Decimal::from(s) / rust_decimal::Decimal::from(60))
                    .normalize()
                    .to_string()
            } else {
                format!("{}\"{:02}", s / 60, s % 60)
            };
            format!("{} {}", value, text(("min", "分钟"), zh))
        };
        println!(
            "{} · {} {} · {} {}",
            providers::title(id),
            text(("Usage", "用量"), zh),
            duration("usageSeconds"),
            text(("Quota", "配额"), zh),
            duration("quotaSeconds")
        );
    }
}

pub fn run(root: &Path, args: &[OsString], native: bool) -> Result<()> {
    let args = args
        .iter()
        .map(|s| s.to_str().ok_or("Settings must be UTF-8 text."))
        .collect::<std::result::Result<Vec<_>, _>>()?;
    if args.is_empty() || args == ["--json"] {
        let saved = state::settings(root)?;
        if args.is_empty() {
            describe(
                &saved,
                serde_json::from_value::<crate::store::Settings>(saved.clone())?.chinese(native),
            );
        } else {
            crate::write_json(std::io::stdout().lock(), &saved)?;
        }
    } else {
        let args: Vec<_> = args.into_iter().filter(|s| *s != "--json").collect();
        let saved = state::change_settings(root, |fields| {
            patch(fields, &args, native).map_err(|e| e.to_string())
        })?;
        println!(
            "{}",
            text(
                ("Settings saved.", "设置已保存。"),
                serde_json::from_value::<crate::store::Settings>(saved)?.chinese(native)
            )
        );
    }
    Ok(())
}

pub fn remote_polling(root: &Path, args: &[OsString], native: bool) -> Result<()> {
    let words = args
        .iter()
        .map(|s| s.to_str().ok_or("Invalid remote settings argument."))
        .collect::<std::result::Result<Vec<_>, _>>()?;
    let mut args = words.into_iter();
    let mut host = None;
    let mut values = vec![];
    let mut json_out = false;
    while let Some(arg) = args.next() {
        match arg {
            "--json" => json_out = true,
            "--host" => host = Some(args.next().ok_or("Choose an SSH host.")?),
            _ if arg.starts_with("--host=") => host = arg.strip_prefix("--host="),
            _ => values.push(arg),
        }
    }
    let mut request = json!({"origin":format!("remote:{}",host.ok_or("Choose an SSH host.")?)});
    match values.as_slice() {
        ["polling", provider, mode, time] => {
            request["provider"] = json!(provider);
            let mode = mode.to_ascii_lowercase();
            if !matches!(mode.as_str(), "usage" | "quota" | "both") {
                return Err("Choose usage, quota or both.".into());
            }
            if mode != "quota" {
                request["usageMinutes"] = json!(time);
            }
            if mode != "usage" {
                request["quotaMinutes"] = json!(time);
            }
        }
        ["live-speed", time] => request["liveMinutes"] = json!(time),
        _ => {
            return Err(
                "Run token-usage help settings for remote polling and live-speed options.".into(),
            );
        }
    };
    let reply = crate::desktop_rpc::hosts::fetch(root, &request, true)?;
    if json_out {
        crate::write_json(std::io::stdout().lock(), &reply)?;
    } else {
        println!(
            "{}",
            text(
                ("Settings saved.", "设置已保存。"),
                store::read::<store::Settings>(root, "settings.json")?.chinese(native)
            )
        );
    }
    Ok(())
}
