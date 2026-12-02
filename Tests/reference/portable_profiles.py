"""Managed CLI profiles and plan preferences shared with the macOS data format."""

from concurrent.futures import ThreadPoolExecutor
import datetime as dt
import getpass
import hashlib
import hmac
import json
import os
from pathlib import Path
import queue
import re
import shutil
import subprocess
import sys
import threading
import time
import unicodedata
import uuid

from portable_accounts import PERIODS, REFERENCE, find_executable, measured_reset, quota_window_selection, secret, window
from token_usage_agent import integer, obj

METHODS = {
    "codex": ("native", "apiKey"), "claude": ("native", "apiKey"),
    "antigravity": ("native", "geminiKey", "gcloud"), "grok": ("native", "apiKey"),
    "cursor": ("apiKey",), "opencode": ("native", "apiKey"), "kimi": ("native", "apiKey"), "devin": ("native",),
}
KEY_VARIABLES = {"claude": "ANTHROPIC_API_KEY", "grok": "XAI_API_KEY", "cursor": "CURSOR_API_KEY"}
AUTH_MODES = ("automatic", "account", "apiKey")
MANAGED = tuple(METHODS)
PLAN_PROVIDERS = {"opencode": "opencode", "kimi": "kimi", "glm": "zcode", "minimax": "minimax", "cursor": "cursor"}
PLAN_ENV = {
    "opencode": {"apiKey": "OPENCODE_GO_API_KEY", "cookie": "OPENCODE_GO_COOKIE", "workspace": "OPENCODE_GO_WORKSPACE_ID"},
    "kimi": {"apiKey": "KIMI_CODE_API_KEY", "region": "KIMI_CODE_BASE_URL"},
    "glm": {"apiKey": "ZAI_CODING_PLAN_API_KEY", "region": "ZAI_CODING_PLAN_REGION"},
    "minimax": {"apiKey": "MINIMAX_API_KEY", "cookie": "MINIMAX_COOKIE", "region": "MINIMAX_REGION",
                "group": "MINIMAX_GROUP_ID", "model": "MINIMAX_MODEL"},
    "cursor": {"cookie": "CURSOR_USAGE_COOKIE"},
}


def add_parsers(parent, quota_providers):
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
            command.add_argument("--method", type=api_key_alias, choices=("native", "apiKey", "geminiKey", "gcloud"))
            command.add_argument("--login", action="store_true")
        elif name == "run":
            import argparse
            command.add_argument("provider_args", nargs=argparse.REMAINDER)
        else:
            command.add_argument("profile", help="Profile ID or name" + (" or default" if name == "use" else ""))

    quotas = actions.add_parser("quotas", help="Show quota for each Codex account")
    quotas.add_argument("provider", choices=("codex",))
    quotas.add_argument("--cached", action="store_true")
    quotas.add_argument("--json", action="store_true")
    alias = actions.add_parser("alias", help="Change the display label of a tracked quota account")
    alias.add_argument("provider", choices=quota_providers)
    alias.add_argument("profile", help="Profile ID, name, or default")
    alias.add_argument("alias", help="Display label, or - to restore the default")
    reset = actions.add_parser("reset", help="Use one Codex reset credit after two confirmations")
    reset.add_argument("provider", choices=("codex",))
    reset.add_argument("profile", help="Profile ID, name, or default")

    plan = parent.add_parser("plan", help="Configure and inspect coding-plan quotas")
    plans = plan.add_subparsers(dest="plan_action", required=True)
    for name, help_text in {"status": "Show saved plan options", "check": "Refresh plan quota",
                            "configure": "Set plan options and enter secrets without echo"}.items():
        command = plans.add_parser(name, help=help_text, description=help_text)
        command.add_argument("kind", choices=tuple(PLAN_PROVIDERS))
        if name == "configure":
            command.add_argument("--auth", type=api_key_alias, choices=AUTH_MODES,
                                 help="Quota authentication. For Kimi, use a Code Console key for membership quota")
            for option in ("region", "workspace", "group", "model"):
                command.add_argument("--" + option, help="Set " + option + ", or - to reset")
            for flag in ("key", "cookie", "clear-key", "clear-cookie"):
                command.add_argument("--" + flag, action="store_true")
        else:
            command.add_argument("--json", action="store_true")


