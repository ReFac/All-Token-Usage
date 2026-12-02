use super::{columns, first, usage};
use crate::transcript::Usage;
use rusqlite::{Connection, Result, types::ValueRef};
use serde_json::{Value, json};
use std::collections::HashSet;
use std::io::Read;

fn fields(
    db: &Connection,
    table: &str,
    required: &[&str],
    optional: &[&str],
) -> Result<Option<String>> {
    let c = columns(db, table)?;
    if !required.iter().all(|name| c.contains(*name)) {
        return Ok(None);
    }
    Ok(Some(
        required
            .iter()
            .map(|s| s.to_string())
            .chain(optional.iter().map(|s| optional_field(&c, s)))
            .collect::<Vec<_>>()
            .join(", "),
    ))
}

fn optional_field(columns: &HashSet<String>, name: &str) -> String {
    if columns.contains(name) {
        name.into()
    } else {
        format!("NULL AS {name}")
    }
}

// SELECT lists are local constants and schema-checked identifiers. Only the listed metadata crosses the SQLite boundary.
fn query(db: &Connection, sql: &str, mut visit: impl FnMut(Value)) -> Result<()> {
    let mut stmt = db.prepare(sql)?;
    let keys: Vec<_> = stmt
        .column_names()
        .iter()
        .map(|key| key.to_string())
        .collect();
    let mut rows = stmt.query([])?;
    while let Some(row) = rows.next()? {
        let mut object = serde_json::Map::with_capacity(keys.len());
        for (idx, key) in keys.iter().enumerate() {
            let value = match row.get_ref(idx)? {
                ValueRef::Null => Value::Null,
                ValueRef::Integer(n) => n.into(),
                ValueRef::Real(n) => json!(n),
                ValueRef::Text(v) | ValueRef::Blob(v) => std::str::from_utf8(v)
                    .ok()
                    .map(Value::from)
                    .unwrap_or_default(),
            };
            object.insert(key.clone(), value);
        }
        visit(Value::Object(object));
    }
    Ok(())
}

