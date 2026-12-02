use super::{calendar, origin};
use crate::pricing::{Catalog, Prices};
use crate::report::{self, Families, Family, Priced, Summary};
use crate::store::{self, Conversation, Inventory, Record, Records, Settings, Stamp, wire_date};
use chrono::{Days, Local, NaiveDate, Utc};
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fs;
use std::path::Path;
use std::time::SystemTime;

type Result<T> = std::result::Result<T, String>;
pub type Counts = BTreeMap<String, BTreeMap<String, usize>>;
type Revision = Option<(u64, SystemTime, u64)>;

fn revision(root: &Path, name: &str) -> Result<Revision> {
    let file = match fs::metadata(root.join(name)) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.to_string()),
    };
    #[cfg(unix)]
    let inode = {
        use std::os::unix::fs::MetadataExt;
        file.ino()
    };
    #[cfg(not(unix))]
    let inode = 0;
    Ok(Some((
        file.len(),
        file.modified().map_err(|error| error.to_string())?,
        inode,
    )))
}

pub(super) fn file_revisions(root: &Path) -> Result<Value> {
    [
        "usage.json",
        "observations.json",
        "prices.json",
        "settings.json",
        "accounts.json",
    ]
    .iter()
    .map(|name| {
        Ok(match revision(root, name)? {
            Some((len, modified, inode)) => json!([
                inode,
                len,
                modified
                    .duration_since(std::time::UNIX_EPOCH)
                    .map_or(0, |d| d.as_nanos() as u64)
            ]),
            None => Value::Null,
        })
    })
    .collect::<Result<Vec<_>>>()
    .map(Value::Array)
}

pub struct Data {
    revisions: [Revision; 4],
    records: Records,
    recent_ids: Vec<String>,
    removed: HashMap<String, HashSet<String>>,
    inventory: Vec<Inventory>,
    prices: Prices,
    settings: Settings,
    config: Value,
    counts: Counts,
    // One result per view bounds memory and avoids repricing on repeat refresh or pagination.
    cached: HashMap<&'static str, (Value, NaiveDate, Value)>,
}
impl Default for Data {
    fn default() -> Self {
        Self {
            revisions: Default::default(),
            records: Default::default(),
            recent_ids: Vec::new(),
            removed: Default::default(),
            inventory: Vec::new(),
            prices: Prices::new(Catalog::default()),
            settings: Settings::default(),
            config: Value::Null,
            counts: Counts::new(),
            cached: HashMap::new(),
        }
    }
}

pub fn setting_months(config: &Value, menu: bool) -> u32 {
    let read = |key: &str| {
        config[key]
            .as_u64()
            .filter(|value| (3..=12).contains(value))
    };
    (menu
        .then(|| read("menuCalendarMonths"))
        .flatten()
        .or_else(|| read("calendarMonths"))
        .unwrap_or(5)) as u32
}

fn field<'a>(params: &'a Value, key: &str, default: &'a str) -> Result<&'a str> {
    match params.get(key) {
        Some(value) => value.as_str().ok_or_else(|| format!("Invalid {key}.")),
        None => Ok(default),
    }
}

fn text<'a>(params: &'a Value, key: &str, maximum: usize, empty: bool) -> Result<Option<&'a str>> {
    match params.get(key) {
        Some(value) if !value.is_null() => value
            .as_str()
            .filter(|s| {
                s.chars().count() <= maximum
                    && (empty || !s.trim().is_empty())
                    && !s.chars().any(char::is_control)
            })
            .map(Some)
            .ok_or_else(|| format!("Invalid {key}.")),
        _ => Ok(None),
    }
}

struct Query<'a> {
    provider: Option<&'a str>,
    host: &'a str,
    period: &'a str,
    lower: Option<Stamp>,
    upper: Option<Stamp>,
    search: String,
    project: Option<&'a str>,
    project_host: &'a str,
}
fn includes(host: &str, origin: Option<&str>) -> bool {
    host == "all"
        || (host == "local" && origin.unwrap_or("").is_empty())
        || host
            .strip_prefix("remote:")
            .is_some_and(|key| Some(key) == origin)
}
impl<'a> Query<'a> {
    fn parse(params: &'a Value, now: Stamp) -> Result<Self> {
        let provider = text(params, "provider", 80, false)?.filter(|value| *value != "all");
        if provider.is_some_and(|value| !crate::providers::ALL.iter().any(|(id, _)| *id == value)) {
            return Err("Invalid provider.".into());
        }
        let host = params
            .get("origin")
            .map(origin)
            .transpose()?
            .unwrap_or("all");
        let period = field(
            params,
            if params.get("period").is_some() {
                "period"
            } else {
                "window"
            },
            "all",
        )?;
        let (lower, upper) = calendar::bounds(period, params, now)?;
        let search = text(params, "search", 512, true)?
            .unwrap_or("")
            .to_lowercase();
        let project = text(params, "project", 4096, true)?;
        let project_host = if project.is_some() {
            params
                .get("projectOrigin")
                .filter(|value| !value.is_null() && value.as_str() != Some(""))
                .map(origin)
                .transpose()?
                .unwrap_or("all")
        } else {
            "all"
        };
        Ok(Self {
            provider,
            host,
            period,
            lower,
            upper,
            search,
            project,
            project_host,
        })
    }

