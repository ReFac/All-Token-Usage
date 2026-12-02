use crate::store::{Tokens, wire_date};
use crate::transcript::{Usage, count, string, timestamp};
use chrono::{Local, NaiveDateTime, TimeZone};
use regex::Regex;
use serde_json::Value;
use std::fs::File;
use std::io::{self, BufRead, BufReader};
use std::path::Path;
use std::sync::LazyLock;

const FINAL: &str = "Final response:";
const LIMIT: usize = 32 * 1024 * 1024;

fn metadata(body: &Value, log_time: Option<&str>) -> Option<Usage> {
    let usage = &body["usage"];
    let id = string(body, "id")?;
    let session = string(&body["conversation"], "id")
        .or_else(|| string(body, "conversation_id"))
        .or_else(|| string(body, "conversation"))
        .unwrap_or_else(|| id.clone());
    let parent =
        string(body, "previous_response_id").filter(|parent| session == id && *parent != id);
    let details = |first, second| {
        usage
            .get(first)
            .filter(|value| value.as_object().is_some_and(|fields| !fields.is_empty()))
            .unwrap_or(&usage[second])
    };
    let input = details("input_tokens_details", "prompt_tokens_details");
    let output = details("output_tokens_details", "completion_tokens_details");
    let time = timestamp(&body["created_at"])
        .or_else(|| timestamp(&body["created"]))
        .or_else(|| {
            let time = log_time?;
            timestamp(&Value::String(time.into())).or_else(|| {
                let local =
                    NaiveDateTime::parse_from_str(&time.replace('T', " "), "%Y-%m-%d %H:%M:%S%.f")
                        .ok()?;
                Local
                    .from_local_datetime(&local)
                    .earliest()
                    .map(|at| wire_date(at.to_utc(), false, false))
            })
        });
    Some(Usage {
        provider: "lmstudio",
        thread: session,
        event: id,
        model: string(body, "model"),
        timestamp: time,
        parent,
        model_vendor: Some("lmstudio".into()),
        reported_cost: Some(0.0),
        tokens: Tokens {
            input: count(usage.get("input_tokens").unwrap_or(&usage["prompt_tokens"])),
            output: count(
                usage
                    .get("output_tokens")
                    .unwrap_or(&usage["completion_tokens"]),
            ),
            total: count(&usage["total_tokens"]),
            cached_input: count(&input["cached_tokens"]),
            cache_write: count(&input["cache_creation_input_tokens"]),
            reasoning: count(&output["reasoning_tokens"]),
        },
        ..Usage::default()
    })
}

#[derive(Default)]
struct Response {
    body: Vec<u8>,
    depth: i32,
    quoted: bool,
    escaped: bool,
}

impl Response {
    fn add(&mut self, line: &str) -> Option<bool> {
        if self.body.len().saturating_add(line.len()) > LIMIT {
            return None;
        }
        for (index, token) in line.bytes().enumerate() {
            if self.quoted {
                if self.escaped {
                    self.escaped = false;
                } else if token == b'\\' {
                    self.escaped = true;
                } else if token == b'"' {
                    self.quoted = false;
                }
            } else {
                match token {
                    b'"' => self.quoted = true,
                    b'{' | b'[' => self.depth += 1,
                    b'}' | b']' => {
                        self.depth -= 1;
                        if self.depth <= 0 {
                            self.body.extend_from_slice(&line.as_bytes()[..=index]);
                            return Some(true);
                        }
                    }
                    _ => {}
                }
            }
        }
        self.body.extend_from_slice(line.as_bytes());
        Some(false)
    }
}

pub fn read(path: &Path) -> io::Result<Vec<Usage>> {
    static HEADER: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"^\[(\d{4}-\d{2}-\d{2}[ T][^\]]+)\](?:\[[^\]]+\])*\s*").unwrap()
    });
    let mut reader = BufReader::with_capacity(128 * 1024, File::open(path)?);
    let mut line = Vec::new();
    let mut rows = Vec::new();
    let mut log_time = None;
    let mut pending: Option<Response> = None;
    loop {
        line.clear();
        if reader.read_until(b'\n', &mut line)? == 0 {
            break;
        }
        let text = String::from_utf8_lossy(&line);
        let mut rest = text.as_ref();
        if let Some(header) = HEADER.captures(rest) {
            log_time = header.get(1).map(|entry| entry.as_str().to_owned());
            rest = &rest[header.get(0).unwrap().end()..];
            pending = None;
        } else if pending.as_ref().is_none_or(|block| !block.quoted)
            && rest.trim_start().starts_with(FINAL)
        {
            pending = None;
        }
        if pending.is_none() {
            let Some(body) = rest.trim_start().strip_prefix(FINAL) else {
                continue;
            };
            rest = body.trim_start();
            pending = Some(Response::default());
        }
        let Some(response) = &mut pending else {
            continue;
        };
        match response.add(rest) {
            Some(false) => {}
            Some(true) => {
                if let Ok(body) = serde_json::from_slice::<Value>(&response.body)
                    && let Some(event) = metadata(&body, log_time.as_deref())
                {
                    crate::extended::push(&mut rows, event);
                }
                pending = None;
            }
            None => pending = None,
        }
    }
    Ok(rows)
}
