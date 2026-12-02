"""Private desktop protocol backed by the same data and collectors as the portable CLI."""

import contextlib
import datetime as dt
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time
from types import SimpleNamespace
import uuid

import portable_accounts
import portable_profiles
import token_usage as usage

MAX_REQUEST = 1_048_576


def object_value(value, name):
    if not isinstance(value, dict):
        raise ValueError(f"{name} must be an object.")
    return value


def enum_value(value, options, name):
    if value not in options:
        raise ValueError(f"Invalid {name}.")
    return value


def bool_value(value, name):
    if type(value) is not bool:
        raise ValueError(f"{name} must be a boolean.")
    return value


def string_value(value, name, maximum=4096, empty=False):
    if not isinstance(value, str) or len(value) > maximum or not empty and not value.strip() \
            or any(ord(char) < 32 or ord(char) == 127 for char in value):
        raise ValueError(f"Invalid {name}.")
    return value


def host_value(value):
    host = string_value(value, "SSH host", 255).strip()
    if not usage.DESTINATION.fullmatch(host):
        raise ValueError("Enter an SSH alias or user@host.")
    return host


def origin_value(value):
    if value in ("all", "local"):
        return value
    if isinstance(value, str) and value.startswith("remote:"):
        return "remote:" + host_value(value[7:])
    raise ValueError("Choose all hosts, this computer, or an SSH host.")


def absolute_file(value):
    candidate = Path(string_value(value, "file")).expanduser()
    if not candidate.is_absolute():
        raise ValueError("Choose an absolute file path.")
    return candidate