def api_key_alias(value):
    return "apiKey" if value == "api-key" else value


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
    method = profile["loginMethod"]
    home = profile_path(store, provider, profile["id"])
    env = dict(base)
    env["TOKEN_USAGE_PROFILE_AUTHENTICATION"] = method
    if provider == "codex":
        env["CODEX_HOME"] = str(home)
        for key in ("OPENAI_API_KEY", "CODEX_API_KEY"):
            env.pop(key, None)
    elif provider == "claude":
        env["CLAUDE_CONFIG_DIR"] = str(home)
        for key in ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN",
                    "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY"):
            env.pop(key, None)
    elif provider == "opencode":
        for name, folder in (("DATA", "data"), ("CONFIG", "config"), ("STATE", "state"), ("CACHE", "cache")):
            env["XDG_" + name + "_HOME"] = str(home / folder)
        env.pop("OPENCODE_DB", None)
    elif provider == "kimi":
        env["KIMI_CODE_HOME"] = env["KIMI_SHARE_DIR"] = str(home)
        for key in ("KIMI_MODEL_API_KEY", "KIMI_MODEL_NAME", "KIMI_MODEL_BASE_URL"):
            env.pop(key, None)
    elif provider in ("antigravity", "devin", "grok", "cursor"):
        env["HOME"] = env["USERPROFILE"] = str(home)
        if sys.platform == "darwin":
            env["CFFIXED_USER_HOME"] = str(home)
        if provider == "grok":
            env["GROK_HOME"] = str(home / ".grok")
            env["XDG_CONFIG_HOME"] = str(home / "config")
            env["XDG_DATA_HOME"] = str(home / "data")
            env.pop("XAI_API_KEY", None)
        elif provider == "cursor":
            env["CURSOR_CONFIG_DIR"] = str(home / ".cursor")
            env.pop("CURSOR_API_KEY", None)
        elif provider == "devin":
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
    if method == "apiKey" and provider in KEY_VARIABLES:
        key = secrets.read("profile-api-keys.json", {}).get(profile["id"])
        if key:
            env[KEY_VARIABLES[provider]] = key
    return env


CURRENT_PROFILE = object()


def environment(store, secrets, provider, base, profile=CURRENT_PROFILE):
    env = dict(base)
    kind = next((name for name, candidate in PLAN_PROVIDERS.items() if candidate == provider), None)
    if kind:
        entry = secrets.read("plans.json", {}).get(kind) or {}
        values = {**entry.get("options", {}), **{key: entry.get(key) for key in ("apiKey", "cookie")}}
        if entry:
            env["TOKEN_USAGE_PLAN_AUTHENTICATION"] = values.get("authentication") or "automatic"
        for field, key in PLAN_ENV[kind].items():
            if values.get(field):
                if kind == "kimi" and field == "region":
                    domain = "com" if values[field] == "cn" else "ai"
                    env[key] = f"https://api.kimi.{domain}/coding/v1"
                else:
                    env[key] = values[field]
    if profile is CURRENT_PROFILE:
        profile = selected_profile(store, provider)
    return profile_environment(store, secrets, profile, env) if profile else env


