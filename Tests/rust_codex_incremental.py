"""Isolated Codex refresh checks; --baseline adds a 650,000-event timing run."""

import argparse
from contextlib import closing
from datetime import datetime, timedelta, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import statistics
import subprocess
import sys
import tempfile
import time


def event(key, timestamp, output):
    return {
        "type": "token_usage_record",
        "timestamp": timestamp.isoformat(),
        "payload": {"response_id": key, "usage": {"input_tokens": 11, "output_tokens": output}},
    }


def lines(rows):
    return "".join(json.dumps(row, separators=(",", ":")) + "\n" for row in rows).encode()


def write_log(path, session, date, entries):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(lines([{"type": "session_meta", "payload": {"id": session}}])
                     + lines(event(key, date, output) for key, output in entries))
    stamp = date.timestamp()
    os.utime(path, times=(stamp, stamp))


def zstd_raw(contents):
    """A minimal Zstandard frame using one raw block, without Python package dependencies."""
    assert len(contents) < 256
    return (b"\x28\xb5\x2f\xfd\x20" + bytes([len(contents)])
            + ((len(contents) << 3) | 1).to_bytes(3, "little") + contents)


class Fixture:
    def __init__(self, binary, root, current=None):
        self.binary, self.root = binary, root
        self.state = root / "state"
        self.state.mkdir(parents=True)
        self.codex = root / "codex"
        self.usage = self.state / "usage.json"
        self.current = current or datetime.now(timezone.utc)
        self.env = {**os.environ, "HOME": str(root), "USERPROFILE": str(root),
                    "CFFIXED_USER_HOME": str(root), "CODEX_HOME": str(self.codex),
                    "TOKEN_USAGE_DATA_DIR": str(self.state), "TOKEN_USAGE_SKIP_MANAGED": "1"}
        (self.state / "settings.json").write_text(json.dumps({"refreshPricesAutomatically": False}))

    def log(self, key, date):
        return self.codex / "sessions" / date.strftime("%Y/%m/%d") / f"rollout-{key}.jsonl"

    def refresh(self, force=False, timed=False, expect_error=False):
        params = {"kind": "usage", "provider": "codex", "origin": "local", "force": force, "pricing": False}
        command = [self.binary, "__desktop-rpc"]
        if timed:
            command = ["/usr/bin/time", "-l" if sys.platform == "darwin" else "-v", *command]
        start = time.monotonic()
        result = subprocess.run(command, env=self.env, text=True, capture_output=True, check=True, timeout=180,
                                input=json.dumps({"id": 1, "method": "refresh", "params": params}) + "\n")
        elapsed = time.monotonic() - start
        reply = json.loads(result.stdout)
        assert reply["id"] == 1 and ("error" in reply) == expect_error, reply
        if timed:
            if sys.platform == "darwin":
                rss = int(re.search(r"(\d+)\s+maximum resident set size", result.stderr)[1])
                cpu = sum(float(m) for m in re.findall(r"([\d.]+) (?:user|sys)", result.stderr))
            else:
                rss = int(re.search(r"Maximum resident set size \(kbytes\): (\d+)", result.stderr)[1]) * 1024
                cpu = sum(float(m) for m in re.findall(r"(?:User|System) time \(seconds\): ([\d.]+)", result.stderr))
            return round(elapsed, 3), round(cpu, 3), round(rss / (1024 * 1024), 1)
        return reply

    def rows(self):
        return list(json.loads(self.usage.read_text()).values())

    def tokens(self):
        return {(row["conversationID"], row["eventID"]): row["tokens"]["output"] for row in self.rows()}

    def entries(self):
        return self.usage.read_bytes().count(b'"eventID":') if self.usage.exists() else 0

    def expire_sweep(self, key, seconds):
        cursor = self.state / "codex-scan-v1.json"
        state = json.loads(cursor.read_text())
        assert len(state["local"]) == 1
        root = next(iter(state["local"].values()))
        assert root[key] is not None and root["files"]
        root[key] -= seconds
        cursor.write_text(json.dumps(state))


