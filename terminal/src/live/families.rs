//! Keep the per-model readings for existing clients and derive conversation totals from the same deltas.
use super::{Periods, SessionKey, display_title, key, window};
use crate::store::Inventory;
use serde_json::{Value, json};
use std::collections::{BTreeSet, HashMap, HashSet, VecDeque};

type Deltas = VecDeque<(i64, Value, u64)>;

#[derive(Default)]
struct Lineage {
    titles: HashMap<SessionKey, String>,
    parents: HashMap<SessionKey, String>,
    roots: HashMap<SessionKey, SessionKey>,
}

impl Lineage {
    fn new(events: &Deltas, quiet: &[Value], inventory: &[Inventory]) -> Self {
        let mut index = Self::default();
        if events.is_empty() {
            return index;
        }
        for item in inventory {
            let row = &item.location;
            let k = (
                row.provider.clone(),
                row.id.clone(),
                row.origin.clone().unwrap_or_default(),
            );
            if let Some(name) = row.title.as_deref().and_then(|s| display_title(s, &row.id)) {
                index.titles.insert(k.clone(), name.to_owned());
            }
            if let Some(parent) = row
                .parent
                .as_deref()
                .filter(|id| !id.is_empty() && *id != row.id)
            {
                index.parents.insert(k, parent.to_owned());
            }
        }
        for row in events.iter().map(|(_, row, _)| row).chain(quiet) {
            let k = key(row);
            if let Some(name) = row["title"].as_str().and_then(|s| display_title(s, &k.1)) {
                index
                    .titles
                    .entry(k.clone())
                    .or_insert_with(|| name.to_owned());
            }
            if let Some(parent) = row["parentConversationID"]
                .as_str()
                .filter(|id| !id.is_empty() && *id != k.1)
            {
                index.parents.insert(k.clone(), parent.to_owned());
                if let Some(title) = row["parentTitle"]
                    .as_str()
                    .and_then(|s| display_title(s, parent))
                {
                    index
                        .titles
                        .entry((k.0, parent.to_owned(), k.2))
                        .or_insert_with(|| title.to_owned());
                }
            }
        }
        index
    }

    fn root(&mut self, k: &SessionKey) -> SessionKey {
        if let Some(root) = self.roots.get(k) {
            return root.clone();
        }
        let mut path = Vec::new();
        let mut positions = HashMap::new();
        let mut current = k.clone();
        let root = loop {
            if let Some(known) = self.roots.get(&current) {
                break known.clone();
            }
            let Some(parent) = self.parents.get(&current) else {
                break current;
            };
            if let Some(start) = positions.insert(current.clone(), path.len()) {
                // Select the same root for every route into a corrupt cycle.
                break path[start..].iter().min().cloned().unwrap_or(current);
            }
            path.push(current.clone());
            current.1.clone_from(parent);
        };
        self.roots
            .extend(path.into_iter().map(|member| (member, root.clone())));
        root
    }

    fn includes(&self, member: &SessionKey, selected: &str) -> bool {
        let mut current = member.clone();
        let mut seen = HashSet::new();
        while current.1 != selected {
            if !seen.insert(current.1.clone()) {
                return false;
            }
            let Some(parent) = self.parents.get(&current) else {
                return false;
            };
            current.1.clone_from(parent);
        }
        true
    }
}

#[derive(Default)]
struct Counts {
    output: u128,
    models: BTreeSet<String>,
}

impl Counts {
    fn add(&mut self, model: &str, amount: u64) {
        self.output += u128::from(amount);
        if !model.is_empty() {
            self.models.insert(model.to_owned());
        }
    }
    fn row(&self, id: &str, title: Option<&String>, window: u64) -> Value {
        let output =
            u64::try_from(self.output).map_or_else(|_| json!(self.output as f64), |n| json!(n));
        json!({"conversationID":id,"title":title,"models":self.models,"output":output,"tokensPerSecond":self.output as f64/window as f64})
    }
}
#[derive(Default)]
struct Family {
    total: Counts,
    members: HashMap<SessionKey, Counts>,
}