def history(store, secrets, provider):
    if provider not in MANAGED or os.environ.get("TOKEN_USAGE_SKIP_MANAGED"):
        return []
    result = []
    from token_usage import runtime_command
    for profile in registry(store)["profiles"]:
        if profile["provider"] != provider:
            continue
        try:
            env = profile_environment(store, secrets, profile, os.environ)
            env["TOKEN_USAGE_SKIP_MANAGED"] = "1"
            scan = subprocess.run(
                runtime_command(["scan", "--provider", provider], worker=True),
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


def mark_signed_in(store, row):
    def edit(state):
        if any(profile["id"] == row["id"] and profile["provider"] == row["provider"]
               for profile in state["profiles"]):
            state["signedIn"] = sorted(set(state.get("signedIn") or ()) | {row["id"]})

    store.mutate("accounts.json", {"profiles": [], "active": {}}, edit)


def login(store, secrets, row, zh):
    provider, method = row["provider"], row["loginMethod"]
    if method == "geminiKey":
        value = read_secret("Gemini API 密钥：" if zh else "Gemini API key: ")
        secrets.mutate("gemini.json", {}, lambda keys: keys.update({row["id"]: value}))
        select(store, provider, row["id"])
        return 0
    if method == "apiKey" and provider in KEY_VARIABLES:
        value = read_secret("API 密钥：" if zh else "API key: ")
        secrets.mutate("profile-api-keys.json", {}, lambda keys: keys.update({row["id"]: value}))
        if provider != "claude" or store.settings().get("claudeSwitchPreference") == "nextLaunch":
            select(store, provider, row["id"])
        return 0
    env = profile_environment(store, secrets, row, os.environ)
    input_key = None
    if method == "gcloud":
        executable = shutil.which("gcloud")
        args = ["auth", "application-default", "login"]
    else:
        executable = find_executable(provider)
        if provider == "codex" and method == "apiKey":
            args = ["login", "--with-api-key"]
            if executable:
                input_key = read_secret("OpenAI API 密钥：" if zh else "OpenAI API key: ") + "\n"
        elif provider in ("codex", "grok") or provider == "kimi" and method == "native":
            args = ["login"]
        elif provider == "kimi":
            args = []
            print("请在 Kimi 中输入 /login 并选择 Kimi 开放平台 API 密钥。" if zh else
                  "In Kimi, enter /login and choose Kimi Platform API key.", flush=True)
        elif provider == "antigravity":
            args = ["acp", "--login"]
        else:
            args = ["auth", "login"]
            if provider == "opencode":
                messages = (("请选择服务商及其 API 密钥选项。", "Choose your provider and its API key option.")
                            if method == "apiKey" else
                            ("请选择服务商及其账户登录选项。", "Choose your provider and its account sign-in option."))
                print(messages[0] if zh else messages[1], flush=True)
    if not executable:
        raise ValueError("Install the provider CLI before signing in")
    status = subprocess.run([executable, *args], env=env, input=input_key, text=True).returncode
    if status == 0:
        if args:  # Launching a Kimi shell alone cannot verify an API sign-in.
            mark_signed_in(store, row)
        if provider != "claude" or store.settings().get("claudeSwitchPreference") == "nextLaunch":
            select(store, provider, row["id"])
    return status


def run(args, store, secrets, zh, check_quota=None):
    if args.command == "plan":
        return run_plan(args, secrets, zh, check_quota)
    provider = args.provider
    action = args.profile_action
    if action in ("quotas", "reset"):
        return run_codex_account(args, store, secrets, zh)
    current = registry(store)
    profiles = [row for row in current["profiles"] if row["provider"] == provider]
    active = current["active"].get(provider)
    if action == "alias":
        identity = "default"
        if args.profile != "default":
            match = next((row for row in profiles if args.profile.casefold() in
                          (row["id"].casefold(), row["name"].casefold())), None)
            if match is None:
                raise ValueError("未找到该账户。" if zh else "Account profile was not found.")
            identity = match["id"]
        save_account_alias(store, provider, identity, args.alias, zh)
        print("账户标签已保存。" if zh else "Account label saved.")
        return 0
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
        method = args.method or METHODS[provider][0]
        if method not in METHODS[provider]:
            raise ValueError("This provider does not support the selected sign-in method")
        row = {"id": str(uuid.uuid4()), "name": name, "provider": provider, "loginMethod": method}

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
        profile = selected_profile(store, provider)
        env = profile_environment(store, secrets, profile, os.environ) if profile else os.environ
        if profile and profile["loginMethod"] == "apiKey" and provider in KEY_VARIABLES and not env.get(KEY_VARIABLES[provider]):
            raise ValueError("Sign in to this profile to save its API key before launching the CLI")
        return subprocess.run([executable, *forwarded], env=env).returncode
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
            if "signedIn" in state:
                state["signedIn"] = [identity for identity in (state["signedIn"] or ()) if identity != row["id"]]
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
            print(("配额认证方式" if zh else "Quota authentication") + " · " + (status["options"].get("authentication") or "automatic"))
            for key, value in status["options"].items():
                if key != "authentication" and value is not None:
                    print(f"{key} · {value}")
        return 0
    options = {"authentication": args.auth if args.auth != "automatic" else None} if args.auth else {}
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
    if kind == "kimi" and api_key and not api_key.startswith("sk-kimi-"):
        raise ValueError("Use a Kimi Code Console key starting with sk-kimi- for membership quota")
    cookie = read_secret("会话 Cookie：" if zh else "Session cookie: ") if args.cookie else None
    if kind == "cursor" and cookie:
        from portable_accounts import cookie_header
        cookie = cookie_header(cookie, "WorkosCursorSessionToken")
        if not cookie:
            raise ValueError("Use an authorized Cursor session cookie containing WorkosCursorSessionToken.")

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


def _codex_identity(limits, identity):
    account = obj(identity.get("account"))
    candidates = [secret(value) for value in (limits.get("accountId"), account.get("chatgptAccountId"))]
    workspace = candidates[0] or candidates[1]
    email = secret(account.get("email"))
    user = secret(identity.get("userId")) or (email.lower() if email else None)
    if (account.get("type") != "chatgpt" or not workspace or not user
            or (all(candidates) and candidates[0] != candidates[1])
            or any(ch.isspace() for ch in workspace + user)):
        return None
    scope = "".join(f"{len(value.encode('utf-8'))}:{value}" for value in (workspace, user))
    return hashlib.sha256(scope.encode("utf-8")).hexdigest()


def _codex_status(limits, identity, executable):
    account = obj(identity.get("account"))
    legacy = obj(limits.get("rateLimits"))
    catalogs = {key: obj(value) for key, value in obj(limits.get("rateLimitsByLimitId")).items()}
    if legacy:
        catalogs.setdefault(legacy.get("limitId") or "codex", legacy)
    windows = {}
    for key, bucket in sorted(catalogs.items()):
        for role in ("primary", "secondary"):
            row = obj(bucket.get(role))
            duration = integer(row.get("windowDurationMins"))
            title = PERIODS.get(duration) or (f"{duration}-minute limit" if duration else role.title() + " limit")
            if key != "codex":
                title = f"{bucket.get('limitName') or key} · {title}"
            reading = window(title, row.get("usedPercent"), row.get("resetsAt"), duration)
            if reading:
                windows.setdefault(title, reading)
    plan = secret(account.get("planType")) or secret(legacy.get("planType")) or secret(catalogs.get("codex", {}).get("planType"))
    status = _codex_empty_status(executable, None if windows else "The provider returned no quota windows.")
    status["windows"] = list(windows.values())
    if plan:
        plan = plan.lower().removeprefix("unified_")
        status["planName"] = {
            "free_tier": "Free", "prolite": "Pro Lite", "pro_lite": "Pro Lite",
            "pro+": "Pro+", "pro_plus": "Pro+", "team": "Teams",
        }.get(plan, plan.replace("_", " ").title())
    result = {"status": status}
    email = secret(account.get("email"))
    if email and email[0].isalnum():
        result["maskedLogin"] = email[0] + "•••@•••"
    credits = obj(limits.get("rateLimitResetCredits"))
    available = integer(credits.get("availableCount"))
    if available is not None:
        result["availableCredits"] = available
    if type(limits.get("ordinaryUsageAllowed")) is bool:
        result["ordinaryUsageAllowed"] = limits["ordinaryUsageAllowed"]
    if isinstance(credits.get("credits"), list):
        details = []
        for row in credits["credits"]:
            if not isinstance(row, dict) or row.get("status") != "available":
                continue
            expiry = measured_reset(row.get("expiresAt"))
            detail = {"expiryReported": expiry is not None or "expiresAt" in row and row["expiresAt"] is None}
            for key, value in (("title", secret(row.get("title"))),
                               ("grantedAt", measured_reset(row.get("grantedAt"))), ("expiresAt", expiry)):
                if value is not None:
                    detail[key] = value
            details.append(detail)
        result["resetCredits"] = details
    return result


def _codex_empty_status(executable, message):
    status = {"provider": "codex", "windows": []}
    if executable:
        status["executablePath"] = executable
    if message:
        status["message"] = message
    return status


RESET_OUTCOMES = {
    "reset": ("A reset credit was used and eligible limits were reset.", "已使用一份重置额度，符合条件的配额已重置。"),
    "nothingToReset": ("Codex reported no eligible quota window to reset.", "Codex 未报告可重置的配额周期。"),
    "noCredit": ("Codex reported no available reset credit.", "Codex 未报告可用的重置额度。"),
    "alreadyRedeemed": ("Codex already completed this reset attempt.", "Codex 已完成此重置操作。"),
}


def _codex_rpc(executable, environment, redeem=None):
    """Read Codex account status, optionally verifying the same connection before one consume."""
    results = queue.Queue(maxsize=1)
    sent = threading.Event()
    cancelled = threading.Event()
    with subprocess.Popen((executable, "app-server", "--listen", "stdio://"), stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
                          encoding="utf-8", env=environment) as process:
        def send(*requests):
            process.stdin.write("".join(json.dumps(request) + "\n" for request in requests))
            process.stdin.flush()

        def communicate():
            replies = {}
            try:
                send({"id": 1, "method": "initialize",
                      "params": {"clientInfo": {"name": "cli-token-usage", "version": "1.7.0"}}})
                for line in process.stdout:
                    try:
                        reply = obj(json.loads(line))
                    except ValueError:
                        continue
                    key = reply.get("id")
                    if key == 1 and "result" in reply and 1 not in replies:
                        replies[1] = True
                        send({"method": "initialized"}, {"id": 2, "method": "account/rateLimits/read"},
                             {"id": 3, "method": "account/read", "params": {"refreshToken": False}})
                    elif key in (2, 3) and key not in replies:
                        replies[key] = obj(reply.get("result"))
                        if not (2 in replies and 3 in replies):
                            continue
                        limits, identity = replies[2], replies[3]
                        if redeem is None:
                            results.put((limits, identity))
                            return
                        fingerprint, request_id = redeem
                        current = _codex_identity(limits, identity)
                        if not current or not hmac.compare_digest(current, fingerprint):
                            raise ValueError("The active Codex account changed. Review the reset again.")
                        if not integer(obj(limits.get("rateLimitResetCredits")).get("availableCount")):
                            raise ValueError("Codex no longer reports an available reset credit.")
                        if cancelled.is_set():
                            return
                        sent.set()
                        send({"id": 4, "method": "account/rateLimitResetCredit/consume",
                              "params": {"idempotencyKey": request_id}})
                    elif key == 4 and sent.is_set():
                        outcome = obj(reply.get("result")).get("outcome")
                        if isinstance(outcome, str) and outcome in RESET_OUTCOMES:
                            results.put(outcome)
                            return
                        break
            except (OSError, UnicodeError):
                pass
            except ValueError as error:
                results.put(error)
                return
            if redeem is None and (2 in replies or 3 in replies):
                results.put((replies.get(2, {}), replies.get(3, {})))
            else:
                results.put(None)

        thread = threading.Thread(target=communicate, daemon=True)
        thread.start()
        try:
            answer = results.get(timeout=22 if redeem else 12)
        except queue.Empty:
            cancelled.set()
            answer = None
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=2)
            thread.join(timeout=2)
    if isinstance(answer, ValueError):
        raise answer
    if answer is None:
        if sent.is_set():
            raise ValueError("Codex did not confirm the reset outcome. Refresh the account before trying again.")
        raise ValueError("The provider did not return account quota. Check your sign-in or API key.")
    return answer