    fn visible(&self, loc: &Conversation, settings: &Settings) -> bool {
        self.provider.is_none_or(|p| p == loc.provider)
            && settings.visible(&loc.provider)
            && includes(self.host, loc.origin.as_deref())
    }

    fn matches(&self, row: &Record, settings: &Settings, search_rows: bool) -> bool {
        let loc = &row.location;
        self.visible(loc, settings)
            && settings.used(&loc.provider, loc.origin.as_deref())
            && self
                .lower
                .is_none_or(|lower| row.stamp.is_some_and(|date| date >= lower))
            && self
                .upper
                .is_none_or(|upper| row.stamp.is_some_and(|date| date < upper))
            && (!search_rows
                || self.search.is_empty()
                || [
                    row.model.as_deref(),
                    loc.project.as_deref(),
                    loc.title.as_deref(),
                    Some(&loc.id),
                    row.agent_id.as_deref(),
                ]
                .into_iter()
                .flatten()
                .any(|value| value.to_lowercase().contains(&self.search)))
    }

    fn project_rows<'r>(
        &self,
        rows: &mut Vec<&'r Record>,
        inventory: &'r [Inventory],
        families: &mut Families<'r>,
    ) {
        let Some(path) = self.project else { return };
        let mut paths = HashMap::new();
        let key = |loc: &'r Conversation| {
            Family::Conversation((&loc.provider, &loc.id, loc.origin.as_deref()))
        };
        for row in inventory {
            if let Some(path) = &row.location.project {
                paths.insert(key(&row.location), path);
            }
        }
        for row in rows.iter() {
            let family = families.family(row);
            if let Some(path) = &row.location.project
                && row.agent_id.is_none()
                && key(&row.location) == family
            {
                paths.entry(family).or_insert(path);
            }
        }
        for row in rows.iter() {
            if let Some(path) = &row.location.project {
                paths.entry(families.family(row)).or_insert(path);
            }
        }
        rows.retain(|row| {
            includes(self.project_host, row.location.origin.as_deref())
                && paths
                    .get(&families.family(row))
                    .map_or("", |path| path.as_str())
                    == path
        })
    }
}

impl Data {
    pub fn update(&mut self, root: &Path) -> Result<()> {
        let next = [
            revision(root, "usage.json")?,
            revision(root, "observations.json")?,
            revision(root, "prices.json")?,
            revision(root, "settings.json")?,
        ];
        if self.config.is_object() && self.revisions == next {
            return Ok(());
        }
        if self.revisions[0] != next[0] {
            self.records = store::read(root, "usage.json").map_err(|error| error.to_string())?;
            let since = Utc::now() - chrono::Duration::minutes(5);
            self.recent_ids = self
                .records
                .iter()
                .filter(|(_, r)| r.stamp.is_some_and(|t| t >= since))
                .map(|(id, _)| id.clone())
                .collect();
            self.counts.clear();
            for row in self.records.values() {
                *self
                    .counts
                    .entry(row.location.origin.clone().unwrap_or_default())
                    .or_default()
                    .entry(row.location.provider.clone())
                    .or_default() += 1;
            }
        }
        if self.revisions[1] != next[1] {
            #[derive(serde::Deserialize, Default)]
            struct ObservationIndex {
                inventory: Option<Vec<Inventory>>,
                #[serde(rename = "hostSettings")]
                hosts: Option<HashMap<String, HostIndex>>,
            }
            #[derive(serde::Deserialize)]
            struct HostIndex {
                sources: Option<HashMap<String, SourceIndex>>,
            }
            #[derive(serde::Deserialize)]
            struct SourceIndex {
                preference: Option<Preference>,
            }
            #[derive(serde::Deserialize)]
            struct Preference {
                mode: Option<String>,
            }
            let index = store::read::<ObservationIndex>(root, "observations.json")
                .map_err(|error| error.to_string())?;
            self.inventory = index.inventory.unwrap_or_default();
            self.removed = index
                .hosts
                .unwrap_or_default()
                .into_iter()
                .map(|(host, row)| {
                    let removed = row
                        .sources
                        .unwrap_or_default()
                        .into_iter()
                        .filter(|(_, source)| {
                            source.preference.as_ref().and_then(|p| p.mode.as_deref())
                                == Some("removed")
                        })
                        .map(|(id, _)| id)
                        .collect();
                    (host, removed)
                })
                .collect();
        }
        if self.revisions[2] != next[2] {
            self.prices =
                Prices::new(store::read(root, "prices.json").map_err(|error| error.to_string())?);
        }
        if self.revisions[3] != next[3] || !self.config.is_object() {
            self.config = crate::state::settings(root).map_err(|error| error.to_string())?;
            self.settings =
                serde_json::from_value(self.config.clone()).map_err(|error| error.to_string())?;
        }
        self.revisions = next;
        self.cached.clear();
        Ok(())
    }