def verify(binary, root):
    fixture = Fixture(binary, root)
    active = fixture.log("active", fixture.current)
    warm_date = fixture.current - timedelta(days=18)
    warm = fixture.log("warm", warm_date)
    frozen = fixture.current - timedelta(days=45)
    archived = fixture.codex / "archived_sessions" / "rollout-frozen.jsonl"
    write_log(active, "active", fixture.current, [("original", 10)])
    write_log(warm, "warm", warm_date, [("recent-history", 15)])
    write_log(archived, "frozen", frozen, [("old", 20)])
    fixture.refresh()
    expected = {("active", "response:original"): 10, ("warm", "response:recent-history"): 15,
                ("frozen", "response:old"): 20}
    assert fixture.tokens() == expected
    history = fixture.usage.stat()
    fixture.refresh()
    assert fixture.usage.stat().st_mtime_ns == history.st_mtime_ns
    assert fixture.tokens() == expected

    # Keep the byte size and logical mtime identical. Some clocks report two rapid edits in one tick.
    before = active.stat()
    contents = active.read_bytes()
    active.write_bytes(contents.replace(b'"output_tokens":10', b'"output_tokens":12'))
    os.utime(active, ns=(before.st_atime_ns, before.st_mtime_ns))
    assert active.stat().st_size == before.st_size and active.stat().st_mtime_ns == before.st_mtime_ns
    fixture.refresh()
    expected[("active", "response:original")] = 12
    assert fixture.tokens() == expected

    # Preserve old mtimes, as extraction or restore tools often do.
    write_log(warm, "warm", warm_date + timedelta(seconds=5), [("recent-history", 16)])
    write_log(archived, "frozen", frozen + timedelta(seconds=5), [("old", 21)])
    fixture.refresh()
    assert fixture.tokens() == expected
    selected = json.loads(subprocess.check_output([binary, "settings", "--json"], env=fixture.env))
    interval = selected["defaultPollingSeconds"]
    fixture.expire_sweep("warmAt", 4 * interval + 1)
    fixture.refresh()
    expected[("warm", "response:recent-history")] = 16
    assert fixture.tokens() == expected
    fixture.expire_sweep("coldAt", 96 * interval + 1)
    fixture.refresh()
    expected[("frozen", "response:old")] = 21
    assert fixture.tokens() == expected

    # The warm cadence follows an explicit usage interval as well as the memory-based default.
    subprocess.check_output([binary, "settings", "polling", "codex", "usage", "1"], env=fixture.env)
    write_log(warm, "warm", warm_date + timedelta(seconds=10), [("recent-history", 17)])
    fixture.expire_sweep("warmAt", 4 * 60 + 1)
    fixture.refresh()
    expected[("warm", "response:recent-history")] = 17
    assert fixture.tokens() == expected

    write_log(archived, "frozen", frozen + timedelta(seconds=10), [("old", 23)])
    fixture.refresh(force=True)
    expected[("frozen", "response:old")] = 23
    assert fixture.tokens() == expected

    # A recent row in Codex's index can point to a file in an old dated directory.
    indexed = fixture.log("indexed", frozen)
    write_log(indexed, "indexed", frozen, [("added-by-index", 6)])
    with closing(sqlite3.connect(fixture.codex / "state_5.sqlite")) as db, db:
        db.execute("CREATE TABLE threads(rollout_path TEXT, updated_at_ms INTEGER)")
        db.execute("INSERT INTO threads VALUES (?, ?)", (str(indexed), int(fixture.current.timestamp() * 1000)))
    fixture.refresh()
    expected[("indexed", "response:added-by-index")] = 6
    assert fixture.tokens() == expected

    # A corrupt archive may be seen before its writer completes. Successful data must survive
    # while it is unreadable, and a subsequent valid replacement must be collected.
    incomplete = archived.with_name("rollout-incomplete.jsonl.zst")
    incomplete.write_bytes(b"not a zstd frame")
    fixture.refresh(force=True)
    assert fixture.tokens() == expected
    contents = lines([{"type": "session_meta", "payload": {"id": "completed"}},
                      event("restored", fixture.current, 9)])
    incomplete.write_bytes(zstd_raw(contents))
    fixture.refresh(force=True)
    expected[("completed", "response:restored")] = 9
    assert fixture.tokens() == expected

    # Failure writing the destination must not advance the incremental cursor.
    with active.open("ab") as stream:
        stream.write(lines([event("retry", fixture.current, 7)]))
    previous = fixture.usage.read_bytes()
    fixture.usage.write_text("invalid JSON")
    fixture.refresh(force=True, expect_error=True)
    fixture.usage.write_bytes(previous)
    fixture.refresh()
    expected[("active", "response:retry")] = 7
    assert fixture.tokens() == expected

    # The cursor is a cache. It must not prevent backfill when the saved usage is missing.
    fixture.usage.unlink()
    fixture.refresh()
    assert fixture.tokens() == expected