def _codex_read(store, secrets, profile, base, executable):
    checked = (dt.datetime.now(dt.timezone.utc) - REFERENCE).total_seconds()
    fingerprint = None
    if not executable:
        reading = {"status": _codex_empty_status(None, "CLI executable not found.")}
    elif profile and profile["loginMethod"] != "native":
        reading = {"status": _codex_empty_status(executable, "Account subscription quota is unavailable for this API or cloud credential.")}
    else:
        try:
            env = profile_environment(store, secrets, profile, base) if profile else base
        except (OSError, ValueError, TypeError, KeyError):
            reading = {"status": _codex_empty_status(executable, "The selected account configuration is unavailable.")}
        else:
            try:
                from token_usage_agent import rust_executable
                binary = rust_executable()
                if binary:
                    data = subprocess.run([binary, "__codex-account", executable], env=env, stdout=subprocess.PIPE,
                                          stderr=subprocess.DEVNULL, check=True, timeout=17)
                    parsed = json.loads(data.stdout)
                    status = _codex_empty_status(executable, None if parsed["windows"] else "The provider returned no quota windows.")
                    status["windows"] = parsed["windows"]
                    if parsed.get("plan"):
                        status["planName"] = parsed["plan"]
                    reading = {"status": status}
                    for key, field in (("maskedLogin", "maskedLogin"), ("availableCredits", "credits"),
                                       ("ordinaryUsageAllowed", "ordinaryUsageAllowed"), ("resetCredits", "resetCredits")):
                        if parsed.get(field) is not None:
                            reading[key] = parsed[field]
                    fingerprint = parsed.get("fingerprint")
                else:
                    limits, identity = _codex_rpc(executable, env)
                    reading = _codex_status(limits, identity, executable)
                    fingerprint = _codex_identity(limits, identity)
            except (OSError, ValueError, TypeError, subprocess.SubprocessError):
                reading = {"status": _codex_empty_status(executable, "The provider did not return account quota. Check your sign-in or API key.")}
    reading["status"]["checkedAt"] = checked
    if fingerprint:
        reading["hostIdentityKey"] = hashlib.sha256(("host-settings:" + fingerprint).encode("utf-8")).hexdigest()
    if profile:
        reading["profileID"] = profile["id"]
    return reading, fingerprint


