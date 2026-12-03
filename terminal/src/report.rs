use crate::pricing::Prices;
use crate::providers;
use crate::store::{Conversation, Inventory, Record, Stamp, wire_date};
use rust_decimal::{Decimal, RoundingStrategy};
use serde::Serialize;
use serde_json::{Value, json};
use std::cmp::Ordering;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

const MAX_COUNT: u64 = i64::MAX as u64;
const METRICS: [&str; 8] = [
    "tokens",
    "input",
    "output",
    "cacheHit",
    "cacheMiss",
    "cacheWrite",
    "cacheTokens",
    "reasoning",
];
pub const MODEL_SORT: &[&str] = &[
    "tokens",
    "input",
    "output",
    "cacheHit",
    "cacheMiss",
    "cacheWrite",
    "cacheTokens",
    "reasoning",
    "cost",
    "cacheHitRate",
    "events",
    "recent",
    "name",
];

pub type ConversationKey<'a> = (&'a str, &'a str, Option<&'a str>);

fn key(location: &Conversation) -> ConversationKey<'_> {
    (&location.provider, &location.id, location.origin.as_deref())
}

#[derive(Default)]
pub struct Families<'a> {
    parents: HashMap<ConversationKey<'a>, ConversationKey<'a>>,
    roots: HashMap<ConversationKey<'a>, ConversationKey<'a>>,
}

impl<'a> Families<'a> {
    pub fn new(records: impl IntoIterator<Item = &'a Record>, inventory: &'a [Inventory]) -> Self {
        let parents = inventory
            .iter()
            .map(|row| &row.location)
            .chain(records.into_iter().map(|row| &row.location))
            .filter_map(|row| {
                let parent = row.parent.as_deref().filter(|parent| *parent != row.id)?;
                Some((key(row), (&*row.provider, parent, row.origin.as_deref())))
            })
            .collect();
        Self {
            parents,
            roots: HashMap::new(),
        }
    }

    fn root(&mut self, key: ConversationKey<'a>) -> ConversationKey<'a> {
        if let Some(root) = self.roots.get(&key) {
            return *root;
        }
        let mut current = key;
        let mut visited = HashSet::new();
        while let Some(parent) = self.parents.get(&current) {
            if !visited.insert(current) {
                current = *visited.iter().min().unwrap_or(&key);
                break;
            }
            current = *parent;
            if let Some(root) = self.roots.get(&current) {
                current = *root;
                break;
            }
        }
        self.roots
            .extend(visited.into_iter().map(|member| (member, current)));
        self.roots.insert(key, current);
        current
    }

    pub fn family(&mut self, row: &'a Record) -> Family<'a> {
        let location = key(&row.location);
        if row.is_automatic_review == Some(true) && !self.parents.contains_key(&location) {
            Family::Reviews(
                location.0,
                row.location.project.as_deref().unwrap_or(""),
                location.2,
            )
        } else {
            Family::Conversation(self.root(location))
        }
    }
}

#[derive(Clone, Copy, Eq, Hash, Ord, PartialEq, PartialOrd)]
pub enum Family<'a> {
    Conversation(ConversationKey<'a>),
    Reviews(&'a str, &'a str, Option<&'a str>),
}

impl Family<'_> {
    pub fn id(&self) -> std::borrow::Cow<'_, str> {
        match self {
            Self::Conversation((_, id, _)) => (*id).into(),
            Self::Reviews(_, project, _) => format!("unlinked-reviews:{project}").into(),
        }
    }
}

#[derive(Clone, Copy, Default, Serialize)]
#[serde(rename_all = "camelCase")]
struct Count {
    sum: u64,
    known_events: usize,
    missing_events: usize,
    overflowed: bool,
}

impl Count {
    fn add(&mut self, value: Option<u64>, native: bool) {
        let Some(value) = value else {
            self.missing_events += 1;
            return;
        };
        self.known_events += 1;
        if let Some(sum) = self.sum.checked_add(value).filter(|sum| *sum <= MAX_COUNT) {
            self.sum = sum;
        } else {
            self.overflowed = true;
            if !native {
                self.sum = MAX_COUNT;
            }
        }
    }

