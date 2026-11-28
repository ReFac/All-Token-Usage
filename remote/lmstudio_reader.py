"""Read finalized, measured responses from LM Studio's local server transcript."""
import datetime
import json
import re

import token_usage_agent as agent

_HEADER = re.compile(r"^\[(\d{4}-\d{2}-\d{2}[ T][^\]]+)\](?:\[[^\]]+\])*\s*")
_FINAL = "Final response:"
_MAX_RESPONSE_CHARS = 32 * 1024 * 1024


def _log_timestamp(value):
    if not value:
        return None
    try:
        return datetime.datetime.fromisoformat(value.replace("Z", "+00:00")).astimezone().isoformat()
    except ValueError:
        return None


def _record(body, stamp):
    usage = agent.obj(body.get("usage"))
    identity = body.get("id")
    if not isinstance(identity, str) or not identity or not usage:
        return None
    conversation = agent.obj(body.get("conversation")).get("id") or body.get("conversation_id")
    if not isinstance(conversation, str) or not conversation:
        raw = body.get("conversation")
        conversation = raw if isinstance(raw, str) and raw else identity
    parent = body.get("previous_response_id") if conversation == identity else None
    input_fields = agent.obj(usage.get("input_tokens_details") or usage.get("prompt_tokens_details"))
    output_fields = agent.obj(usage.get("output_tokens_details") or usage.get("completion_tokens_details"))
    time = agent.timestamp(body.get("created_at")) or agent.timestamp(body.get("created")) or _log_timestamp(stamp)
    row = agent.record(
        "lmstudio", conversation, identity,
        {"input": usage.get("input_tokens", usage.get("prompt_tokens")),
         "output": usage.get("output_tokens", usage.get("completion_tokens")),
         "total": usage.get("total_tokens"), "cachedInput": input_fields.get("cached_tokens"),
         "cacheWrite": input_fields.get("cache_creation_input_tokens"),
         "reasoning": output_fields.get("reasoning_tokens")},
        model=body.get("model"), time=time, vendor="lmstudio",
        parent_conversation=parent if parent != identity else None,
    )
    if row:
        row["reportedCostUSD"] = 0
    return row


def read(path):
    """Yield complete responses only. A new log entry discards a truncated JSON body."""
    parts = None
    size = 0
    stamp = None
    depth = 0
    quoted = escaped = False
    with path.open(encoding="utf-8", errors="replace") as stream:
        for line in stream:
            header = _HEADER.match(line)
            if header:
                stamp = header[1]
                parts = None
                line = line[header.end():]
            elif parts is None or (not quoted and line.lstrip().startswith(_FINAL)):
                parts = None
                line = line.lstrip()

            if parts is None:
                if not line.startswith(_FINAL):
                    continue
                parts = []
                size = depth = 0
                quoted = escaped = False
                line = line[len(_FINAL):].lstrip()

            size += len(line)
            if size > _MAX_RESPONSE_CHARS:
                parts = None
                continue
            for index, char in enumerate(line):
                if quoted:
                    if escaped:
                        escaped = False
                    elif char == "\\":
                        escaped = True
                    elif char == '"':
                        quoted = False
                elif char == '"':
                    quoted = True
                elif char in "{[":
                    depth += 1
                elif char in "}]":
                    depth -= 1
                    if depth <= 0:
                        parts.append(line[:index + 1])
                        try:
                            body = json.loads("".join(parts))
                        except (ValueError, RecursionError):
                            body = None
                        if isinstance(body, dict) and (row := _record(body, stamp)):
                            yield row
                        parts = None
                        break
            if parts is not None:
                parts.append(line)