def codex_quota_rows(store, secrets, refresh=False, base=None, include_host_identity=False):
    """Read sanitized per-profile quota rows, refreshing once per account when requested."""
    base = os.environ if base is None else base
    current = registry(store)
    profiles = [None] + [row for row in current["profiles"] if row["provider"] == "codex"]
    if refresh:
        executable = find_executable("codex", base)
        def probe(profile):
            reading, _ = _codex_read(store, secrets, profile, base, executable)
            return {**reading, "isSelected": False, "label": "System default"}
        with ThreadPoolExecutor(max_workers=4) as pool:
            observations = list(pool.map(probe, profiles))

        def apply(state):
            latest = registry(store)
            valid = {row["id"] for row in latest["profiles"] if row["provider"] == "codex"}
            known = {row.get("profileID"): row for row in state.get("codexAccounts") or []}
            for item in observations:
                identity = item.get("profileID")
                if identity is None or identity in valid:
                    previous = known.get(identity, {})
                    status = item["status"]
                    if status.get("checkedAt", 0) >= previous.get("status", {}).get("checkedAt", 0):
                        known[identity] = item
            state["codexAccounts"] = [item for identity, item in known.items() if identity is None or identity in valid]
        state = store.mutate("observations.json", {}, apply)
        current = registry(store)
        profiles = [None] + [row for row in current["profiles"] if row["provider"] == "codex"]
    else:
        state = store.observations()

    readings = {(row.get("profileID") or "default"): row for row in state.get("codexAccounts") or []}
    selected = current["active"].get("codex") or "default"
    aliases = store.settings().get("codexAccountAliases") or {}
    output = []
    for profile in profiles:
        identity = profile["id"] if profile else "default"
        reading = readings.get(identity, {})
        label = aliases.get(identity) or (profile["name"] if profile else None) or reading.get("maskedLogin") or "System default"
        item = {"id": identity, "label": label, "status": reading.get("status") or _codex_empty_status(
            None, "Codex quota has not been checked yet."), "isSelected": selected == identity}
        for optional in ("availableCredits", "ordinaryUsageAllowed"):
            if optional in reading and reading[optional] is not None:
                item[optional] = reading[optional]
        if include_host_identity:
            identity = reading.get("hostIdentityKey")
            if not identity and isinstance(reading.get("accountFingerprint"), str):
                identity = hashlib.sha256(("host-settings:" + reading["accountFingerprint"]).encode("utf-8")).hexdigest()
            if identity:
                item["hostIdentityKey"] = identity
        output.append(item)
    return output


