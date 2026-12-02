use crate::store::{Tokens, wire_date};
use crate::transcript::{Rollout, Usage, count, lines, stamp, string, token_sum, valid};
use serde_json::Value;
use std::collections::HashSet;
use std::fs::File;
use std::io::{self, BufReader};
use std::path::Path;

pub fn read(path: &Path, native: bool) -> io::Result<Rollout> {
    let parent = path
        .parent()
        .ok_or_else(|| io::Error::other("No transcript directory."))?;
    let group = parent.parent().and_then(Path::file_name);
    let modern = group.is_some_and(|name| name == "agents");
    let child = group.is_some_and(|name| name == "subagents");
    let session = if modern || child {
        parent
            .parent()
            .and_then(Path::parent)
            .ok_or_else(|| io::Error::other("No session directory."))?
    } else {
        parent
    };
    let identity = session
        .file_name()
        .and_then(|name| name.to_str())
        .filter(|name| !name.is_empty())
        .ok_or_else(|| io::Error::other("No session identity."))?;
    let stream = if modern || child {
        parent
            .file_name()
            .and_then(|name| name.to_str())
            .unwrap_or("main")
    } else {
        "main"
    };
    let state = File::open(session.join("state.json"))
        .ok()
        .and_then(|file| serde_json::from_reader::<_, Value>(BufReader::new(file)).ok())
        .unwrap_or(Value::Null);
    let created = state["forkedFrom"]
        .as_str()
        .filter(|_| modern)
        .and_then(|_| stamp(&state["createdAt"]));
    let title = string(&state, "title");
    let project = string(&state, "cwd");
    let agent = (!matches!(stream, "main" | "root")).then_some(stream.to_owned());
    let mut records = Vec::new();
    let mut seen = HashSet::new();
    let mut object_index = 0;
    lines(path, |line_number, line| {
        object_index += 1;
        let index = if native { object_index } else { line_number };
        let (object, usage, time, vendor, event) = if modern {
            match line["type"].as_str() {
                Some("forked") => {
                    records.clear();
                    return;
                }
                Some("usage.record") => {}
                _ => return,
            }
            let time = stamp(&line["time"]);
            if created
                .zip(time)
                .is_some_and(|(created, time)| time < created)
            {
                return;
            }
            (
                &line,
                &line["usage"],
                time,
                string(&line, "providerID"),
                format!("{stream}:{index}"),
            )
        } else {
            let message = line
                .get("message")
                .filter(|value| value.is_object())
                .unwrap_or(&line);
            if message["type"].as_str() != Some("StatusUpdate") {
                return;
            }
            let payload = &message["payload"];
            let id = string(payload, "message_id").unwrap_or_else(|| index.to_string());
            let time = stamp(line.get("timestamp").unwrap_or(&line["time"]));
            (
                payload,
                &payload["token_usage"],
                time,
                string(payload, "provider"),
                format!("legacy:{stream}:{id}"),
            )
        };
        let keys = if modern {
            ["inputOther", "inputCacheRead", "inputCacheCreation"]
        } else {
            ["input_other", "input_cache_read", "input_cache_creation"]
        };
        let [other, cached_input, cache_write] = keys.map(|key| count(&usage[key]));
        let input = token_sum(&[other, cached_input, cache_write]);
        let output = count(&usage["output"]);
        let tokens = Tokens {
            input,
            output,
            total: token_sum(&[input, output]),
            cached_input,
            cache_write,
            ..Tokens::default()
        };
        if !tokens.positive() || !valid(&tokens) || !modern && !seen.insert(event.clone()) {
            return;
        }
        records.push(Usage {
            provider: "kimi",
            thread: identity.to_owned(),
            event,
            tokens,
            model: string(object, "model"),
            timestamp: time.map(|date| wire_date(date, false, false)),
            title: title.clone(),
            project: project.clone(),
            model_vendor: vendor,
            parent_title: agent.as_ref().and(title.clone()),
            agent: agent.clone(),
            ..Usage::default()
        });
    })?;
    Ok(Rollout {
        records,
        turn: None,
    })
}