fn standard(db: &Connection, name: &'static str, sql: &str, exclusive: bool) -> Result<Vec<Usage>> {
    let mut rows = Vec::new();
    query(db, sql, |v| rows.extend(usage(name, &v, exclusive)))?;
    Ok(rows)
}
fn parse_json(raw: &Value) -> Value {
    raw.as_str()
        .and_then(|s| serde_json::from_str(s).ok())
        .unwrap_or(Value::Null)
}
pub(super) fn read(db: &Connection, name: &'static str) -> Result<Vec<Usage>> {
    match name {
        "hermes" => {
            let Some(f) = fields(
                db,
                "sessions",
                &["id"],
                &[
                    "model",
                    "started_at",
                    "ended_at",
                    "input_tokens",
                    "output_tokens",
                    "cache_read_tokens",
                    "cache_write_tokens",
                    "reasoning_tokens",
                    "cwd",
                ],
            )?
            else {
                return Ok(vec![]);
            };
            standard(db,name,&format!("SELECT id AS session, 'session-usage' AS event, input_tokens AS inp, output_tokens AS out,
               cache_read_tokens AS cached, cache_write_tokens AS written, reasoning_tokens AS reasoning, model,
               coalesce(started_at,ended_at) AS stamp, cwd AS project FROM (SELECT {f} FROM sessions)"),true)
        }
        "goose" => {
            let Some(f) = fields(
                db,
                "sessions",
                &["id"],
                &[
                    "model_config_json",
                    "provider_name",
                    "created_at",
                    "updated_at",
                    "total_tokens",
                    "input_tokens",
                    "output_tokens",
                    "accumulated_total_tokens",
                    "accumulated_input_tokens",
                    "accumulated_output_tokens",
                    "working_dir",
                ],
            )?
            else {
                return Ok(vec![]);
            };
            let mut rows = Vec::new();
            query(db, &format!("SELECT {f} FROM sessions"), |row| {
                let model = parse_json(&row["model_config_json"]);
                let counts = ["input_tokens", "output_tokens", "total_tokens"].map(|field| {
                    let n = &row[format!("accumulated_{field}")];
                    if crate::transcript::count(n).is_some_and(|v| v > 0) {
                        n
                    } else {
                        &row[field]
                    }
                });
                rows.extend(usage(name,&json!({"session":row["id"],"event":"session-usage","model":first(&model,&["model_name","model"]),
                    "stamp":first(&row,&["created_at","updated_at"]), "project":row["working_dir"],"vendor":row["provider_name"],
                    "inp":counts[0],"out":counts[1],"total":counts[2]}),false));
            })?;
            Ok(rows)
        }
        "qoder" | "qoder-cn" => {
            let Some(f) = fields(
                db,
                "chat_message",
                &["id", "session_id", "role", "token_info"],
                &["model_info", "gmt_create"],
            )?
            else {
                return Ok(vec![]);
            };
            let mut rows = Vec::new();
            query(
                db,
                &format!(
                    "SELECT {f} FROM chat_message WHERE role='assistant' AND token_info IS NOT NULL"
                ),
                |row| {
                    let info = parse_json(&row["token_info"]);
                    let model = parse_json(&row["model_info"]);
                    rows.extend(usage(name,&json!({"session":row["session_id"],"event":row["id"],"inp":info["prompt_tokens"],"out":info["completion_tokens"],
                    "cached":info["cached_tokens"],"model":first(&model,&["model_key","modelKey"]), "stamp":row["gmt_create"]}),false));
                },
            )?;
            Ok(rows)
        }
        "claude-science" => {
            let Some(f) = fields(
                db,
                "frames",
                &["id"],
                &[
                    "input_tokens",
                    "output_tokens",
                    "cache_read_tokens",
                    "cache_write_tokens",
                    "aux_input_tokens",
                    "aux_output_tokens",
                    "aux_cache_read_tokens",
                    "aux_cache_write_tokens",
                    "model",
                    "parent_frame_id",
                    "created_at",
                    "updated_at",
                    "completed_at",
                ],
            )?
            else {
                return Ok(vec![]);
            };
            let mut rows = Vec::new();
            query(db, &format!("SELECT {f} FROM frames"), |row| {
                for (prefix, event, model) in [
                    ("", "frame", &row["model"]),
                    ("aux_", "auxiliary", &Value::Null),
                ] {
                    let [inp, out, cached, written] = [
                        "input_tokens",
                        "output_tokens",
                        "cache_read_tokens",
                        "cache_write_tokens",
                    ]
                    .map(|s| &row[format!("{prefix}{s}")]);
                    rows.extend(usage(name,&json!({"session":row["id"],"event":event,"inp":inp,"out":out,"cached":cached,"written":written,"model":model,
                        "parent":row["parent_frame_id"],"stamp":first(&row,&["completed_at","updated_at","created_at"])}),false));
                }
            })?;
            Ok(rows)
        }
        "opensquilla" => squilla(db),
        "copilot" => copilot(db),
        "zed" => zed(db),
        "unsloth" => unsloth(db),
        "anythingllm" => anything(db),
        "devin" => devin(db),
        "kiro" => kiro(db),
        _ => Err(rusqlite::Error::InvalidQuery),
    }
}

fn squilla(db: &Connection) -> Result<Vec<Usage>> {
    let e = columns(db, "usage_events")?;
    let i = columns(db, "usage_event_items")?;
    if !["event_id", "completed_at_ms", "status"]
        .iter()
        .all(|k| e.contains(*k))
        || !["event_id", "ordinal"].iter().all(|k| i.contains(*k))
    {
        return Ok(vec![]);
    }
    let candidates = ["session_id", "conversation_id", "thread_id"];
    let Some(session) = candidates
        .iter()
        .find(|k| e.contains(**k))
        .map(|k| format!("e.{k}"))
        .or_else(|| {
            candidates
                .iter()
                .find(|k| i.contains(**k))
                .map(|k| format!("i.{k}"))
        })
    else {
        return Ok(vec![]);
    };
    let a = columns(db, "usage_attribution_owners")?;
    let (parent, join) = if session == "e.session_id"
        && e.contains("session_epoch")
        && ["session_id", "session_epoch", "parent_session_id"]
            .iter()
            .all(|k| a.contains(*k))
    {
        (
            "a.parent_session_id",
            "LEFT JOIN usage_attribution_owners a ON a.session_id=e.session_id AND a.session_epoch=e.session_epoch",
        )
    } else {
        ("NULL", "")
    };
    let ef = |k| {
        if e.contains(k) {
            format!("e.{k}")
        } else {
            "NULL".into()
        }
    };
    let item = |k| {
        if i.contains(k) {
            format!("i.{k}")
        } else {
            "NULL".into()
        }
    };
    let [model, vendor, inp, out, cached, written, reasoning, total] = [
        "model",
        "provider",
        "input_tokens",
        "output_tokens",
        "cache_read_tokens",
        "cache_write_tokens",
        "reasoning_tokens",
        "total_tokens",
    ]
    .map(item);
    let event_model = ef("model");
    standard(db,"opensquilla",&format!("SELECT {session} AS session,e.event_id||':'||i.ordinal AS event,e.completed_at_ms AS stamp,
        coalesce({model},{event_model}) AS model,{vendor} AS vendor,{parent} AS parent,{inp} AS inp,{out} AS out,{cached} AS cached,{written} AS written,{reasoning} AS reasoning,{total} AS total
        FROM usage_events e JOIN usage_event_items i ON i.event_id=e.event_id {join} WHERE e.status='finalized' AND e.completed_at_ms IS NOT NULL"),false)
}

fn copilot(db: &Connection) -> Result<Vec<Usage>> {
    let mut rows = Vec::new();
    if let Some(f) = fields(
        db,
        "assistant_usage_events",
        &["id", "session_id"],
        &[
            "model",
            "input_tokens",
            "output_tokens",
            "cache_read_tokens",
            "cache_write_tokens",
            "reasoning_tokens",
            "created_at",
            "request_id",
        ],
    )? {
        let exact=standard(db,"copilot",&format!("SELECT session_id AS session,'request:'||coalesce(nullif(request_id,''),id) AS event,input_tokens AS inp,
            output_tokens AS out,cache_read_tokens AS cached,cache_write_tokens AS written,reasoning_tokens AS reasoning,model,created_at AS stamp FROM (SELECT {f} FROM assistant_usage_events)"),false)?;
        rows.extend(exact.into_iter().map(|row| Usage {
            source: Some("copilot-session-store"),
            ..row
        }));
    }
    if let Some(f) = fields(
        db,
        "sessions",
        &["id"],
        &[
            "session_type",
            "provider_id",
            "created_at",
            "updated_at",
            "total_input_tokens",
            "total_output_tokens",
            "total_cached_tokens",
            "total_reasoning_tokens",
        ],
    )? {
        query(db, &format!("SELECT {f} FROM sessions"), |row| {
            if ["session_type", "provider_id"].iter().any(|key| {
                let raw = row[key].as_str().unwrap_or("").to_ascii_lowercase();
                matches!(raw.as_str(), "cli" | "copilot-cli")
                    || ["vscode", "extension", "otel"]
                        .iter()
                        .any(|s| raw.contains(s))
            }) {
                return;
            }
            if let Some(mut row) = usage(
                "copilot",
                &json!({"session":row["id"],"event":"legacy-session-usage","inp":row["total_input_tokens"],"out":row["total_output_tokens"],
                "cached":row["total_cached_tokens"],"reasoning":row["total_reasoning_tokens"],"stamp":first(&row,&["created_at","updated_at"])}),
                false,
            ) {
                row.source = Some("copilot-legacy");
                rows.push(row);
            }
        })?;
    }
    Ok(rows)
}

fn zed(db: &Connection) -> Result<Vec<Usage>> {
    #[derive(Default, serde::Deserialize)]
    #[serde(default)]
    struct Thread {
        imported: Value,
        model: Value,
        request_token_usage: Value,
        cumulative_token_usage: Value,
    }
    let Some(f) = fields(
        db,
        "threads",
        &["id", "data"],
        &["data_type", "created_at", "updated_at"],
    )?
    else {
        return Ok(vec![]);
    };
    let mut result = Vec::new();
    let mut stmt = db.prepare(&format!("SELECT {f} FROM threads"))?;
    let mut cursor = stmt.query([])?;
    const CAP: u64 = 64 * 1024 * 1024;
    while let Some(row) = cursor.next()? {
        let blob = row.get_ref(1)?;
        let bytes = match blob {
            ValueRef::Blob(b) | ValueRef::Text(b) => b,
            _ => continue,
        };
        if bytes.len() > CAP as usize {
            continue;
        }
        let decompressed;
        let data = if matches!(blob, ValueRef::Blob(_))
            && (row.get::<_, Option<String>>(2)?.as_deref() == Some("zstd")
                || bytes.starts_with(&[0x28, 0xb5, 0x2f, 0xfd]))
        {
            let decoder = zstd::Decoder::new(bytes).map_err(|_| rusqlite::Error::InvalidQuery)?;
            let mut out = Vec::new();
            decoder
                .take(CAP + 1)
                .read_to_end(&mut out)
                .map_err(|_| rusqlite::Error::InvalidQuery)?;
            if out.len() > CAP as usize {
                return Err(rusqlite::Error::InvalidQuery);
            }
            decompressed = out;
            &decompressed
        } else {
            bytes
        };
        let Ok(thread) = serde_json::from_slice::<Thread>(data) else {
            continue;
        };
        if thread.imported == true {
            continue;
        }
        let scalar = |idx| -> Result<Value> {
            Ok(match row.get_ref(idx)? {
                ValueRef::Integer(n) => n.into(),
                ValueRef::Real(n) => json!(n),
                ValueRef::Text(s) => std::str::from_utf8(s).ok().into(),
                _ => Value::Null,
            })
        };
        let session = scalar(0)?;
        let created = scalar(3)?;
        let updated = scalar(4)?;
        let start = result.len();
        let add = |result: &mut Vec<Usage>, event: String, data: &Value| {
            let model = data["model"]
                .as_object()
                .filter(|m| !m.is_empty())
                .map(|_| &data["model"])
                .unwrap_or(&thread.model);
            let stamp = first(data, &["timestamp", "created_at"]);
            result.extend(usage("zed",&json!({"session":session,"event":event,"inp":data["input_tokens"],"out":data["output_tokens"],
                "cached":data["cache_read_input_tokens"],"written":data["cache_creation_input_tokens"],"model":model["model"],"vendor":model["provider"],
                "stamp": if !stamp.is_null(){stamp} else if !created.is_null(){&created} else {&updated}}),true))
        };
        match &thread.request_token_usage {
            Value::Array(arr) => {
                for (key, val) in arr.iter().enumerate() {
                    add(&mut result, format!("request:{key}"), val);
                }
            }
            Value::Object(obj) => {
                for (key, val) in obj {
                    add(&mut result, format!("request:{key}"), val);
                }
            }
            _ => {}
        }
        if result.len() == start {
            add(
                &mut result,
                "thread-usage".into(),
                &thread.cumulative_token_usage,
            );
        }
    }
    Ok(result)
}

fn unsloth(db: &Connection) -> Result<Vec<Usage>> {
    let cols = columns(db, "chat_messages")?;
    let threads = columns(db, "chat_threads")?;
    let mut result = Vec::new();
    if ["id", "thread_id", "role", "metadata_json", "created_at"]
        .iter()
        .all(|k| cols.contains(*k))
    {
        let (fallback, join) = if ["id", "model_id"].iter().all(|k| threads.contains(*k)) {
            (
                "t.model_id",
                "LEFT JOIN chat_threads AS t ON t.id=m.thread_id",
            )
        } else {
            ("NULL", "")
        };
        result=standard(db,"unsloth",&format!("SELECT m.id AS event,m.thread_id AS session,m.created_at AS stamp,
          coalesce(nullif(json_extract(m.metadata_json,'$.responseDetails.responseModelId'),''),nullif(json_extract(m.metadata_json,'$.contextUsage.modelId'),''),{fallback}) AS model,
          json_extract(m.metadata_json,'$.responseDetails.providerType') AS vendor,
          json_extract(m.metadata_json,'$.contextUsage.promptTokens') AS inp,json_extract(m.metadata_json,'$.contextUsage.completionTokens') AS out,
          json_extract(m.metadata_json,'$.contextUsage.cachedTokens') AS cached,json_extract(m.metadata_json,'$.contextUsage.cacheWriteTokens') AS written,
          json_extract(m.metadata_json,'$.contextUsage.reasoningTokens') AS reasoning,json_extract(m.metadata_json,'$.contextUsage.totalTokens') AS total
          FROM chat_messages m {join} WHERE m.role='assistant' AND json_valid(m.metadata_json)"),false)?;
    }
    let api = columns(db, "api_usage_events")?;
    if let Some(session) = ["conversation_id", "session_id", "thread_id"]
        .into_iter()
        .find(|k| api.contains(*k))
        && let Some(f) = fields(
            db,
            "api_usage_events",
            &["id", session],
            &[
                "model",
                "prompt_tokens",
                "completion_tokens",
                "total_tokens",
                "created_at",
            ],
        )?
    {
        result.extend(standard(db,"unsloth",&format!("SELECT {session} AS session,'api:'||id AS event,model,'local' AS vendor,
          prompt_tokens AS inp,completion_tokens AS out,total_tokens AS total,created_at AS stamp FROM (SELECT {f} FROM api_usage_events)"),false)?);
    }
    Ok(result)
}

fn anything(db: &Connection) -> Result<Vec<Usage>> {
    let c = columns(db, "workspace_chats")?;
    if !c.contains("id") || !c.contains("response") {
        return Ok(vec![]);
    }
    let col = |k| if c.contains(k) { k } else { "NULL" };
    let (thread, legacy, ws, created, updated) = (
        col("thread_id"),
        col("threadId"),
        col("workspaceId"),
        col("createdAt"),
        col("lastUpdatedAt"),
    );
    standard(db,"anythingllm",&format!("SELECT coalesce('thread:'||coalesce(nullif({thread},''),{legacy}),'workspace:'||{ws}) AS session,id AS event,
      coalesce({created},{updated}) AS stamp,json_extract(response,'$.metrics.prompt_tokens') AS inp,json_extract(response,'$.metrics.completion_tokens') AS out,
      json_extract(response,'$.metrics.total_tokens') AS total,json_extract(response,'$.metrics.model') AS model FROM workspace_chats
      WHERE json_valid(response) AND json_type(response,'$.metrics')='object'"),false)
}

fn devin(db: &Connection) -> Result<Vec<Usage>> {
    let c = columns(db, "message_nodes")?;
    if !c.contains("session_id") || !c.contains("chat_message") {
        return Ok(vec![]);
    }
    let s = columns(db, "sessions")?;
    let joined = s.contains("id");
    let join = if joined {
        "LEFT JOIN sessions s ON s.id=n.session_id"
    } else {
        ""
    };
    let created = if joined && s.contains("created_at") {
        "s.created_at"
    } else {
        "NULL"
    };
    let project = if joined && s.contains("working_directory") {
        "s.working_directory"
    } else {
        "NULL"
    };
    let mut result = Vec::new();
    let mut seen = HashSet::new();
    query(db,&format!("SELECT n.session_id AS session,{project} AS project,json_extract(n.chat_message,'$.metadata.request_id') AS event,
      json_extract(n.chat_message,'$.metadata.generation_model') AS model,
      coalesce(nullif(json_extract(n.chat_message,'$.metadata.started_generation_at'),''),json_extract(n.chat_message,'$.metadata.created_at')) AS stamp,
      json_extract(n.chat_message,'$.metadata.metrics.input_tokens') AS inp,json_extract(n.chat_message,'$.metadata.metrics.output_tokens') AS out,
      json_extract(n.chat_message,'$.metadata.metrics.cache_read_tokens') AS cached,json_extract(n.chat_message,'$.metadata.metrics.cache_creation_tokens') AS written
      FROM message_nodes n {join} WHERE json_valid(n.chat_message) AND json_extract(n.chat_message,'$.role')='assistant' ORDER BY {created} IS NULL,{created},n.session_id"),|v| {
        if let Some(row)=usage("devin",&v,true) && row.tokens.input.is_some() && row.tokens.output.is_some() && row.timestamp.is_some() && seen.insert(row.event.clone()) {
            result.push(row);
        }
    })?;
    Ok(result)
}

fn kiro(db: &Connection) -> Result<Vec<Usage>> {
    let tokens = columns(db, "tokens_generated")?;
    let mut result = Vec::new();
    if let Some(session) = [
        "conversation_id",
        "session_id",
        "conversationId",
        "sessionId",
    ]
    .into_iter()
    .find(|k| tokens.contains(*k))
        && let Some(f) = fields(
            db,
            "tokens_generated",
            &["id", session],
            &[
                "model",
                "provider",
                "tokens_prompt",
                "tokens_generated",
                "timestamp",
            ],
        )?
    {
        result = standard(
            db,
            "kiro",
            &format!(
                "SELECT {session} AS session,id AS event,model,provider AS vendor,tokens_prompt AS inp,tokens_generated AS out,timestamp AS stamp FROM (SELECT {f} FROM tokens_generated)"
            ),
            false,
        )?;
    }
    let c = columns(db, "conversations_v2")?;
    if c.contains("conversation_id") && c.contains("value") {
        result.extend(standard(db,"kiro","SELECT c.conversation_id AS session,
           coalesce(nullif(json_extract(r.value,'$.request_id'),''),json_extract(r.value,'$.message_id')) AS event,
           coalesce(nullif(json_extract(r.value,'$.model_id'),''),json_extract(c.value,'$.model_info.model_id')) AS model,
           json_extract(r.value,'$.input_token_count') AS inp,json_extract(r.value,'$.output_token_count') AS out,
           json_extract(r.value,'$.request_start_timestamp_ms') AS stamp
           FROM conversations_v2 c,json_each(CASE WHEN json_valid(c.value) THEN c.value ELSE '{}' END,'$.user_turn_metadata.requests') AS r WHERE r.type='object'",false)?);
    }
    for row in &mut result {
        row.model = super::interchange::kiro_model(row.model.take());
    }
    Ok(result)
}