def verify_bounded_backfill(binary, root):
    fixture = Fixture(binary, root)
    newest = fixture.current - timedelta(minutes=1)
    for index in range(130):
        when = newest - timedelta(minutes=index)
        key = f"session-{index:03}"
        write_log(fixture.log(key, when), key, when, [("event", index + 1)])
    fixture.refresh()
    first = fixture.tokens()
    assert 0 < len(first) < 130 and ("session-000", "response:event") in first
    assert ("session-129", "response:event") not in first
    for _ in range(3):
        fixture.refresh()
    expected = fixture.tokens()
    assert len(expected) == 130
    fixture.usage.unlink()
    for _ in range(4):
        fixture.refresh()
    assert fixture.tokens() == expected


def benchmark(binary, root, files, current=None):
    fixture = Fixture(binary, root, current)
    active = fixture.log("recent", fixture.current)
    write_log(active, "recent", fixture.current, [("initial", 10)])
    for index in range(files):
        age = 2 if index < files // 10 else (18 if index < files // 3 else 65)
        when = fixture.current - timedelta(days=age)
        write_log(fixture.log(str(index), when), str(index), when, ((str(n), n + 1) for n in range(1000)))
    target = files * 1000 + 1
    for index in range(1, 41):
        wall, cpu, rss = fixture.refresh(timed=True)
        count = fixture.entries()
        print(f"{binary.name}: backfill {index:>2} {count:>7}/{target} "
              f"wall {wall:.3f}s CPU {cpu:.3f}s peak RSS {rss:.1f} MiB", flush=True)
        if count == target:
            break
    else:
        raise AssertionError(f"Backfill stalled at {count} records")
    idle = [fixture.refresh(timed=True) for _ in range(3)]
    with active.open("ab") as stream:
        stream.write(lines([event("new", fixture.current, 20)]))
    append = fixture.refresh(timed=True)
    assert fixture.entries() == target + 1
    for stage, (wall, cpu, rss) in [("idle", map(statistics.median, zip(*idle))), ("append", append)]:
        print(f"{binary.name}: {stage:<8} wall {wall:.3f}s CPU {cpu:.3f}s peak RSS {rss:.1f} MiB", flush=True)
    return hashlib.sha256(fixture.usage.read_bytes()).hexdigest()


if __name__ == "__main__":
    options = argparse.ArgumentParser(description=__doc__)
    options.add_argument("binary", type=Path)
    options.add_argument("--baseline", type=Path)
    options.add_argument("--files", type=int, default=650)
    args = options.parse_args()
    with tempfile.TemporaryDirectory(prefix="atu-codex-incremental-") as work:
        work = Path(work)
        if args.baseline:
            current = datetime.now(timezone.utc)
            baseline = benchmark(args.baseline.resolve(), work / "baseline", args.files, current)
            candidate = benchmark(args.binary.resolve(), work / "candidate", args.files, current)
            assert baseline == candidate, "Incremental refresh changed the final history."
        else:
            verify(args.binary.resolve(), work)
            verify_bounded_backfill(args.binary.resolve(), work / "bounded")
            print("Codex incremental refresh fixture passed")