    fn measured(self) -> Option<u64> {
        (self.known_events > 0 && !self.overflowed).then_some(self.sum)
    }
}

#[derive(Default, Serialize)]
#[serde(rename_all = "camelCase")]
struct Cost {
    #[serde(rename = "estimatedUSD", with = "rust_decimal::serde::float")]
    estimated_usd: Decimal,
    priced_events: usize,
    unpriced_events: usize,
}

#[derive(Default)]
pub struct Summary {
    counts: [Count; 8],
    cost: Cost,
    count: usize,
    rate_events: usize,
    inputs: u128,
    hits: u128,
}

pub struct Priced<'a> {
    pub event: &'a Record,
    amount: Option<Decimal>,
}

impl<'a> Priced<'a> {
    pub fn new(event: &'a Record, prices: &mut Prices, native: bool) -> Self {
        Self {
            event,
            amount: prices.estimate(event, native),
        }
    }
}

impl Summary {
    pub(crate) fn push(&mut self, entry: &Priced<'_>, native: bool) {
        let token = &entry.event.tokens;
        for (index, (target, mut value)) in self.counts.iter_mut().zip(token.measures()).enumerate()
        {
            if native && matches!(index, 0 | 6) && value.is_some_and(|value| value > MAX_COUNT) {
                value = None;
            }
            target.add(value, native);
        }
        if let Some(sum) = entry
            .amount
            .and_then(|amount| self.cost.estimated_usd.checked_add(amount))
        {
            self.cost.estimated_usd = sum;
            self.cost.priced_events += 1;
        } else {
            self.cost.unpriced_events += 1;
        }
        if let (Some(input), Some(hit)) = (token.input, token.cached_input)
            && hit <= input
        {
            self.inputs += u128::from(input);
            self.hits += u128::from(hit);
            self.rate_events += 1;
        }
        self.count += 1;
    }

    pub(crate) fn from<'a>(
        entries: impl IntoIterator<Item = &'a Priced<'a>>,
        native: bool,
    ) -> Self {
        let mut summary = Self::default();
        for entry in entries {
            summary.push(entry, native);
        }
        summary
    }

    fn rate(&self) -> Option<f64> {
        (self.inputs > 0 && self.inputs <= u128::from(MAX_COUNT))
            .then(|| self.hits as f64 / self.inputs as f64)
    }

    pub(crate) fn formatted_cost(&self) -> Option<String> {
        (self.cost.priced_events > 0).then(|| usd(self.cost.estimated_usd))
    }

    pub(crate) fn json(&self, native: bool) -> Value {
        let mut result = json!({
            "eventCount": self.count, "cost": self.cost, "cacheHitRateEvents": self.rate_events,
        });
        for (key, count) in METRICS.into_iter().zip(self.counts) {
            result[if key == "tokens" { "total" } else { key }] = json!(count);
        }
        if self.rate().is_some() || !native {
            result["cacheHitRate"] = json!(self.rate());
        }
        result
    }

    fn compare(&self, other: &Self, metric: &str, ascending: bool) -> Ordering {
        match metric {
            "cost" => order(
                (self.cost.priced_events > 0).then_some(self.cost.estimated_usd),
                (other.cost.priced_events > 0).then_some(other.cost.estimated_usd),
                ascending,
            ),
            "cacheHitRate" => order(self.rate(), other.rate(), ascending),
            "events" => order(Some(self.count), Some(other.count), ascending),
            _ => {
                let index = METRICS
                    .iter()
                    .position(|field| *field == metric)
                    .unwrap_or(0);
                order(
                    self.counts[index].measured(),
                    other.counts[index].measured(),
                    ascending,
                )
            }
        }
    }
}

// Missing values stay last whichever direction was requested.
fn order<T: PartialOrd>(first: Option<T>, second: Option<T>, ascending: bool) -> Ordering {
    match (first, second) {
        (Some(a), Some(b)) => {
            let compared = a.partial_cmp(&b).unwrap_or(Ordering::Equal);
            if ascending {
                compared
            } else {
                compared.reverse()
            }
        }
        (Some(_), None) => Ordering::Less,
        (None, Some(_)) => Ordering::Greater,
        (None, None) => Ordering::Equal,
    }
}

#[derive(Default)]
pub struct Row<'a> {
    name: Option<&'a str>,
    provider: &'a str,
    vendor: Option<&'a str>,
    family: Option<Family<'a>>,
    source: Option<&'a str>,
    project: Option<&'a str>,
    latest: Option<Stamp>,
    usage: Summary,
    members: Vec<&'a str>,
    models: Vec<Row<'a>>,
    model_names: Option<Vec<&'a str>>,
    member_details: Option<Vec<(&'a str, &'a str, Summary)>>,
}