def _codex_profile(store, selector, require_native=False):
    if selector == "default":
        return None
    profile = next((row for row in registry(store)["profiles"]
                    if row["provider"] == "codex" and
                    selector.casefold() in (row["id"].casefold(), row["name"].casefold())), None)
    if profile is None or (require_native and profile["loginMethod"] != "native"):
        raise ValueError("Select a signed-in Codex account profile." if require_native else "Account profile was not found.")
    return profile


def _confirm_codex(message):
    print(message, file=sys.stderr, end=" ", flush=True)
    return sys.stdin.readline().strip().lower() == "yes"


def _codex_wire_date(seconds):
    return (REFERENCE + dt.timedelta(seconds=seconds)).isoformat(timespec="seconds").replace("+00:00", "Z")


def save_account_alias(store, provider, identity, value, zh):
    alias = None if value == "-" else value.strip() or None
    if alias and (len(alias) > 80 or any(unicodedata.category(ch) == "Cc" for ch in alias)):
        raise ValueError("账户标签最多 80 字符。" if zh else "Enter an account alias up to 80 characters.")

    def set_label(labels):
        if alias is None:
            labels.pop(identity, None)
        else:
            labels[identity] = alias

    def update_config(settings):
        if provider == "codex":
            aliases = settings.get("codexAccountAliases") or {}
            set_label(aliases)
            if aliases:
                settings["codexAccountAliases"] = aliases
            else:
                settings.pop("codexAccountAliases", None)
            return
        providers = settings.get("quotaAccountAliases") or {}
        aliases = providers.get(provider) or {}
        set_label(aliases)
        if aliases:
            providers[provider] = aliases
        else:
            providers.pop(provider, None)
        if providers:
            settings["quotaAccountAliases"] = providers
        else:
            settings.pop("quotaAccountAliases", None)

    store.mutate("settings.json", {}, update_config)