    pub fn removed(&self, host: &str, id: &str) -> bool {
        self.removed
            .get(host)
            .is_some_and(|sources| sources.contains(id))
    }
    pub fn recent(&self) -> impl Iterator<Item = &Record> {
        self.recent_ids.iter().filter_map(|id| self.records.get(id))
    }
    pub fn inventory(&self) -> &[Inventory] {
        &self.inventory
    }
    pub fn settings(&self) -> &Settings {
        &self.settings
    }
    pub fn local_inventory_providers(&self) -> impl Iterator<Item = &str> {
        self.inventory
            .iter()
            .filter(|item| item.location.origin.as_deref().unwrap_or("").is_empty())
            .map(|row| row.location.provider.as_str())
    }

    pub fn export(&self, params: &Value) -> Result<Value> {
        let path = super::sources::absolute_path(params["path"].as_str().ok_or("Choose a file.")?)?;
        let query = Query::parse(params, Utc::now())?;
        let mut rows: Vec<_> = self
            .records
            .values()
            .filter(|r| query.matches(r, &self.settings, true))
            .collect();
        let mut families = Families::new(rows.iter().copied(), &self.inventory);
        query.project_rows(&mut rows, &self.inventory, &mut families);
        let parent = path.parent().ok_or("Choose a file.")?;
        let mut file = tempfile::NamedTempFile::new_in(parent).map_err(|e| e.to_string())?;
        let count =
            crate::write_records(&mut file, rows.into_iter(), false).map_err(|e| e.to_string())?;
        file.persist(path).map_err(|e| e.to_string())?;
        Ok(json!({"count":count}))
    }

    pub fn revision(&self) -> String {
        use std::hash::{DefaultHasher, Hash, Hasher};
        let mut hash = DefaultHasher::new();
        self.revisions.hash(&mut hash);
        hash.finish().to_string()
    }
    pub fn counts(&self) -> &Counts {
        &self.counts
    }
    pub fn config(&self) -> &Value {
        &self.config
    }