impl<'a> Row<'a> {
    fn name(&self) -> &str {
        self.name.unwrap_or("Unknown model")
    }

    pub fn json(&self, native: bool, kind: &str) -> Value {
        let mut row = json!({"name": self.name(), "provider": self.provider, "usage": self.usage.json(native)});
        let mut optional = |name: &str, value: Option<&str>| {
            if value.is_some() || !native {
                row[name] = json!(value);
            }
        };
        if kind == "models" {
            optional("modelVendor", self.vendor);
        }
        if let Some(family) = self.family {
            let origin = match family {
                Family::Conversation((_, _, host)) | Family::Reviews(_, _, host) => host,
            };
            optional("origin", origin);
            optional("source", self.source);
            optional("project", self.project);
        }
        if kind != "overview" && (self.latest.is_some() || !native) {
            row["latest"] = json!(self.latest.map(|date| wire_date(date, native, false)));
        }
        if let Some(family) = self.family {
            row["conversationID"] = json!(family.id());
            row["members"] = json!(self.members);
            if let Some(names) = &self.model_names {
                row["modelNames"] = json!(names);
            }
            if let Some(details) = &self.member_details {
                row["memberDetails"] = json!(details.iter().map(|(id,name,usage)| json!({"id":id,"name":name,"usage":usage.json(native)})).collect::<Vec<_>>());
            }
            row["models"] = Value::Array(
                self.models
                    .iter()
                    .map(|model| model.json(native, "models"))
                    .collect(),
            );
        }
        row
    }
}

pub fn models<'a>(
    events: impl IntoIterator<Item = &'a Priced<'a>>,
    native: bool,
    metric: &str,
    ascending: Option<bool>,
) -> Vec<Row<'a>> {
    let mut rows = BTreeMap::new();
    for entry in events {
        let record = entry.event;
        let model = record.model.as_deref();
        let id = (
            model,
            &*record.location.provider,
            record.model_vendor.as_deref(),
        );
        let row = rows.entry(id).or_insert_with(|| Row {
            name: id.0,
            provider: id.1,
            vendor: id.2,
            ..Row::default()
        });
        row.latest = row.latest.max(record.stamp);
        row.usage.push(entry, native);
    }
    let mut rows: Vec<_> = rows.into_values().collect();
    let ascending = ascending.unwrap_or(metric == "name");
    rows.sort_by(|a, b| match metric {
        "name" => order(
            a.name.map(str::to_lowercase),
            b.name.map(str::to_lowercase),
            ascending,
        ),
        "recent" => order(a.latest, b.latest, ascending),
        _ => a.usage.compare(&b.usage, metric, ascending),
    });
    rows
}

pub fn overview<'a>(
    events: &'a [Priced<'a>],
    native: bool,
    order: impl Iterator<Item = &'a str>,
) -> Vec<Row<'a>> {
    let mut by_provider = HashMap::<&str, Summary>::new();
    for entry in events {
        by_provider
            .entry(&entry.event.location.provider)
            .or_default()
            .push(entry, native);
    }
    order
        .filter_map(|id| {
            Some(Row {
                name: Some(providers::title(id)),
                provider: id,
                usage: by_provider.remove(id)?,
                ..Row::default()
            })
        })
        .collect()
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum SessionOutput {
    Terminal,
    List,
    Detail,
}