def run_codex_account(args, store, secrets, zh):
    action = args.profile_action
    if action == "quotas":
        rows = codex_quota_rows(store, secrets, refresh=not args.cached)
        settings = store.settings()
        for reading in rows:
            status = reading["status"]
            status["windows"] = quota_window_selection(status["windows"], settings).windows
        if args.json:
            for reading in rows:
                status = reading["status"]
                if status.get("checkedAt") is not None:
                    status["checkedAt"] = _codex_wire_date(status["checkedAt"])
                for quota in status["windows"]:
                    if quota.get("resetsAt") is not None:
                        quota["resetsAt"] = _codex_wire_date(quota["resetsAt"])
            print(json.dumps(rows, ensure_ascii=True, indent=2))
        else:
            for reading in rows:
                status = reading["status"]
                credit = ("重置额度" if zh else "Reset credits") + f" {reading.get('availableCredits', '—')}"
                print(" · ".join(field for field in (reading["label"], status.get("planName"), credit) if field))
                for quota in status["windows"]:
                    at = quota.get("resetsAt")
                    reset = " · " + _codex_wire_date(at) if at is not None else ""
                    print(f"  {quota['name']} · {100 - quota['usedPercent']:g}% " + ("剩余" if zh else "remaining") + reset)
                if status.get("message"):
                    print("  " + status["message"])
        return 0

    if action == "reset" and not (sys.stdin.isatty() and sys.stderr.isatty()):
        raise ValueError("重置需要在交互式终端中确认两次。" if zh else
                         "Reset requires two confirmations in an interactive terminal.")
    profile = _codex_profile(store, args.profile, require_native=True)
    identity = profile["id"] if profile else "default"

    executable = find_executable("codex", os.environ)
    reading, fingerprint = _codex_read(store, secrets, profile, os.environ, executable)
    available = reading.get("availableCredits", 0)
    if not (executable and fingerprint and available > 0):
        raise ValueError("Codex 未报告拥有可用重置额度的已验证账户。" if zh else
                         "Codex did not report a verified account with an available reset credit.")
    label = ((store.settings().get("codexAccountAliases") or {}).get(identity)
             or (profile["name"] if profile else None) or reading.get("maskedLogin") or "System default")
    expires = time.monotonic() + 180
    if not _confirm_codex(f"请确认账户 {label}，可用重置额度 {available}。输入 yes 继续。" if zh else
                          f"Review {label} with {available} reset credits. Type yes to continue."):
        return 0
    if not _confirm_codex(f"现在为 {label} 使用一份重置额度？输入 yes 确认使用。" if zh else
                          f"Use one reset credit for {label} now? Type yes to redeem."):
        return 0
    if time.monotonic() >= expires:
        raise ValueError("请启动新的 Codex 重置确认。" if zh else "Start a new review before resetting Codex quota.")
    profile = _codex_profile(store, identity, require_native=True)
    env = profile_environment(store, secrets, profile, os.environ) if profile else os.environ
    outcome = _codex_rpc(executable, env, redeem=(fingerprint, str(uuid.uuid4())))
    print(RESET_OUTCOMES[outcome][int(zh)])
    try:
        codex_quota_rows(store, secrets, refresh=True)
    except (OSError, ValueError, TypeError, subprocess.SubprocessError):
        pass
    return 0
