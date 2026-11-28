"""Managed CLI profiles and plan preferences shared with the macOS data format."""

import getpass
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import uuid

from portable_accounts import find_executable

MANAGED = ("codex", "claude", "antigravity", "opencode", "devin")
PLAN_PROVIDERS = {"opencode": "opencode", "kimi": "kimi", "glm": "zcode", "minimax": "minimax"}
PLAN_ENV = {
    "opencode": {"apiKey": "OPENCODE_GO_API_KEY", "cookie": "OPENCODE_GO_COOKIE", "workspace": "OPENCODE_GO_WORKSPACE_ID"},
    "kimi": {"apiKey": "KIMI_API_KEY"},
    "glm": {"apiKey": "ZAI_CODING_PLAN_API_KEY", "region": "ZAI_CODING_PLAN_REGION"},
    "minimax": {"apiKey": "MINIMAX_API_KEY", "cookie": "MINIMAX_COOKIE", "region": "MINIMAX_REGION",
                "group": "MINIMAX_GROUP_ID", "model": "MINIMAX_MODEL"},
}


def add_parsers(parent):
    account = parent.add_parser("account", help="Manage isolated local CLI accounts")
    actions = account.add_subparsers(dest="profile_action", required=True)
    for name, help_text in {
        "list": "List profiles and active selection", "add": "Create an isolated profile",
        "login": "Run the provider's own login", "use": "Select a profile or system default",
        "remove": "Remove a profile from the chooser", "run": "Run the provider CLI with the selected profile",
    }.items():
        command = actions.add_parser(name, help=help_text, description=help_text)
        command.add_argument("provider", choices=MANAGED)
        if name == "list":
            command.add_argument("--json", action="store_true")
        elif name == "add":
            command.add_argument("name")
            command.add_argument("--method", choices=("native", "geminiKey", "gcloud"), default="native")
            command.add_argument("--login", action="store_true")
        elif name == "run":
            import argparse
            command.add_argument("provider_args", nargs=argparse.REMAINDER)
        else:
            command.add_argument("profile", help="Profile ID or name" + (" or default" if name == "use" else ""))

    plan = parent.add_parser("plan", help="Configure and inspect coding-plan quotas")
    plans = plan.add_subparsers(dest="plan_action", required=True)
    for name, help_text in {"status": "Show saved plan options", "check": "Refresh plan quota",
                            "configure": "Set plan options and enter secrets without echo"}.items():
        command = plans.add_parser(name, help=help_text, description=help_text)
        command.add_argument("kind", choices=tuple(PLAN_PROVIDERS))
        if name == "configure":
            for option in ("region", "workspace", "group", "model"):
                command.add_argument("--" + option, help="Set " + option + ", or - to reset")
            for flag in ("key", "cookie", "clear-key", "clear-cookie"):
                command.add_argument("--" + flag, action="store_true")
        else:
            command.add_argument("--json", action="store_true")


def registry(store):
    return store.read("accounts.json", {"profiles": [], "active": {}})


def profile_path(store, provider, identity):
    identity = str(uuid.UUID(identity))
    if provider not in MANAGED:
        raise ValueError("Unsupported account provider")
    profile = store.root / "Account Homes" / provider / identity
    profile.mkdir(mode=0o700, parents=True, exist_ok=True)
    return profile


def selected_profile(store, provider):
    current = registry(store)
    selected = current["active"].get(provider)
    return next((row for row in current["profiles"] if row["provider"] == provider and row["id"] == selected), None)


