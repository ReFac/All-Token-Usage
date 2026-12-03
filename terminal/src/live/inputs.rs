//! Read only the recent usage needed by a live monitor.
use crate::{
    Result,
    desktop_rpc::analytics::{Revision, revision},
    store::{self, Inventory, Record, Settings},
};
use serde::{
    Deserialize, Deserializer,
    de::{IgnoredAny, MapAccess, Visitor},
};
use serde_json::Value;
use std::{collections::HashMap, fs::File, io::BufReader, path::Path};

pub(crate) fn recent_records(root: &Path, since: i64) -> Result<Vec<Record>> {
    struct Recent(i64);
    impl<'de> Visitor<'de> for Recent {
        type Value = Vec<Record>;

        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("stored usage records")
        }

        fn visit_map<A: MapAccess<'de>>(
            self,
            mut map: A,
        ) -> std::result::Result<Self::Value, A::Error> {
            let mut recent = Vec::new();
            while map.next_key::<IgnoredAny>()?.is_some() {
                let row = map.next_value::<Record>()?;
                if row.stamp.is_some_and(|t| t.timestamp() >= self.0) {
                    recent.push(row);
                }
            }
            Ok(recent)
        }
    }
    let file = match File::open(root.join("usage.json")) {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error.into()),
    };
    let mut decoder = serde_json::Deserializer::from_reader(BufReader::new(file));
    let rows = decoder.deserialize_map(Recent(since))?;
    decoder.end()?;
    Ok(rows)
}

#[derive(Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Observations {
    pub inventory: Option<Vec<Inventory>>,
    pub host_settings: Option<HashMap<String, Host>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Host {
    sources: Option<HashMap<String, Source>>,
    live_speed_seconds: Option<u64>,
    default_live_speed_seconds: Option<u64>,
}

#[derive(Deserialize)]
struct Source {
    preference: Option<Preference>,
}

#[derive(Deserialize)]
struct Preference {
    mode: Option<String>,
}

impl Host {
    pub fn interval(&self) -> Option<u64> {
        self.live_speed_seconds
            .or(self.default_live_speed_seconds)
            .filter(|n| super::INTERVALS.contains(n))
    }

    pub fn removed(&self, id: &str) -> bool {
        self.sources
            .as_ref()
            .and_then(|m| m.get(id))
            .and_then(|s| s.preference.as_ref())
            .and_then(|p| p.mode.as_deref())
            == Some("removed")
    }
}

#[derive(Default)]
pub(super) struct Inputs {
    revisions: [Revision; 3],
    recent: Vec<Record>,
    pub observations: Observations,
    pub settings: Settings,
    pub config: Value,
}

impl Inputs {
    pub fn update(&mut self, root: &Path, since: i64) -> Result<()> {
        let next = [
            revision(root, "usage.json")?,
            revision(root, "observations.json")?,
            revision(root, "settings.json")?,
        ];
        if self.revisions[0] != next[0] {
            self.recent = recent_records(root, since)?;
        }
        self.recent
            .retain(|row| row.stamp.is_some_and(|t| t.timestamp() >= since));
        if self.revisions[1] != next[1] {
            self.observations = store::read(root, "observations.json")?;
        }
        if self.revisions[2] != next[2] || !self.config.is_object() {
            self.config = crate::state::settings(root)?;
            self.settings = serde_json::from_value(self.config.clone())?;
        }
        self.revisions = next;
        Ok(())
    }

    pub fn host(&self, name: &str) -> Option<&Host> {
        self.observations.host_settings.as_ref()?.get(name)
    }

    pub fn recent(&self) -> &[Record] {
        &self.recent
    }
}