pub fn sessions<'a>(
    events: &'a [Priced<'a>],
    inventory: &'a [Inventory],
    families: &mut Families<'a>,
    native: bool,
    mode: SessionOutput,
) -> (Summary, Vec<Row<'a>>) {
    let mut metadata = BTreeMap::<_, Vec<_>>::new();
    for entry in inventory {
        metadata
            .entry(families.root(key(&entry.location)))
            .or_default()
            .push(entry);
    }
    let mut grouped = BTreeMap::<_, Vec<_>>::new();
    for entry in events {
        grouped
            .entry(families.family(entry.event))
            .or_default()
            .push(entry);
    }
    let mut rows = Vec::new();
    let mut summary = Summary::default();
    for (family, entries) in grouped {
        let id = family.id();
        let member = |event: &'a Record| event.agent_id.as_deref().unwrap_or(&event.location.id);
        let measured: BTreeSet<_> = entries
            .iter()
            .filter(|entry| entry.event.tokens.positive())
            .map(|entry| member(entry.event))
            .collect();
        if measured.is_empty() {
            continue;
        }
        let (provider, related): (_, &[&Inventory]) = match family {
            Family::Conversation(location) => (
                location.0,
                metadata.get(&location).map_or(&[], Vec::as_slice),
            ),
            Family::Reviews(provider, _, _) => (provider, &[]),
        };
        let parent = related
            .iter()
            .find(|entry| entry.location.id == id.as_ref())
            .map(|row| &row.location);
        let main = entries
            .iter()
            .map(|entry| entry.event)
            .filter(|event| event.location.id == id.as_ref() && event.agent_id.is_none())
            .max_by_key(|event| {
                event
                    .location
                    .title
                    .as_deref()
                    .is_some_and(|name| !name.is_empty())
            });
        let mut kept: Vec<_> = entries
            .into_iter()
            .filter(|entry| measured.contains(member(entry.event)))
            .collect();
        kept.sort_by_key(|entry| std::cmp::Reverse(entry.event.stamp));
        let first = kept[0].event;
        let latest_inventory = related
            .iter()
            .filter(|entry| measured.contains(entry.location.id.as_str()))
            .filter_map(|row| row.stamp)
            .max();
        let name = parent
            .and_then(|row| row.title.as_deref())
            .filter(|value| !value.is_empty())
            .or_else(|| {
                main.and_then(|row| row.location.title.as_deref())
                    .filter(|value| !value.is_empty())
            })
            .or_else(|| {
                kept.iter().find_map(|entry| {
                    entry
                        .event
                        .parent_title
                        .as_deref()
                        .filter(|name| !name.is_empty())
                })
            })
            .or_else(|| matches!(family, Family::Reviews(..)).then_some("Automatic reviews"))
            .or(match family {
                Family::Conversation((_, id, _)) => Some(id),
                _ => None,
            });
        let mut members: Vec<_> = measured
            .iter()
            .copied()
            .filter(|member| *member != id.as_ref())
            .collect();
        if let Some(member) = measured.get(id.as_ref()) {
            members.insert(0, *member);
        }
        for entry in &kept {
            summary.push(entry, native);
        }
        let model_names = (mode == SessionOutput::List).then(|| {
            let mut seen = HashSet::new();
            kept.iter()
                .filter_map(|item| item.event.model.as_deref())
                .filter(|name| seen.insert(*name))
                .collect()
        });
        let member_details = (mode == SessionOutput::Detail).then(|| {
            let mut metrics = HashMap::<_, (Option<&str>, Summary)>::new();
            for item in &kept {
                let (name, usage) = metrics.entry(member(item.event)).or_default();
                if name.is_none() {
                    *name = item
                        .event
                        .location
                        .title
                        .as_deref()
                        .filter(|title| !title.is_empty());
                }
                usage.push(item, native);
            }
            members
                .iter()
                .filter_map(|id| {
                    metrics
                        .remove(id)
                        .map(|(name, usage)| (*id, name.unwrap_or(id), usage))
                })
                .collect()
        });
        rows.push(Row {
            model_names,
            member_details,
            name,
            provider,
            family: Some(family),
            members,
            source: parent.and_then(|row| row.source.as_deref()).or_else(|| {
                kept.iter()
                    .find_map(|entry| entry.event.location.source.as_deref())
            }),
            project: parent
                .and_then(|row| row.project.as_deref())
                .or_else(|| main.and_then(|row| row.location.project.as_deref()))
                .or_else(|| {
                    kept.iter()
                        .find_map(|entry| entry.event.location.project.as_deref())
                }),
            latest: latest_inventory.max(first.stamp),
            usage: Summary::from(kept.iter().copied(), native),
            models: if mode != SessionOutput::List {
                models(kept.iter().copied(), native, "tokens", None)
            } else {
                Vec::new()
            },
            ..Row::default()
        });
    }
    rows.sort_by(|a, b| {
        b.latest.cmp(&a.latest).then_with(|| {
            a.family
                .as_ref()
                .map(Family::id)
                .cmp(&b.family.as_ref().map(Family::id))
        })
    });
    (summary, rows)
}