def profile_environment(store, secrets, profile, base):
    provider = profile["provider"]
    home = profile_path(store, provider, profile["id"])
    env = dict(base)
    if provider == "codex":
        env["CODEX_HOME"] = str(home)
        for key in ("OPENAI_API_KEY", "CODEX_API_KEY"):
            env.pop(key, None)
    elif provider == "claude":
        env["CLAUDE_CONFIG_DIR"] = str(home)
        for key in ("ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN"):
            env.pop(key, None)
    elif provider == "opencode":
        for name, folder in (("DATA", "data"), ("CONFIG", "config"), ("STATE", "state"), ("CACHE", "cache")):
            env["XDG_" + name + "_HOME"] = str(home / folder)
        env.pop("OPENCODE_DB", None)
    elif provider in ("antigravity", "devin"):
        env["HOME"] = env["USERPROFILE"] = str(home)
        if sys.platform == "darwin":
            env["CFFIXED_USER_HOME"] = str(home)
        if provider == "devin":
            env["DEVIN_HOME"] = str(home)
            env["XDG_CONFIG_HOME"] = str(home / "config")
            env["XDG_DATA_HOME"] = str(home / "data")
            env.pop("DEVIN_API_KEY", None)
        else:
            cli = home / ".gemini" / "antigravity-cli"
            env["ANTIGRAVITY_CLI_DIR"] = str(cli)
            for key in ("GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_APPLICATION_CREDENTIALS",
                        "AGY_ADC_AUTH", "AGY_ACCOUNT", "GOOGLE_GENAI_USE_VERTEXAI"):
                env.pop(key, None)
            method = profile["loginMethod"]
            if method == "native":
                env.setdefault("SSH_CONNECTION", "127.0.0.1 1 127.0.0.1 1")
            elif method == "gcloud":
                env["CLOUDSDK_CONFIG"] = str(home / "gcloud")
                env["GOOGLE_APPLICATION_CREDENTIALS"] = str(home / "gcloud" / "application_default_credentials.json")
                env["AGY_ADC_AUTH"] = "true"
            else:
                cli.mkdir(mode=0o700, parents=True, exist_ok=True)
                settings = cli / "settings.json"
                values = json.loads(settings.read_bytes()) if settings.exists() else {}
                if values.get("modelProvider") != "gemini":
                    values["modelProvider"] = "gemini"
                    settings.write_text(json.dumps(values), encoding="utf-8")
                key = secrets.read("gemini.json", {}).get(profile["id"])
                if key:
                    env["GEMINI_API_KEY"] = key
    return env


def environment(store, secrets, provider, base):
    env = dict(base)
    kind = next((name for name, candidate in PLAN_PROVIDERS.items() if candidate == provider), None)
    if kind:
        entry = secrets.read("plans.json", {}).get(kind) or {}
        values = {**entry.get("options", {}), **{key: entry.get(key) for key in ("apiKey", "cookie")}}
        for field, key in PLAN_ENV[kind].items():
            if values.get(field):
                env[key] = values[field]
    profile = selected_profile(store, provider)
    return profile_environment(store, secrets, profile, env) if profile else env


def history(store, secrets, provider):
    if provider not in MANAGED or os.environ.get("TOKEN_USAGE_SKIP_MANAGED"):
        return []
    result = []
    worker = Path(__file__).with_name("token_usage_agent.py")
    for profile in registry(store)["profiles"]:
        if profile["provider"] != provider:
            continue
        try:
            env = profile_environment(store, secrets, profile, os.environ)
            env["TOKEN_USAGE_SKIP_MANAGED"] = "1"
            scan = subprocess.run(
                [sys.executable, str(worker), "scan", "--provider", provider],
                env=env, capture_output=True, check=True, timeout=30,
            )
            records = json.loads(scan.stdout)
            if isinstance(records, list):
                result.extend(row for row in records if isinstance(row, dict) and row.get("provider") == provider)
        except (OSError, ValueError, subprocess.SubprocessError):
            continue
    return result


def read_secret(prompt):
    if not sys.stdin.isatty():
        raise ValueError("Open an interactive terminal to enter a credential")
    value = getpass.getpass(prompt).strip()
    if not value or len(value.encode()) > 24_000 or any(ord(char) < 32 or ord(char) == 127 for char in value):
        raise ValueError("Enter a valid API key or session cookie")
    return value


def select(store, provider, identity):
    def change(state):
        if identity is None:
            state["active"].pop(provider, None)
        else:
            if not any(row["provider"] == provider and row["id"] == identity for row in state["profiles"]):
                raise ValueError("Account profile was not found")
            state["active"][provider] = identity

    store.mutate("accounts.json", {"profiles": [], "active": {}}, change)


def login(store, secrets, row, zh):
    provider, method = row["provider"], row["loginMethod"]
    if method == "geminiKey":
        value = read_secret("Gemini API 密钥：" if zh else "Gemini API key: ")
        secrets.mutate("gemini.json", {}, lambda keys: keys.update({row["id"]: value}))
        select(store, provider, row["id"])
        return 0
    env = profile_environment(store, secrets, row, os.environ)
    if method == "gcloud":
        executable = shutil.which("gcloud")
        args = ["auth", "application-default", "login"]
    else:
        executable = find_executable(provider)
        args = ["login"] if provider == "codex" else ["acp", "--login"] if provider == "antigravity" else ["auth", "login"]
    if not executable:
        raise ValueError("Install the provider CLI before signing in")
    status = subprocess.run([executable, *args], env=env).returncode
    if status == 0 and (provider != "claude" or store.settings().get("claudeSwitchPreference") == "nextLaunch"):
        select(store, provider, row["id"])
    return status