class DesktopBridge:
    def __init__(self, store):
        self.store = store
        self.secrets = usage.Store(store.root / "Credentials")
        self.collector = usage.Collector(store)
        self.record_revision = None
        self.cached_records = []
        self.live_speed = {}
        self.reviews = {}

    def revision(self, filename):
        try:
            stat = (self.store.root / filename).stat()
            return stat.st_ino, stat.st_size, stat.st_mtime_ns
        except FileNotFoundError:
            return None

    def records(self):
        revision = self.revision("usage.json")
        if self.record_revision != revision:
            rows = usage.records(self.store)
            for row in rows:
                row["_desktopDate"] = usage.as_date(row.get("timestamp"))
            self.cached_records = rows
            self.record_revision = revision
        return self.cached_records

    @staticmethod
    def includes_origin(record, origin):
        return origin == "all" or (not record.get("origin") if origin == "local"
                                    else record.get("origin") == origin[7:])

    @staticmethod
    def project_query(params):
        project = params.get("project")
        if project is None:
            return None
        return (string_value(project, "project", empty=True),
                origin_value(params.get("projectOrigin") or "all"))

    def dispatch(self, method, params):
        if not isinstance(method, str):
            raise ValueError("Invalid desktop operation.")
        object_value(params, "parameters")
        reads = ("snapshot", "conversations", "tray", "trayStatus", "pricing", "settings", "transfer", "hostSettings", "remotePolling", "cursor", "ssh")
        if method in reads or (method == "quota" and params.get("refresh") is not True) or (method == "accounts" and params.get("action", "list") in ("list", "planStatus", "planConfigure")) or (
                method == "sources" and params.get("action") != "cursorHook"):
            return self.rust_request(method, params)
        operations = {"refresh": self.refresh, "sources": self.sources, "accounts": self.accounts,
                      "quota": self.quota, "ssh": self.ssh,
                      "reset": self.reset, "cursor": self.cursor,
                      "liveSpeed": self.live_output}
        if method not in operations:
            raise ValueError("Unknown desktop operation.")
        return operations[method](object_value(params, "parameters"))

    def rust_request(self, method, params):
        executable = usage.agent.rust_executable()
        if not executable:
            name = "token-usage.exe" if os.name == "nt" else "token-usage"
            build = Path(__file__).resolve().parents[2] / "terminal" / "target"
            executable = next((build / kind / name for kind in ("release", "debug")
                               if (build / kind / name).is_file()), None)
        if not executable:
            raise OSError("Install the Rust Terminal executable or build terminal/Cargo.toml.")
        env = {**os.environ, "TOKEN_USAGE_DATA_DIR": str(self.store.root)}
        if not getattr(sys, "frozen", False):
            env.update(TOKEN_USAGE_DESKTOP_ADAPTER=str(Path(__file__).resolve()), TOKEN_USAGE_PYTHON=sys.executable)
        wire = json.dumps({"id": 1, "method": method, "params": params}).encode() + b"\n"
        result = subprocess.run([str(executable), "__desktop-rpc"], env=env, input=wire,
                                stdout=subprocess.PIPE, timeout=120, check=True)
        reply = json.loads(result.stdout)
        if "error" in reply:
            raise ValueError(reply["error"])
        return reply["result"]

    def live_output(self, params):
        config = self.store.settings()
        origin = origin_value(params.get("origin", "all"))
        provider = params.get("provider")
        if provider is not None:
            provider = enum_value(provider, usage.PROVIDERS, "provider")
        project = self.project_query(params)
        interval = usage.live_speed_interval(config)
        refresh_remote = bool_value(params.get("refreshRemote", False), "remote live output")
        key = origin, provider, project, interval, config.get("hostCLISwitches"), config.get("sourceOptions"), refresh_remote
        channel = bool_value(params.get("tray", False), "tray speed observer")
        now = dt.datetime.now(dt.timezone.utc)
        observer = usage.LiveOutputObserver()
        matches = [entry for entry in self.live_speed.values() if entry[0] == key]
        if matches:
            _, previous_time, cached_observer, sample = max(matches, key=lambda entry: entry[1])
            age = (now - previous_time).total_seconds()
            if 0 <= age < interval:
                return sample
            if 0 <= age < interval * 3:
                observer = cached_observer
        rows = observer.read(self.store, config, origin=origin, provider=provider, cached=self.records(), refresh_remote=refresh_remote)
        if project:
            path, scope = project
            rows = [row for row in rows if row.get("project", "") == path and self.includes_origin(row, scope)]
        sample = observer.sample(rows, dt.datetime.now(dt.timezone.utc), interval)
        self.live_speed[channel] = key, dt.datetime.now(dt.timezone.utc), observer, sample
        return sample

    def refresh(self, params):
        provider = params.get("provider")
        if provider is not None:
            provider = enum_value(provider, usage.PROVIDERS, "provider")
        mode = enum_value(params.get("kind", "all"), ("all", "usage", "quota"), "refresh kind")
        force = bool_value(params.get("force", True), "manual refresh")
        pricing = not force and mode == "all"
        state = self.collector.tick(selector=provider, mode=mode, force=force, refresh_pricing=pricing,
                                    origin=origin_value(params.get("origin", "all")))
        return {"scannedAt": usage.read_storage_date(state.get("scannedAt")), "remoteStatus": state.get("remoteStatus", {}),
                "revision": [self.revision(filename) for filename in ("usage.json", "observations.json", "prices.json", "settings.json", "accounts.json")]}

    def sources(self, params):
        action = enum_value(params.get("action", "list"),
                            ("list", "add", "remove", "restore", "path", "hook", "cursorHook"), "source action")
        provider = enum_value(params.get("provider"), usage.PROVIDERS, "provider")
        if action == "cursorHook":
            if provider != "cursor":
                raise ValueError("This hook is available for Cursor.")
            value = enum_value(params.get("value", "status"), ("enable", "disable", "status"), "hook action")
            if value == "enable" and os.environ.get("APPIMAGE"):
                raise ValueError("Install the Ubuntu DEB to use persistent provider hooks.")
            return {"enabled": usage.configure_cursor_hook(value)}
        raise ValueError("Unknown source hook operation.")

    def profiles(self):
        return self.rust_request("accounts", {"action": "list"})

    def accounts(self, params):
        return self.rust_request("accounts", params)

    def quota(self, params):
        provider = params.get("provider")
        if provider is not None:
            provider = enum_value(provider, usage.QUOTA_PROVIDERS, "quota provider")
        if bool_value(params.get("refresh", False), "quota refresh"):
            self.collector.tick(selector=provider, mode="quota", force=True, refresh_pricing=False)
        return self.rust_request("quota", {"provider": provider})

    def ssh(self, params):
        action = enum_value(params.get("action", "list"),
                            ("list", "discover", "add", "remove", "deploy", "install", "scan"), "SSH action")
        if action == "discover":
            return usage.ssh_hosts()
        if action == "list":
            return self.store.settings()["remoteHosts"]
        if action == "scan" and params.get("host") is None:
            return self.refresh({"kind": "usage", "provider": params.get("provider")})
        host = host_value(params.get("host"))
        if action in ("add", "deploy", "install"):
            usage.ssh_runner(host)
        if action in ("add", "remove"):
            def edit(settings):
                hosts = [item for item in settings.get("remoteHosts", []) if item["destination"] != host]
                settings["remoteHosts"] = [*hosts, {"destination": host}] if action == "add" else hosts
            self.store.mutate("settings.json", dict(usage.DEFAULTS), edit)
        if action == "scan":
            provider = params.get("provider")
            selected = (enum_value(provider, usage.USAGE_PROVIDERS, "provider"),) if provider else usage.USAGE_PROVIDERS
            records, state, inventory = usage.fetch_remote(host, selected)
            usage.merge(self.store, records)

            def save_reading(values):
                values.setdefault("remoteStatus", {})[host] = state
                if inventory is not None:
                    entries = [row for row in values.get("inventory") or []
                               if not (row.get("origin") == host and row.get("provider") == "cursor"
                                       and row.get("source") == "ide")]
                    values["inventory"] = entries + [
                        {**row, "timestamp": usage.storage_date(row["timestamp"])}
                        if row.get("timestamp") else row for row in inventory]

            self.store.mutate("observations.json", {}, save_reading)
            return {"destination": host, "status": state, "count": len(records)}
        return {"destination": host, "hosts": self.store.settings()["remoteHosts"]}

    @staticmethod
    def cursor_report(report):
        if not report:
            return None
        return {**report, "startAt": usage.read_storage_date(report.get("startAt")),
                "fetchedAt": usage.read_storage_date(report.get("fetchedAt")),
                "buckets": [{**row, "day": usage.read_storage_date(row.get("day"))} for row in report.get("buckets", [])]}

    def cursor(self, params):
        action = enum_value(params.get("action", "list"), ("list", "refresh"), "Cursor usage action")
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            usage.show_cursor_dashboard(self.store, SimpleNamespace(
                cached=action != "refresh", imported=bool_value(params.get("imported", False), "Cursor export"),
                days=None, json=True), False)
        return json.loads(output.getvalue())

    def reset(self, params):
        action = enum_value(params.get("action"), ("prepare", "confirm", "redeem", "cancel"), "reset action")
        now = time.monotonic()
        self.reviews = {key: value for key, value in self.reviews.items() if value["expires"] > now}
        if action == "prepare":
            selector = params.get("profile") or "default"
            selector = string_value(selector, "account profile", 80)
            profile = portable_profiles._codex_profile(self.store, selector, require_native=True)
            identity = profile["id"] if profile else "default"
            executable = portable_accounts.find_executable("codex")
            reading, fingerprint = portable_profiles._codex_read(self.store, self.secrets, profile, os.environ, executable)
            available = reading.get("availableCredits", 0)
            if not executable or not fingerprint or not available:
                raise ValueError("Codex did not report a verified account with an available reset credit.")
            label = (self.store.settings().get("codexAccountAliases") or {}).get(identity)
            label = label or (profile["name"] if profile else reading.get("maskedLogin") or "System default")
            review = str(uuid.uuid4())
            self.reviews[review] = {"profile": identity, "fingerprint": fingerprint, "expires": time.monotonic() + 180,
                                    "confirmed": False}
            return {"reviewID": review, "profile": identity, "label": label, "availableCredits": available, "expiresIn": 180}
        review = string_value(params.get("reviewID"), "reset review", 50)
        if action == "cancel":
            self.reviews.pop(review, None)
            return {"cancelled": True}
        state = self.reviews.get(review)
        if not state:
            raise ValueError("Start a new review before resetting Codex quota.")
        if action == "confirm":
            state["confirmed"] = True
            return {"reviewID": review, "confirmed": True}
        if not state["confirmed"]:
            raise ValueError("Confirm the account in both steps before redeeming a credit.")
        del self.reviews[review]
        profile = portable_profiles._codex_profile(self.store, state["profile"], require_native=True)
        executable = portable_accounts.find_executable("codex")
        if not executable:
            raise ValueError("Install Codex before resetting quota.")
        env = portable_profiles.profile_environment(self.store, self.secrets, profile, os.environ) if profile else os.environ
        outcome = portable_profiles._codex_rpc(executable, env, redeem=(state["fingerprint"], review))
        try:
            portable_profiles.codex_quota_rows(self.store, self.secrets, refresh=True)
        except (OSError, ValueError, TypeError, subprocess.SubprocessError):
            pass
        zh = self.store.settings().get("language") == "simplifiedChinese"
        return {"outcome": outcome, "message": portable_profiles.RESET_OUTCOMES[outcome][zh]}


