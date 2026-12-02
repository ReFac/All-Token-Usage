use chrono::{Datelike, Duration, NaiveDate, Utc, Weekday};
use indexmap::IndexMap;
use regex::Regex;
use serde_json::{Value, json};
use std::sync::LazyLock;

macro_rules! re {
    ($pattern:literal) => {{
        static RE: LazyLock<Regex> = LazyLock::new(|| Regex::new($pattern).unwrap());
        &*RE
    }};
}

type Table = Vec<Vec<String>>;
type Money = Option<serde_json::Number>;

fn dollars(text: &str) -> Vec<serde_json::Number> {
    if text.trim().eq_ignore_ascii_case("free") {
        return vec![0.into()];
    }
    re!(r"\$\s*(\d+(?:\.\d+)?)")
        .captures_iter(text)
        .filter_map(|c| c[1].parse().ok())
        .collect()
}
fn first(text: &str) -> Money {
    dollars(text).into_iter().next()
}

fn entities(page: &str) -> String {
    page.replace("&quot;", "\"")
        .replace("&#34;", "\"")
        .replace("&apos;", "'")
        .replace("&#39;", "'")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&nbsp;", " ")
        .replace("&amp;", "&")
}
fn plain(cell: &str) -> String {
    entities(&re!(r"<[^>]+>").replace_all(cell, " "))
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}
fn html_tables(page: &str) -> Vec<Table> {
    re!(r"(?is)<table\b[^>]*>(.*?)</table>")
        .captures_iter(page)
        .map(|table| {
            re!(r"(?is)<tr\b[^>]*>(.*?)</tr>")
                .captures_iter(&table[1])
                .filter_map(|row| {
                    let cells: Vec<_> = re!(r"(?is)<t[dh]\b[^>]*>(.*?)</t[dh]>")
                        .captures_iter(&row[1])
                        .map(|c| plain(&c[1]))
                        .collect();
                    (!cells.is_empty()).then_some(cells)
                })
                .collect()
        })
        .collect()
}
fn md_tables(page: &str) -> Vec<Table> {
    let mut tables = Vec::new();
    let mut table = Table::new();
    for line in page.lines().chain(std::iter::once("")) {
        let line = line.trim().trim_start_matches('>').trim();
        if let Some(line) = line.strip_prefix('|') {
            let row: Vec<_> = line
                .trim_end_matches('|')
                .split('|')
                .map(|c| c.trim().to_owned())
                .collect();
            if !row
                .iter()
                .all(|c| c.trim_matches(['-', ':', ' ']).is_empty())
            {
                table.push(row);
            }
        } else if !table.is_empty() {
            tables.push(std::mem::take(&mut table));
        }
    }
    tables
}
fn section<'a>(text: &'a str, heading: &str, level: &str) -> Option<&'a str> {
    text.split(level).find_map(|s| {
        let (title, body) = s.split_once('\n')?;
        (title.trim() == heading).then_some(body)
    })
}