pub(super) fn summarize(
    events: &Deltas,
    quiet: &[Value],
    inventory: &[Inventory],
    periods: &Periods,
    selected: Option<&str>,
) -> (Vec<Value>, Vec<Value>, f64) {
    let mut index = Lineage::new(events, quiet, inventory);
    let mut models = HashMap::new();
    for (_, row, delta) in events {
        let k = key(row);
        let model = row["model"].as_str().unwrap_or_default().to_owned();
        let (count, project) = models.entry((k, model)).or_insert((0_u64, None));
        *count = count.saturating_add(*delta);
        if project.is_none() {
            *project = row["project"].as_str();
        }
    }

    let mut sessions = Vec::with_capacity(models.len());
    let mut groups = HashMap::<SessionKey, Family>::new();
    let host_window = |host: &str| window(periods.for_host((!host.is_empty()).then_some(host)));
    for ((k, model), (output, project)) in models {
        if selected.is_some_and(|target| !index.includes(&k, target)) {
            continue;
        }
        let root = index.root(&k);
        let window = host_window(&k.2);
        let rate = output as f64 / window as f64;
        sessions.push(json!({"provider":k.0,"conversationID":k.1,"origin":(!k.2.is_empty()).then_some(&k.2),
            "model":(!model.is_empty()).then_some(&model),"project":project,"parentConversationID":(root!=k).then_some(&root.1),
            "title":index.titles.get(&root),"output":output,"windowSeconds":window,"tokensPerSecond":rate}));
        let family = groups.entry(root).or_default();
        family.total.add(&model, output);
        family.members.entry(k).or_default().add(&model, output);
    }
    sessions.sort_unstable_by(|a, b| {
        b["tokensPerSecond"]
            .as_f64()
            .unwrap_or_default()
            .total_cmp(&a["tokensPerSecond"].as_f64().unwrap_or_default())
            .then_with(|| key(a).cmp(&key(b)))
            .then_with(|| a["model"].as_str().cmp(&b["model"].as_str()))
    });

    let total = sessions
        .iter()
        .filter_map(|row| row["tokensPerSecond"].as_f64())
        .fold(0.0, |sum, rate| sum + rate);
    let mut families: Vec<_> = groups.into_iter().collect();
    families.sort_unstable_by(|(a, x), (b, y)| {
        let rate = |key: &SessionKey, family: &Family| {
            family.total.output as f64 / host_window(&key.2) as f64
        };
        rate(b, y).total_cmp(&rate(a, x)).then_with(|| a.cmp(b))
    });
    let rows = families
        .into_iter()
        .map(|(root, group)| {
            let window = host_window(&root.2);
            let mut members: Vec<_> = group.members.into_iter().collect();
            members.sort_unstable_by(|(a, x), (b, y)| {
                (b == &root)
                    .cmp(&(a == &root))
                    .then_with(|| y.output.cmp(&x.output))
                    .then_with(|| a.cmp(b))
            });
            let mut row = group.total.row(&root.1, index.titles.get(&root), window);
            row["provider"] = json!(root.0);
            row["origin"] = json!((!root.2.is_empty()).then_some(&root.2));
            row["members"] = Value::Array(
                members
                    .into_iter()
                    .map(|(k, counts)| counts.row(&k.1, index.titles.get(&k), window))
                    .collect(),
            );
            row
        })
        .collect();
    (sessions, rows, total)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn family_rates_include_each_contributor_once_and_respect_host_and_provider() {
        let event = |tool, id, parent, origin, model, title, n| {
            (
                0,
                json!({"provider":tool, "conversationID":id, "parentConversationID":parent,
                       "origin":origin, "model":model, "title":title}),
                n,
            )
        };
        let events = VecDeque::from([
            event("codex", "root", None, None, "a", "Main", 60),
            event("codex", "worker", Some("root"), None, "b", "Worker", 90),
            event("codex", "worker", Some("root"), None, "c", "Worker", 30),
            event("codex", "leaf", Some("inactive"), None, "c", "Nested", 60),
            event(
                "codex",
                "worker",
                Some("root"),
                Some("other"),
                "a",
                "Remote",
                30,
            ),
            event("claude", "worker", Some("root"), None, "b", "Other CLI", 15),
        ]);
        let inventory: Vec<Inventory> = serde_json::from_value(json!([
            {"provider":"codex","conversationID":"root","origin":"other","title":"Remote main"}
        ]))
        .unwrap();
        let quiet = [
            json!({"provider":"codex","conversationID":"inactive","parentConversationID":"worker",
                            "title":"Coordinator","tokens":{"output":0}}),
        ];
        let periods = Periods {
            local: 15,
            remote: [("other".into(), 60)].into(),
            includes_local: true,
        };
        let (flat, families, total) = summarize(&events, &quiet, &inventory, &periods, None);
        assert_eq!(flat.len(), 6);
        assert_eq!(families.len(), 3);
        assert_eq!(total, 9.0);
        let main = &families[0];
        assert_eq!(main["title"], "Main");
        assert_eq!(main["tokensPerSecond"], 8.0);
        assert_eq!(main["models"], json!(["a", "b", "c"]));
        let contributors: Vec<_> = main["members"]
            .as_array()
            .unwrap()
            .iter()
            .map(|r| (r["title"].as_str().unwrap(), r["output"].as_u64().unwrap()))
            .collect();
        assert_eq!(
            contributors,
            vec![("Main", 60), ("Worker", 120), ("Nested", 60)]
        );
        let remote = families
            .iter()
            .find(|row| row["origin"] == "other")
            .unwrap();
        assert_eq!(remote["title"], "Remote main");
        assert_eq!(remote["tokensPerSecond"], 0.5);
        assert!(
            families
                .iter()
                .find(|row| row["provider"] == "claude")
                .unwrap()["title"]
                .is_null()
        );
        let (_, selected, rate) =
            summarize(&events, &quiet, &inventory, &periods, Some("inactive"));
        assert_eq!(selected.len(), 1);
        assert_eq!(selected[0]["title"], "Main");
        assert_eq!(selected[0]["members"][0]["title"], "Nested");
        assert_eq!(rate, 2.0);
    }
}