def run(args, store, secrets, zh, check_quota=None):
    if args.command == "plan":
        return run_plan(args, secrets, zh, check_quota)
    provider = args.provider
    action = args.profile_action
    current = registry(store)
    profiles = [row for row in current["profiles"] if row["provider"] == provider]
    active = current["active"].get(provider)
    if action == "list":
        if args.json:
            print(json.dumps({"active": active, "profiles": profiles}, ensure_ascii=True, indent=2))
        else:
            print(("系统默认" if zh else "System default") + (" · Active" if active is None else ""))
            for row in profiles:
                current_marker = (" · 当前" if zh else " · Active") if active == row["id"] else ""
                print(f"{row['name']} · {row['id']} · {row['loginMethod']}{current_marker}")
        return 0
    if action == "add":
        name = args.name.strip()
        if not name or len(name) > 80 or any(ord(ch) < 32 or ord(ch) == 127 for ch in name):
            raise ValueError("Enter an account name of up to 80 characters")
        if provider != "antigravity" and args.method != "native":
            raise ValueError("Gemini API key and gcloud apply to Antigravity")
        row = {"id": str(uuid.uuid4()), "name": name, "provider": provider, "loginMethod": args.method}

        def add(state):
            if any(item["provider"] == provider and item["name"].casefold() == name.casefold() for item in state["profiles"]):
                raise ValueError("An account with this name already exists")
            home = profile_path(store, provider, row["id"])
            if provider == "codex":
                (home / "config.toml").write_text('cli_auth_credentials_store = "file"\n', encoding="utf-8")
            state["profiles"].append(row)

        store.mutate("accounts.json", {"profiles": [], "active": {}}, add)
        print(row["id"], flush=True)
        return login(store, secrets, row, zh) if args.login else 0
    if action == "run":
        executable = find_executable(provider)
        if not executable:
            raise ValueError("The provider CLI is unavailable")
        forwarded = args.provider_args[1:] if args.provider_args[:1] == ["--"] else args.provider_args
        return subprocess.run([executable, *forwarded], env=environment(store, secrets, provider, os.environ)).returncode
    if action == "use" and args.profile == "default":
        select(store, provider, None)
        return 0
    row = next((item for item in profiles if args.profile.casefold() in (item["id"], item["name"].casefold())), None)
    if row is None:
        raise ValueError("Account profile was not found")
    if action == "login":
        return login(store, secrets, row, zh)
    if action == "use":
        select(store, provider, row["id"])
    else:
        def remove(state):
            state["profiles"] = [item for item in state["profiles"] if item["id"] != row["id"]]
            if state["active"].get(provider) == row["id"]:
                state["active"].pop(provider)
        store.mutate("accounts.json", {"profiles": [], "active": {}}, remove)
    print("账户设置已保存" if zh else "Account settings saved")
    return 0


def run_plan(args, secrets, zh, check_quota):
    kind = args.kind
    saved = secrets.read("plans.json", {}).get(kind) or {}
    if args.plan_action == "check":
        return check_quota(PLAN_PROVIDERS[kind], args.json)
    if args.plan_action == "status":
        status = {"options": saved.get("options", {}), "hasAPIKey": bool(saved.get("apiKey")),
                  "hasCookie": bool(saved.get("cookie"))}
        if args.json:
            print(json.dumps(status, ensure_ascii=True, indent=2))
        else:
            print(("API 密钥" if zh else "API key") + f" · {bool(status['hasAPIKey'])}")
            print(("会话 Cookie" if zh else "Session cookie") + f" · {bool(status['hasCookie'])}")
            for key, value in status["options"].items():
                if value is not None:
                    print(f"{key} · {value}")
        return 0
    options = {}
    for key in ("region", "workspace", "group", "model"):
        value = getattr(args, key)
        if value is None:
            continue
        if key not in PLAN_ENV[kind]:
            raise ValueError(f"{key} does not apply to this plan")
        if value == "-":
            options[key] = None
        elif key == "region" and value not in ("global", "cn"):
            raise ValueError("Select global or cn")
        elif not re.fullmatch(r"[A-Za-z0-9_.-]{1,128}", value):
            raise ValueError("Invalid identifier")
        else:
            options[key] = value
    if args.cookie and "cookie" not in PLAN_ENV[kind]:
        raise ValueError("This plan supports API key sign-in")
    api_key = read_secret("API 密钥：" if zh else "API key: ") if args.key else None
    cookie = read_secret("会话 Cookie：" if zh else "Session cookie: ") if args.cookie else None

    def configure(state):
        entry = state.setdefault(kind, {"options": {}})
        entry.setdefault("options", {}).update(options)
        for field, value, clear in (("apiKey", api_key, args.clear_key), ("cookie", cookie, args.clear_cookie)):
            if value is not None:
                entry[field] = value
            elif clear:
                entry.pop(field, None)

    secrets.mutate("plans.json", {}, configure)
    print("套餐设置已保存" if zh else "Plan settings saved")
    return 0