def serve(stream, response, bridge):
    while line := stream.readline(MAX_REQUEST + 1):
        request_id = None
        try:
            if len(line) > MAX_REQUEST:
                while line and not line.endswith(b"\n"):
                    line = stream.readline(MAX_REQUEST + 1)
                raise ValueError("The desktop request is too large.")
            request = object_value(json.loads(line), "request")
            identity = request.get("id")
            if not (type(identity) is int and 0 <= identity <= 2**53 - 1
                    or isinstance(identity, str) and 0 < len(identity) <= 100):
                raise ValueError("Invalid desktop request identity.")
            request_id = identity
            # Used portable CLI helpers may print a status line. Leave stdout reserved for RPC.
            with contextlib.redirect_stdout(io.StringIO()):
                result = bridge.dispatch(request.get("method"), request.get("params", {}))
            message = json.dumps({"id": request_id, "result": result}, ensure_ascii=True, allow_nan=False,
                                 separators=(",", ":"))
        except (ValueError, OSError, KeyError, TypeError, OverflowError, subprocess.SubprocessError) as error:
            message = json.dumps({"id": request_id, "error": usage.safe(error)[:1000]}, ensure_ascii=True)
        except Exception as error:
            # The renderer should receive a response even when a single provider cannot be read.
            message = json.dumps({"id": request_id, "error": usage.safe(error)[:1000] or "Desktop request failed."},
                                 ensure_ascii=True)
        response.write(message + "\n")
        response.flush()


def main():
    # Keep external OpenSSH, provider CLIs, and SQLite tools on the host library path.
    if getattr(sys, "frozen", False) and sys.platform.startswith("linux"):
        original = os.environ.get("LD_LIBRARY_PATH_ORIG")
        if original is None:
            os.environ.pop("LD_LIBRARY_PATH", None)
        else:
            os.environ["LD_LIBRARY_PATH"] = original
    if len(sys.argv) > 1:
        mode = sys.argv.pop(1)
        if mode == "--cli":
            if getattr(sys, "frozen", False) and sys.argv[1:3] == ["updates", "install"]:
                print("Install packaged editions from the desktop update panel.", file=sys.stderr)
                return 1
            return usage.main()
        if mode == "--agent":
            usage.agent.main()
            return 0
        print("Choose the JSONL protocol, --cli, or --agent.", file=sys.stderr)
        return 2
    serve(sys.stdin.buffer, sys.stdout, DesktopBridge(usage.Store(usage.data_root())))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