    pub fn read(&mut self, action: &'static str, params: &Value) -> Result<Value> {
        let now = Utc::now();
        let today = now.with_timezone(&Local).date_naive();
        let mut key = params.clone();
        if action == "conversations"
            && params["session"].is_null()
            && let Some(fields) = key.as_object_mut()
        {
            for field in ["offset", "limit", "search", "project", "projectOrigin"] {
                fields.remove(field);
            }
        }
        if (action == "tray" || params["period"] == "last24h" || params["window"] == "last24h")
            && let Some(fields) = key.as_object_mut()
        {
            fields.insert(
                "rollingMinute".into(),
                json!(now.timestamp().div_euclid(60)),
            );
        }
        // Keep the full session index separate from a session detail query.
        let slot = if action == "conversations" && !params["session"].is_null() {
            "conversation-detail"
        } else {
            action
        };
        if !self
            .cached
            .get(slot)
            .is_some_and(|(previous, date, _)| previous == &key && *date == today)
        {
            let value = match action {
                "tray" => self.tray(params, now)?,
                "conversations" => self.conversations(params, now)?,
                "trayLabel" => self.token_label(today)?,
                _ => self.analytics(params, now, action == "speed")?,
            };
            self.cached.insert(slot, (key, today, value));
        }
        let result = &self.cached[slot].2;
        if action != "conversations" {
            return Ok(result.clone());
        }
        let query = Query::parse(params, now)?;
        let offset = params
            .get("offset")
            .map(|value| super::integers(value, 0, 1_000_000, "Offset"))
            .transpose()?
            .unwrap_or(0) as usize;
        let limit = params
            .get("limit")
            .map(|value| super::integers(value, 1, 250, "Conversation limit"))
            .transpose()?
            .unwrap_or(100) as usize;
        let mut rows = Vec::new();
        let mut total = 0;
        for item in result.as_array().into_iter().flatten() {
            if query.project.is_some_and(|p| {
                p != item["project"].as_str().unwrap_or("")
                    || !includes(query.project_host, item["origin"].as_str())
            }) {
                continue;
            }
            let matched = query.search.is_empty()
                || ["project", "name", "conversationID", "provider"]
                    .into_iter()
                    .filter_map(|key| item[key].as_str())
                    .chain(
                        item["members"]
                            .as_array()
                            .into_iter()
                            .flatten()
                            .filter_map(Value::as_str),
                    )
                    .any(|v| v.to_lowercase().contains(&query.search));
            if matched {
                if total >= offset && rows.len() < limit {
                    rows.push(item);
                }
                total += 1;
            }
        }
        Ok(json!({"rows": rows, "total": total}))
    }

    fn analytics(&mut self, params: &Value, now: Stamp, speed: bool) -> Result<Value> {
        let today = now.with_timezone(&Local).date_naive();
        let query = Query::parse(params, now)?;
        let sort = field(params, "sort", "tokens")?;
        if !report::MODEL_SORT.contains(&sort) {
            return Err("Invalid model sort.".into());
        }
        let ascending = params
            .get("ascending")
            .filter(|v| !v.is_null())
            .map(|v| super::boolean(v, "sort direction"))
            .transpose()?;
        let adaptive = params
            .get("adaptiveActivity")
            .map(|v| super::boolean(v, "adaptive activity calendar"))
            .transpose()?
            .unwrap_or(false);
        let months = if adaptive {
            12
        } else {
            setting_months(&self.config, false)
        };
        let mut rows: Vec<_> = self
            .records
            .values()
            .filter(|row| query.matches(row, &self.settings, true))
            .collect();
        let options: BTreeSet<_> = rows
            .iter()
            .map(|row| &row.location)
            .chain(
                self.inventory
                    .iter()
                    .map(|row| &row.location)
                    .filter(|loc| query.visible(loc, &self.settings)),
            )
            .filter_map(|loc| {
                Some((
                    loc.project.as_deref().filter(|value| !value.is_empty())?,
                    loc.origin.as_deref().unwrap_or(""),
                ))
            })
            .collect();
        let projects: Vec<_> = options
            .into_iter()
            .map(|(path, origin)| json!({"path":path,"origin":origin}))
            .collect();
        let mut families = Families::new(rows.iter().copied(), &self.inventory);
        query.project_rows(&mut rows, &self.inventory, &mut families);
        if speed {
            return Ok(
                json!({"workspaceProjects":projects,"outputSpeed":crate::speed::recorded(rows,false,true,false)}),
            );
        }
        let entries: Vec<_> = rows
            .iter()
            .map(|row| Priced::new(row, &mut self.prices, false))
            .collect();
        let models: Vec<_> = report::models(&entries, false, sort, ascending)
            .into_iter()
            .map(|model| model.json(false, "models"))
            .collect();
        let providers: Vec<_> = report::overview(&entries, false, self.settings.provider_order())
            .into_iter()
            .map(|row| row.json(false, "overview"))
            .collect();
        let mut groups = BTreeMap::<_, (Summary, HashSet<_>, Option<Stamp>)>::new();
        let mut days = HashSet::new();
        let mut measured = HashSet::new();
        for item in &entries {
            let row = item.event;
            let family = families.family(row);
            if row.tokens.positive() {
                measured.insert(family);
                if let Some(day) = row.stamp {
                    days.insert(day.with_timezone(&Local).date_naive());
                }
            }
            if let Some(project) = row.location.project.as_deref().filter(|p| !p.is_empty()) {
                let group = groups.entry(project).or_default();
                group.0.push(item, false);
                group.1.insert(family);
                group.2 = group.2.max(row.stamp);
            }
        }
        let mut labels: Vec<_> = groups.into_iter().map(|(path,(usage,families,latest))|
            json!({"project":path,"name":path,"usage":usage.json(false),"conversationCount":families.len(),"latest":latest.map(|stamp| wire_date(stamp,false,false))})).collect();
        labels.sort_by(|a, b| {
            b["usage"]["total"]["sum"]
                .as_u64()
                .cmp(&a["usage"]["total"]["sum"].as_u64())
                .then_with(|| {
                    a["project"]
                        .as_str()
                        .unwrap_or("")
                        .to_lowercase()
                        .cmp(&b["project"].as_str().unwrap_or("").to_lowercase())
                })
        });
        let chart = calendar::buckets(
            rows,
            query.lower,
            query.upper,
            query.period,
            months,
            today,
            true,
        );
        Ok(
            json!({"summary":Summary::from(&entries,false).json(false),"models":models,"projects":labels,"providerUsage":providers,
            "conversationCount":measured.len(),"activeDays":days.len(),"daily":chart.daily,"activity":chart.activity,"hourly":chart.hourly,"workspaceProjects":projects}),
        )
    }