struct Rates<'a> {
    vendor: &'a str,
    rows: IndexMap<(String, u64), Value>,
}
impl Rates<'_> {
    fn add(&mut self, model: &str, min: u64, prices: [Money; 5]) -> Option<&mut Value> {
        let [Some(input), Some(output), read, write, long] = prices else {
            return None;
        };
        let name = crate::pricing::model_id(model);
        if name.is_empty() {
            return None;
        }
        let row = self.rows.entry((name.clone(),min)).or_insert_with(|| {
            let mut entry = json!({"vendor": self.vendor, "model": name, "minimumInput": min, "input": input, "output": output});
            for (key, amount) in [("cacheRead",read),("cacheWrite",write),("longCacheWrite",long)] {
                if let Some(value) = amount { entry[key] = Value::Number(value); }
            }
            entry
        });
        Some(row)
    }
    fn sequence(&mut self, name: &str, min: u64, cells: &[String]) {
        self.add(
            name,
            min,
            std::array::from_fn(|i| cells.get(i).and_then(|v| first(v))),
        );
    }
    fn generic(&mut self, tables: &[Table]) {
        let money = |cell: &str| {
            let cell = cell.replace("**", "");
            if cell.trim().eq_ignore_ascii_case("free") {
                return Some(0.into());
            }
            re!(r"(?i)^\s*\$?\s*([0-9]+(?:\.[0-9]+)?)\s*(?:per (?:1m|mtok|million)(?: tokens)?)?\s*$")
                .captures(&cell).and_then(|c| c[1].parse().ok())
        };
        for table in tables {
            let Some((header, rows)) = table.split_first() else {
                continue;
            };
            let header: Vec<_> = header.iter().map(|s| s.to_lowercase()).collect();
            let idx = |f: fn(&str) -> bool| header.iter().position(|s| f(s));
            let (Some(name), Some(input), Some(output)) = (
                idx(|s| s.contains("model") || s == "name"),
                idx(|s| s.contains("input") && !s.contains("cach")),
                idx(|s| s.contains("output")),
            ) else {
                continue;
            };
            let read = idx(|s| {
                s.contains("cach")
                    && (s.contains("read") || s.contains("hit") || s.contains("cached input"))
            });
            let write = idx(|s| s.contains("cach") && s.contains("write"));
            for row in rows {
                let at = |i: Option<usize>| i.and_then(|i| row.get(i)).and_then(|s| money(s));
                if let Some(model) = row.get(name) {
                    self.add(
                        model,
                        0,
                        [at(Some(input)), at(Some(output)), at(read), at(write), None],
                    );
                }
            }
        }
    }
    fn openai(&mut self, page: &str) {
        let bound = re!(r"(?i)Long context:\s*(>=|≥|>)\s*([0-9]+)K\s+input tokens")
            .captures(page)
            .and_then(|c| {
                c[2].parse::<u64>()
                    .ok()?
                    .checked_mul(1000)?
                    .checked_add(u64::from(&c[1] == ">"))
            });
        if let (Some(min), Some(standard)) = (bound, section(page, "Standard pricing data", "### "))
        {
            for table in md_tables(standard) {
                let Some((header, rows)) = table.split_first() else {
                    continue;
                };
                if header.first().is_none_or(|c| c != "Model") {
                    continue;
                }
                for row in rows
                    .iter()
                    .filter(|row| row.len() == header.len() && matches!(row.len(), 4 | 11))
                {
                    let name = row[0].split_whitespace().next().unwrap_or("");
                    self.sequence(name, 0, &row[1..row.len().min(6)]);
                    if row.len() == 11 {
                        self.sequence(name, min, &row[6..]);
                    }
                }
            }
            if let Some(grouped) = section(page, "Grouped Pricing Table data", "### ") {
                for table in md_tables(grouped) {
                    if table.first().is_none_or(|h| {
                        h != &[
                            "Category",
                            "Model",
                            "Input",
                            "Output",
                            "Cached input",
                            "30m write",
                            "12h write",
                        ]
                    }) {
                        continue;
                    }
                    for row in table.iter().skip(1).filter(|row| row.len() == 7) {
                        self.sequence(
                            row[1].split_whitespace().next().unwrap_or(""),
                            if row[1].ends_with("(long context)") {
                                min
                            } else {
                                0
                            },
                            &row[2..],
                        );
                    }
                }
            }
        }
        if self.rows.is_empty() {
            self.openai_html(page);
        }
    }
    fn openai_html(&mut self, page: &str) {
        fn unpack(value: &Value) -> Value {
            let Some(pair) = value.as_array().filter(|p| p.len() == 2 && p[0].is_i64()) else {
                return value.clone();
            };
            match (pair[0].as_i64(), &pair[1]) {
                (Some(0), Value::Object(obj)) => {
                    Value::Object(obj.iter().map(|(k, v)| (k.clone(), unpack(v))).collect())
                }
                (Some(1), Value::Array(list)) => Value::Array(list.iter().map(unpack).collect()),
                (_, item) => item.clone(),
            }
        }
        let mut extract = |table: &Value, writes: bool| {
            for row in table
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(Value::as_array)
                .filter(|r| r.len() >= 4)
            {
                let Some(name) = row[0].as_str().or_else(|| row[0]["label"].as_str()) else {
                    continue;
                };
                let price = |i: usize| {
                    row.get(i)
                        .and_then(|v| v.as_number().cloned().or_else(|| first(v.as_str()?)))
                };
                let min = re!(r"(?i)\(\s*(?:≥|>=)\s*(\d+)K")
                    .captures(name)
                    .and_then(|c| c[1].parse::<u64>().ok()?.checked_mul(1000))
                    .unwrap_or(0);
                self.add(
                    name.split_whitespace().next().unwrap_or(""),
                    min,
                    [
                        price(1),
                        price(if writes { 2 } else { row.len() - 1 }),
                        price(if writes { 3 } else { 2 }),
                        if row.len() >= 5 {
                            price(if writes { 4 } else { 3 })
                        } else {
                            None
                        },
                        if writes { price(5) } else { None },
                    ],
                );
            }
        };
        for attr in re!(r#"\sprops="([^"]+)""#).captures_iter(page) {
            if !attr[1].contains("collapsedLatestRowCount")
                && !attr[1].contains("longContextPrices")
            {
                continue;
            }
            let Ok(raw) =
                serde_json::from_str::<serde_json::Map<String, Value>>(&entities(&attr[1]))
            else {
                continue;
            };
            let props = Value::Object(raw.iter().map(|(k, v)| (k.clone(), unpack(v))).collect());
            if props["tier"] == "standard" {
                extract(&props["rows"], false)
            } else if props["headings"]
                .as_array()
                .is_some_and(|h| h.iter().any(|v| v == "30m write"))
            {
                for g in props["groups"].as_array().into_iter().flatten() {
                    extract(&g["rows"], true);
                }
            }
        }
        if self.rows.is_empty() {
            // Generic HTML pricing fallback may include subsequent Batch or Flex tables.
            if let Some(table) = html_tables(page).into_iter().next() {
                self.generic(&[table]);
            }
        }
    }
    fn google(&mut self, page: &str, now: chrono::DateTime<Utc>) {
        fn effective(raw: &str, now: chrono::DateTime<Utc>) -> Money {
            if re!(r"(?i)^\s*\$[0-9.]+\s+(?:per|/)\s+(?:image|video|audio|second|minute)\b")
                .is_match(raw)
            {
                return None;
            }
            let amounts = dollars(raw);
            if let Some(date) = re!(r"starting ([A-Z][a-z]+ [0-9]{1,2}, 20[0-9]{2})")
                .captures(raw)
                .and_then(|c| NaiveDate::parse_from_str(&c[1], "%B %d, %Y").ok())
            {
                // Published changes start at midnight in Los Angeles. At midnight on the
                // DST transition Sundays the preceding day's offset still applies.
                let sunday = |m, d| {
                    let start = NaiveDate::from_ymd_opt(date.year(), m, d).unwrap();
                    start
                        + Duration::days(i64::from(
                            (7 + Weekday::Sun.num_days_from_monday()
                                - start.weekday().num_days_from_monday())
                                % 7,
                        ))
                };
                let hour = if date > sunday(3, 8) && date <= sunday(11, 1) {
                    7
                } else {
                    8
                };
                if now.naive_utc() >= date.and_hms_opt(hour, 0, 0).unwrap() && amounts.len() > 1 {
                    return Some(amounts[1].clone());
                }
            }
            amounts.into_iter().next()
        }
        for block in entities(page).split("## ") {
            let heading = block.lines().next().unwrap_or("");
            let Some(name) = re!(r#"id="((?:gemini|gemma)-[^"]+)""#).captures(heading) else {
                continue;
            };
            let standard =
                re!(r#"(?s)\{%\s*tab title="Standard"\s*%\}(.*?)\{%\s*/tab\s*%\}"#).captures(block);
            let Some(table) = re!(r"(?s)\{%\s*table\s*%\}(.*?)\{%\s*/table\s*%\}")
                .captures(standard.as_ref().map_or(block, |c| &c[1]))
            else {
                continue;
            };
            if !table[1].contains("per 1M tokens in USD") {
                continue;
            }
            let mut fields = [""; 3];
            for row in re!(r"\n[ \t]*---").split(&table[1]) {
                let parts: Vec<_> = re!(r"(?m)^[ \t]*\* ").split(row).skip(1).collect();
                if parts.len() >= 3 {
                    let key = parts[0].trim().to_lowercase();
                    if let Some(i) = ["input price", "output price", "context caching price"]
                        .iter()
                        .position(|s| key.starts_with(s))
                    {
                        fields[i] = parts.last().unwrap().trim();
                    }
                }
            }
            self.add(
                &name[1],
                0,
                [
                    effective(fields[0], now),
                    effective(fields[1], now),
                    effective(fields[2], now),
                    None,
                    None,
                ],
            );
            if fields[..2].iter().all(|field| field.contains("> 200k")) {
                let extended = |i: usize| dollars(fields[i]).into_iter().nth(1);
                self.add(
                    &name[1],
                    200_001,
                    [
                        extended(0),
                        extended(1),
                        if fields[2].contains("> 200k") {
                            extended(2)
                        } else {
                            effective(fields[2], now)
                        },
                        None,
                        None,
                    ],
                );
            }
        }
    }
    fn deepseek(&mut self, page: &str) {
        let Some(table) = html_tables(page).into_iter().find(|t| {
            t.first()
                .and_then(|r| r.first())
                .is_some_and(|v| v.eq_ignore_ascii_case("model"))
        }) else {
            return;
        };
        let columns = table[0].len() - 1;
        if columns == 0 {
            return;
        }
        let versions = table
            .iter()
            .find(|r| r[0].eq_ignore_ascii_case("model version"));
        let prices = |marker: &str| {
            table
                .iter()
                .filter(|r| {
                    r.len() > columns && r[r.len() - columns - 1].eq_ignore_ascii_case(marker)
                })
                .map(|r| {
                    r[r.len() - columns..]
                        .iter()
                        .map(|s| first(s))
                        .collect::<Option<Vec<_>>>()
                })
                .collect::<Option<Vec<_>>>()
                .filter(|v| v.len() == 3)
        };
        let Some(peak) = prices("peak") else {
            return;
        };
        let off = prices("off-peak");
        let text = plain(page);
        let mut windows = Vec::new();
        if let Some(note) =
            re!(r"(?i)peak hours are\s+([^<.]+?)\s+UTC,\s*Monday through Friday").captures(&text)
        {
            for span in re!(r"(\d\d):(\d\d)\s*[-–—]\s*(\d\d):(\d\d)").captures_iter(&note[1]) {
                let n = |i: usize| span[i].parse::<u16>().unwrap_or(99);
                let (start, end) = (n(1) * 60 + n(2), n(3) * 60 + n(4));
                if start < end && end <= 1440 && n(2) < 60 && n(4) < 60 {
                    windows.push(json!({"start":start,"end":end}));
                }
            }
        }
        for i in 0..columns {
            let first_name = table[0][i + 1].split_whitespace().next().unwrap_or("");
            let mut names = vec![first_name];
            if let Some(version) = versions.and_then(|r| r.get(i + 1)) {
                names.push(version);
            }
            if first_name == "deepseek-flash" && page.contains("deepseek-v4-flash-vision-exp") {
                names.extend(["deepseek-v4-flash", "deepseek-v4-flash-vision-exp"]);
            }
            for name in names
                .into_iter()
                .filter(|s| s.to_lowercase().starts_with("deepseek-"))
            {
                if let Some(row) = self.add(
                    name,
                    0,
                    [
                        Some(peak[1][i].clone()),
                        Some(peak[2][i].clone()),
                        Some(peak[0][i].clone()),
                        None,
                        None,
                    ],
                ) && let Some(off) = &off
                    && !windows.is_empty()
                {
                    row["offPeak"] = json!({"input":off[1][i],"output":off[2][i],"cacheRead":off[0][i],"peakUTC":windows});
                }
            }
        }
    }
}