pub fn build<'a>(
    kind: &str,
    events: &'a [Priced<'a>],
    inventory: &'a [Inventory],
    families: &mut Families<'a>,
    native: bool,
    settings: &'a crate::store::Settings,
    sort: (&str, Option<bool>),
) -> (Summary, Vec<Row<'a>>) {
    if kind == "sessions" {
        return sessions(events, inventory, families, native, SessionOutput::Terminal);
    }
    let rows = if kind == "models" {
        models(events, native, sort.0, sort.1)
    } else {
        overview(events, native, settings.provider_order())
    };
    (Summary::from(events, native), rows)
}

pub fn json(kind: &str, summary: &Summary, rows: &[Row<'_>], native: bool) -> Value {
    json!({
        "summary": summary.json(native),
        "rows": rows.iter().map(|row| row.json(native, kind)).collect::<Vec<_>>(),
    })
}

pub fn safe(text: &str) -> String {
    text.chars()
        .map(|c| {
            if c.is_control() || matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}') {
                ' '
            } else {
                c
            }
        })
        .collect()
}

pub fn grouped(number: u64) -> String {
    grouped_digits(&number.to_string())
}

fn grouped_digits(digits: &str) -> String {
    let mut text = String::new();
    for (i, digit) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i).is_multiple_of(3) {
            text.push(',');
        }
        text.push(digit);
    }
    text
}

pub(crate) fn usd(amount: Decimal) -> String {
    let rounded = amount.round_dp_with_strategy(2, RoundingStrategy::MidpointAwayFromZero);
    let digits = format!("{:.2}", rounded.abs());
    let (whole, fraction) = digits.split_once('.').unwrap_or((&digits, "00"));
    let sign = if rounded < Decimal::ZERO { "-" } else { "" };
    format!("{sign}${}.{}", grouped_digits(whole), fraction)
}

fn metric_name(column: &str, zh: bool) -> &str {
    let labels = [
        ("tokens", "Tokens", "Token"),
        ("input", "Input", "输入"),
        ("output", "Output", "输出"),
        ("cacheHit", "Cache hit", "缓存命中"),
        ("cacheMiss", "Cache miss", "未命中缓存"),
        ("cacheWrite", "Cache write", "缓存写入"),
        ("cacheTokens", "Cache tokens", "缓存 Token"),
        ("reasoning", "Reasoning", "推理"),
        ("cost", "Estimated cost", "预估成本"),
        ("events", "Requests", "请求"),
        ("cacheHitRate", "Cache hit rate", "缓存命中率"),
        ("name", "Model", "模型"),
        ("recent", "Last used", "最近使用"),
    ];
    labels
        .iter()
        .find(|(id, _, _)| *id == column)
        .map_or(column, |(_, en, cn)| if zh { cn } else { en })
}

fn metric(summary: &Summary, column: &str, zh: bool) -> Option<String> {
    let unavailable = "—";
    let value = match column {
        "name" | "recent" => return None,
        "cost" => summary
            .formatted_cost()
            .unwrap_or_else(|| unavailable.to_owned()),
        "cacheHitRate" => summary.rate().map_or_else(
            || unavailable.to_owned(),
            |rate| {
                format!(
                    "{:.2}%{}",
                    rate * 100.0,
                    if summary.rate_events < summary.count {
                        " +"
                    } else {
                        ""
                    }
                )
            },
        ),
        "events" => grouped(summary.count as u64),
        _ => {
            let count = summary.counts[METRICS.iter().position(|field| *field == column)?];
            count.measured().map_or_else(
                || unavailable.to_owned(),
                |amount| {
                    format!(
                        "{}{}",
                        grouped(amount),
                        if count.missing_events > 0 { " +" } else { "" }
                    )
                },
            )
        }
    };
    Some(format!("{} {value}", metric_name(column, zh)))
}