    fn conversations(&mut self, params: &Value, now: Stamp) -> Result<Value> {
        let query = Query::parse(params, now)?;
        let session = text(params, "session", 4096, false)?;
        let mut families = Families::new(self.records.values(), &self.inventory);
        let entries: Vec<_> = self
            .records
            .values()
            .filter(|row| {
                query.matches(row, &self.settings, false)
                    && session.is_none_or(|id| families.family(row).id() == id)
            })
            .map(|row| Priced::new(row, &mut self.prices, false))
            .collect();
        let mode = if session.is_some() {
            report::SessionOutput::Detail
        } else {
            report::SessionOutput::List
        };
        let (_, results) = report::sessions(&entries, &self.inventory, &mut families, false, mode);
        Ok(Value::Array(
            results
                .into_iter()
                .map(|row| row.json(false, "sessions"))
                .collect(),
        ))
    }

    fn token_label(&mut self, today: NaiveDate) -> Result<Value> {
        let menu = &self.config["menuBarOptions"];
        let host = menu["tokenHost"].as_str().unwrap_or("all");
        let label = menu["label"].as_str();
        let mut amounts = None::<u128>;
        let mut usage = Summary::default();
        for row in self.records.values() {
            if !includes(host, row.location.origin.as_deref())
                || !self.settings.visible(&row.location.provider)
                || !self
                    .settings
                    .used(&row.location.provider, row.location.origin.as_deref())
            {
                continue;
            }
            if label != Some("spendTotal")
                && row
                    .stamp
                    .is_none_or(|t| t.with_timezone(&Local).date_naive() != today)
            {
                continue;
            }
            if label == Some("tokensToday") {
                if let Some(tokens) = row.tokens.measures()[0] {
                    *amounts.get_or_insert(0) += u128::from(tokens);
                }
            } else {
                usage.push(&Priced::new(row, &mut self.prices, false), false);
            }
        }
        if label == Some("tokensToday") {
            let value = amounts.map(|total| format!("{} Token", separated(&total.to_string())));
            return Ok(json!(value));
        }
        let cost = &usage.json(false)["cost"];
        let value = if cost["pricedEvents"].as_u64().unwrap_or(0) > 0 {
            let amount = format!("{:.2}", cost["estimatedUSD"].as_f64().unwrap_or(0.));
            let (whole, fraction) = amount.split_once('.').unwrap_or((&amount, "00"));
            Some(format!(
                "${}.{}{}",
                separated(whole),
                fraction,
                if cost["unpricedEvents"].as_u64().unwrap_or(0) > 0 {
                    " +"
                } else {
                    ""
                }
            ))
        } else {
            None
        };
        Ok(json!(value))
    }