pub fn parse(vendor: &str, page: &str, as_of: chrono::DateTime<Utc>) -> Vec<Value> {
    let mut rates = Rates {
        vendor,
        rows: IndexMap::new(),
    };
    match vendor {
        "openai" => rates.openai(page),
        "deepseek" => rates.deepseek(page),
        "google" => rates.google(page, as_of),
        "anthropic" => {
            for row in md_tables(page)
                .into_iter()
                .flatten()
                .filter(|r| r.len() == 6 && r[0].starts_with("Claude "))
            {
                let name = row[0].split(" (").next().unwrap();
                let min = re!(r"for prompts over ([0-9,]+) tokens")
                    .captures(&row[0])
                    .and_then(|c| c[1].replace(',', "").parse::<u64>().ok()?.checked_add(1))
                    .unwrap_or(0);
                rates.add(
                    name,
                    min,
                    [
                        first(&row[1]),
                        first(&row[5]),
                        first(&row[4]),
                        first(&row[2]),
                        first(&row[3]),
                    ],
                );
            }
        }
        "xai" => {
            for table in html_tables(page) {
                if !table
                    .first()
                    .is_some_and(|r| r.iter().any(|s| s == "Context" || s == "Short context"))
                {
                    continue;
                }
                for row in table
                    .iter()
                    .filter(|r| r.len() >= 5 && r[0].starts_with("grok-"))
                {
                    let name = row[0].split_whitespace().next().unwrap();
                    rates.add(
                        name,
                        0,
                        [first(&row[2]), first(&row[4]), first(&row[3]), None, None],
                    );
                    if row.len() >= 8
                        && let Some(min) = re!(r"(?i)([0-9]+)\s*k\s+tokens")
                            .captures(&row[0])
                            .and_then(|c| c[1].parse::<u64>().ok()?.checked_mul(1000))
                    {
                        rates.add(
                            name,
                            min,
                            [first(&row[5]), first(&row[7]), first(&row[6]), None, None],
                        );
                    }
                }
            }
        }
        "moonshot" => {
            for row in re!(r"`(kimi-[a-z0-9.\-]+)`\}?\)?,((?:`\$[0-9.]+\s*/\s*MTok`,?){3,5})")
                .captures_iter(page)
            {
                let values = dollars(&row[2]);
                rates.add(&row[1], 0, std::array::from_fn(|i| values.get(i).cloned()));
            }
        }
        "minimax" => {
            if let Some(section) = section(page, "LLM", "## ") {
                let standard = section.split("[tab] Priority").next().unwrap_or("");
                for row in md_tables(standard)
                    .into_iter()
                    .flatten()
                    .filter(|r| r.len() == 4)
                {
                    let Some(name) = re!(r"^\*\*(MiniMax-[A-Za-z0-9.\-]+)\*\*").captures(&row[0])
                    else {
                        continue;
                    };
                    let min = if row[0].contains('>') {
                        let Some(n) =
                            re!(r"(?i)>\s*(\d+)k\s+input")
                                .captures(&row[0])
                                .and_then(|c| {
                                    c[1].parse::<u64>().ok()?.checked_mul(1000)?.checked_add(1)
                                })
                        else {
                            continue;
                        };
                        n
                    } else {
                        0
                    };
                    rates.add(
                        &name[1],
                        min,
                        [
                            dollars(&row[1]).pop(),
                            dollars(&row[2]).pop(),
                            dollars(&row[3]).pop(),
                            None,
                            None,
                        ],
                    );
                }
            }
        }
        "zai" => {
            for row in html_tables(page)
                .into_iter()
                .chain(md_tables(page))
                .flatten()
                .filter(|r| r.len() == 5 && r[0].to_uppercase().starts_with("GLM-"))
            {
                let read = if matches!(row[2].as_str(), "-" | "\\") {
                    first(&row[1])
                } else {
                    first(&row[2])
                };
                rates.add(
                    &row[0],
                    0,
                    [first(&row[1]), first(&row[4]), read, None, None],
                );
            }
        }
        "mimo" => {
            for table in html_tables(page) {
                let mut realtime = false;
                for row in table {
                    if row.len() == 5 {
                        realtime = row[0].to_lowercase().contains("real-time");
                    }
                    if realtime && let [.., models, read, input, output] = row.as_slice() {
                        for name in re!(r"(?i)\bmimo-v[0-9][a-z0-9.\-]+").find_iter(models) {
                            rates.add(
                                name.as_str(),
                                0,
                                [
                                    first(input),
                                    first(output),
                                    first(read),
                                    Some(0.into()),
                                    None,
                                ],
                            );
                        }
                    }
                }
            }
        }
        "muse" => {
            for block in
                re!(r"(?is)<h3\b[^>]*>.*?</h3>(.*?)(<table\b[^>]*>.*?</table>)").captures_iter(page)
            {
                let Some(table) = html_tables(&block[2]).into_iter().next() else {
                    continue;
                };
                if table.len() != 4
                    || table.iter().any(|r| r.len() != 3)
                    || table[1][0] != "Cached input"
                    || table[2][0] != "Input"
                    || table[3][0] != "Output"
                {
                    continue;
                }
                let min = re!(r"(?i)over\s+(\d+)K input tokens")
                    .captures(&table[0][2])
                    .and_then(|c| c[1].parse::<u64>().ok()?.checked_mul(1000)?.checked_add(1));
                for name in re!(r"\bmuse-(?:wonder|spark|ember)-[0-9.]+(?:-contributor)?")
                    .find_iter(&plain(&block[1]))
                {
                    let name = name.as_str().trim_end_matches('.');
                    for i in 1..=2 {
                        if min.is_none() && i != if name.ends_with("-contributor") { 1 } else { 2 }
                        {
                            continue;
                        }
                        rates.add(
                            name,
                            if i == 2 { min.unwrap_or(0) } else { 0 },
                            [
                                first(&table[2][i]),
                                first(&table[3][i]),
                                first(&table[1][i]),
                                None,
                                None,
                            ],
                        );
                    }
                }
            }
        }
        _ => rates.generic(&[html_tables(page), md_tables(page)].concat()),
    }
    if rates.rows.is_empty() && matches!(vendor, "anthropic" | "xai" | "google" | "moonshot") {
        rates.generic(&[html_tables(page), md_tables(page)].concat());
    }
    rates.rows.into_values().collect()
}
