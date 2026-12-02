use crate::store::Tokens;
use crate::transcript::{Rollout, Usage, count, lines, string, timestamp, token_sum, valid};
use std::collections::HashMap;
use std::io;
use std::path::Path;

pub fn read(path: &Path) -> io::Result<Rollout> {
    let basename = path
        .file_stem()
        .and_then(|name| name.to_str())
        .unwrap_or("");
    let owner = path
        .parent()
        .filter(|parent| parent.file_name().is_some_and(|name| name == "subagents"))
        .filter(|_| basename.starts_with("agent-"))
        .and_then(Path::parent)
        .and_then(Path::file_name)
        .and_then(|name| name.to_str());
    let mut rows: HashMap<_, Usage> = HashMap::new();
    let mut custom = HashMap::new();
    let mut generated = HashMap::new();
    let mut sessions = HashMap::new();
    let mut summaries = Vec::new();
    lines(path, |_, line| {
        let kind = line["type"].as_str();
        let session = string(&line, "sessionId");
        if kind == Some("summary")
            && let Some(title) = string(&line, "summary")
        {
            summaries.push((session.clone(), string(&line, "leafUuid"), title));
        }
        let Some(session) = session else { return };
        if let Some(entry) = string(&line, "uuid") {
            sessions.insert(entry, session.clone());
        }
        match kind {
            Some("custom-title") => {
                if let Some(title) = string(&line, "customTitle") {
                    custom.insert(session, title);
                }
            }
            Some("ai-title") => {
                if let Some(title) = string(&line, "aiTitle") {
                    generated.insert(session, title);
                }
            }
            Some("assistant") => {
                let message = &line["message"];
                let Some(event) = string(message, "id") else {
                    return;
                };
                if message["model"].as_str() == Some("<synthetic>") {
                    return;
                }
                let usage = &message["usage"];
                let input = count(&usage["input_tokens"]);
                let read = count(&usage["cache_read_input_tokens"]);
                let write = count(&usage["cache_creation_input_tokens"]);
                let details = &usage["output_tokens_details"];
                let tokens = Tokens {
                    input: token_sum(&[input, read, write]),
                    output: count(&usage["output_tokens"]),
                    cached_input: read.or(input.map(|_| 0)),
                    cache_write: write.or(input.map(|_| 0)),
                    reasoning: count(&details["reasoning_tokens"])
                        .or_else(|| count(&details["thinking_tokens"])),
                    ..Tokens::default()
                };
                if !tokens.positive() || !valid(&tokens) {
                    return;
                }
                let key = (session.clone(), event.clone());
                if rows
                    .get(&key)
                    .is_some_and(|row| row.tokens.output.unwrap_or(0) > tokens.output.unwrap_or(0))
                {
                    return;
                }
                let parent = owner.filter(|owner| *owner != session).map(str::to_owned);
                let agent =
                    string(&line, "agentId").or_else(|| owner.map(|_| basename[6..].to_owned()));
                rows.insert(
                    key,
                    Usage {
                        provider: "claude",
                        thread: session,
                        event,
                        tokens,
                        model: string(message, "model"),
                        timestamp: timestamp(&line["timestamp"]),
                        project: string(&line, "cwd"),
                        model_vendor: Some("anthropic".into()),
                        parent,
                        agent,
                        cache_write_long: count(
                            &usage["cache_creation"]["ephemeral_1h_input_tokens"],
                        ),
                        ..Usage::default()
                    },
                );
            }
            _ => {}
        }
    })?;
    let file_session = rows
        .keys()
        .any(|(session, _)| session == basename)
        .then_some(basename);
    let summaries: HashMap<_, _> = summaries
        .into_iter()
        .filter_map(|(session, leaf, title)| {
            let session = session
                .or_else(|| leaf.and_then(|leaf| sessions.get(&leaf).cloned()))
                .or_else(|| file_session.map(str::to_owned))?;
            Some((session, title))
        })
        .collect();
    let mut records: Vec<_> = rows.into_values().collect();
    records.sort_unstable_by(|a, b| a.thread.cmp(&b.thread).then_with(|| a.event.cmp(&b.event)));
    for row in &mut records {
        row.title = custom
            .get(&row.thread)
            .or_else(|| generated.get(&row.thread))
            .or_else(|| summaries.get(&row.thread))
            .cloned();
    }
    Ok(Rollout {
        records,
        turn: None,
    })
}