fn print_row(row: &Row<'_>, indent: &str, columns: &[&str], custom: bool, native: bool, zh: bool) {
    let name = if row.name.is_none() && zh {
        "未知模型".to_owned()
    } else {
        safe(row.name())
    };
    if custom {
        let text = columns
            .iter()
            .filter_map(|column| match *column {
                "name" => {
                    let details = [
                        Some(name.as_str()),
                        Some(providers::title(row.provider)),
                        row.vendor,
                    ]
                    .into_iter()
                    .flatten()
                    .map(safe)
                    .collect::<Vec<_>>()
                    .join(" / ");
                    Some(format!("{} {details}", metric_name(column, zh)))
                }
                "recent" => Some(format!(
                    "{} {}",
                    metric_name(column, zh),
                    row.latest
                        .map_or_else(|| "—".to_owned(), |date| wire_date(date, native, false))
                )),
                _ => metric(&row.usage, column, zh),
            })
            .collect::<Vec<_>>()
            .join(" · ");
        println!("{indent}{text}");
        return;
    }

    let origin = row.family.and_then(|family| match family {
        Family::Conversation((_, _, host)) | Family::Reviews(_, _, host) => host,
    });
    let tool = (native && row.name != Some(providers::title(row.provider)))
        .then(|| providers::title(row.provider));
    let source = match row.source {
        Some("ide") => Some("IDE"),
        Some("cli") => Some("CLI"),
        other => other,
    };
    let title = [Some(name.as_str()), tool, source, origin, row.vendor]
        .into_iter()
        .flatten()
        .map(safe)
        .collect::<Vec<_>>()
        .join(" · ");
    println!("{indent}{title}");
    if let Some(family) = &row.family {
        let id = family.id();
        let details = [Some(id.as_ref()), row.project]
            .into_iter()
            .flatten()
            .map(safe)
            .collect::<Vec<_>>()
            .join(" · ");
        println!("{indent}  {details}");
        let children = row
            .members
            .iter()
            .filter(|member| **member != id.as_ref())
            .map(|member| safe(member))
            .collect::<Vec<_>>();
        if !children.is_empty() {
            println!(
                "{indent}  {} · {}",
                if zh { "子代理 ID" } else { "Agent IDs" },
                children.join(", ")
            );
        }
    }
    println!(
        "{indent}  {}",
        columns
            .iter()
            .filter_map(|id| metric(&row.usage, id, zh))
            .collect::<Vec<_>>()
            .join(" · ")
    );
    for model in &row.models {
        print_row(model, &format!("{indent}  "), columns, false, native, zh);
    }
}

pub fn print(
    kind: &str,
    summary: &Summary,
    rows: &[Row<'_>],
    native: bool,
    zh: bool,
    configured: Option<&[String]>,
) {
    let title = match (kind, zh) {
        ("models", false) => "Model usage",
        ("models", true) => "模型用量",
        ("sessions", false) => "Conversation usage",
        ("sessions", true) => "对话用量",
        (_, false) => "Usage overview",
        (_, true) => "用量概览",
    };
    println!("{title}");
    let mut seen = HashSet::new();
    let selected: Vec<_> = configured
        .iter()
        .copied()
        .flatten()
        .map(String::as_str)
        .filter(|id| MODEL_SORT.contains(id) && seen.insert(*id))
        .collect();
    let custom = kind == "models" && !selected.is_empty();
    let mut default = vec![
        "tokens",
        "input",
        "output",
        "cacheHit",
        "cacheMiss",
        "cacheWrite",
        "cacheTokens",
        "reasoning",
        "cacheHitRate",
        "cost",
    ];
    if native {
        default.push("events");
    }
    let columns = if custom { &selected } else { &default };
    let line = columns
        .iter()
        .filter_map(|id| metric(summary, id, zh))
        .collect::<Vec<_>>()
        .join(" · ");
    if !line.is_empty() {
        println!("{line}");
    }
    if native && rows.is_empty() {
        println!(
            "{}",
            if zh {
                "暂无符合筛选条件的用量记录。"
            } else {
                "No usage records match this view."
            }
        );
    }
    for row in rows {
        print_row(row, "  ", columns, custom, native, zh);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn usd_displays_two_decimals_without_changing_the_raw_cost() {
        let amount = Decimal::new(1234505, 3);
        let summary = Summary {
            cost: Cost {
                estimated_usd: amount,
                priced_events: 1,
                unpriced_events: 1,
            },
            ..Default::default()
        };
        assert_eq!(summary.formatted_cost().as_deref(), Some("$1,234.51"));
        assert_eq!(usd(Decimal::ONE), "$1.00");
        assert_eq!(
            metric(&Summary::default(), "cost", false).as_deref(),
            Some("Estimated cost —")
        );
        assert_eq!(summary.json(false)["cost"]["estimatedUSD"], 1234.505);
    }
}