    fn tray(&mut self, params: &Value, now: Stamp) -> Result<Value> {
        let today = now.with_timezone(&Local).date_naive();
        let menu = &self.config["menuBarOptions"];
        let host = params
            .get("origin")
            .filter(|value| !value.is_null() && value.as_str() != Some(""))
            .or_else(|| menu.get("tokenHost"))
            .map(origin)
            .transpose()?
            .unwrap_or("all");
        let trend = params
            .get("trend")
            .filter(|v| !v.is_null() && v.as_str() != Some(""))
            .or_else(|| menu.get("tokenTrend"))
            .map(|v| {
                super::choice(
                    v,
                    &["day", "last24h", "week", "month", "total"],
                    "tray period",
                )
            })
            .transpose()?
            .unwrap_or("week");
        let rolling_start = now - chrono::Duration::hours(24);
        let mut rolling = Summary::default();
        let rows: Vec<_> = self
            .records
            .values()
            .filter(|row| {
                self.settings.visible(&row.location.provider)
                    && self
                        .settings
                        .used(&row.location.provider, row.location.origin.as_deref())
                    && includes(host, row.location.origin.as_deref())
            })
            .collect();
        let cutoffs = [today, today - Days::new(6), today - Days::new(29)];
        let mut recent = [Summary::default(), Summary::default(), Summary::default()];
        let mut totals = BTreeMap::<NaiveDate, u128>::new();
        let mut counts = BTreeMap::<&str, u128>::new();
        let mut selected = Vec::new();
        let since = match trend {
            "day" => Some(cutoffs[0]),
            "week" => Some(cutoffs[1]),
            "month" => Some(cutoffs[2]),
            _ => None,
        };
        for row in &rows {
            let day = row
                .stamp
                .filter(|date| *date <= now)
                .map(|date| date.with_timezone(&Local).date_naive());
            let total = row.tokens.measures()[0];
            if let Some(day) = day {
                if let Some(value) = total {
                    *totals.entry(day).or_default() += u128::from(value);
                }
                if day >= cutoffs[2] {
                    let item = Priced::new(row, &mut self.prices, false);
                    if row.stamp.is_some_and(|t| t >= rolling_start && t < now) {
                        rolling.push(&item, false);
                    }
                    for (index, cutoff) in cutoffs.iter().enumerate() {
                        if day >= *cutoff {
                            recent[index].push(&item, false);
                        }
                    }
                }
            }
            let included = if trend == "last24h" {
                row.stamp.is_some_and(|t| t >= rolling_start && t < now)
            } else {
                since.is_none_or(|cutoff| day.is_some_and(|day| day >= cutoff))
            };
            if included {
                if trend != "total" {
                    selected.push(*row);
                }
                if let Some(tokens) = total {
                    *counts
                        .entry(row.model.as_deref().unwrap_or("Unknown model"))
                        .or_default() += u128::from(tokens);
                }
            }
        }
        let months = setting_months(&self.config, true);
        let activity = calendar::buckets(rows, None, None, "all", months, today, false).activity;
        let active_days = totals.values().filter(|value| **value > 0).count();
        let bounded = |sum: u128| sum.min(i64::MAX as u128) as u64;
        let points = if let Some(&first) = totals.keys().next().filter(|_| trend == "total") {
            let days = (today - first).num_days().max(0) as u64 + 1;
            let step = days.div_ceil(60).max(1);
            let mut sums = vec![None::<u128>; days.div_ceil(step) as usize];
            for (date, value) in totals {
                *sums[(date - first).num_days() as usize / step as usize].get_or_insert(0) += value;
            }
            sums.into_iter().enumerate().map(|(i,sum)| json!({"date":(first+Days::new(i as u64*step)).to_string(),"total":sum.map(bounded)})).collect()
        } else if trend == "total" {
            vec![]
        } else {
            let period = if trend == "day" { "today" } else { trend };
            let (lower, upper) = calendar::bounds(period, params, now)?;
            let chart = calendar::buckets(
                selected,
                lower,
                upper,
                period,
                months,
                today,
                matches!(trend, "day" | "last24h"),
            );
            if matches!(trend, "day" | "last24h") {
                chart.hourly
            } else {
                chart.daily
            }
        };
        let total: u128 = counts.values().sum();
        let mut models: Vec<_> = counts.into_iter().filter(|(_, value)| *value > 0).collect();
        models.sort_by(|(an, av), (bn, bv)| {
            bv.cmp(av)
                .then_with(|| an.to_lowercase().cmp(&bn.to_lowercase()))
        });
        let models: Vec<_> = models.into_iter().map(|(name,value)| json!({"name":name,"tokens":bounded(value),"share":value as f64 / total as f64})).collect();
        Ok(
            json!({"cards":{"day":recent[0].json(false),"last24h":rolling.json(false),"week":recent[1].json(false),"month":recent[2].json(false)},"trend":points,"models":models,"activity":activity,"activeDays":active_days}),
        )
    }
}

fn separated(digits: &str) -> String {
    let mut output = String::new();
    for (index, byte) in digits.bytes().enumerate() {
        if index > 0 && (digits.len() - index).is_multiple_of(3) {
            output.push(',');
        }
        output.push(char::from(byte));
    }
    output
}
