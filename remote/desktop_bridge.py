"""Private desktop protocol backed by the same data and collectors as the portable CLI."""

import contextlib
from concurrent.futures import ThreadPoolExecutor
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
from urllib.parse import urlsplit
import uuid

import portable_accounts
import portable_profiles
import token_usage as usage

MAX_REQUEST = 1_048_576
THEMES = ("system", "dark", "light")
PERIODS = ("all", "today", "week", "month", "custom")
MODEL_FIELDS = ("name", "tokens", "input", "output", "cost", "cacheHit", "cacheMiss", "cacheWrite",
                "cacheTokens", "reasoning", "cacheHitRate", "events", "recent")
SECTIONS = ("activitySummary", "usageSummary", "dailyActivity", "tokenDistribution", "providers",
            "subscriptionQuota", "dailyUsage", "byModel", "byProject", "cursorAccount", "modelCosts",
            "recentConversations")
TOKEN_SECTIONS = ("cards", "heatmap", "trend", "models")
BUCKET_METRICS = ("total", "input", "output", "cacheHit", "cacheWrite", "reasoning")
ACCOUNT_URLS = {
    "codex": "https://chatgpt.com/codex/settings/usage",
    "claude": "https://claude.ai/settings/usage",
    "antigravity": "https://antigravity.google/",
    "grok": "https://grok.com/",
    "cursor": "https://grok.com/dashboard",
    "opencode": "https://opencode.ai/",
    "zcode": "https://z.ai/subscribe",
    "kimi": "https://www.kimi.ai/membership/pricing",
    "devin": "https://app.devin.ai/",
    "minimax": "https://platform.minimax.io/",
    "qoder": "https://qoder.com/",
    "qoder-cn": "https://qoder.com.cn/",
}


def object_value(value, name):
    if not isinstance(value, dict):
        raise ValueError(f"{name} must be an object.")
    return value


def enum_value(value, options, name):
    if value not in options:
        raise ValueError(f"Invalid {name}.")
    return value


def integer_value(value, minimum, maximum, name):
    if type(value) is not int or not minimum <= value <= maximum:
        raise ValueError(f"{name} must be between {minimum} and {maximum}.")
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


def id_list(value, options, name):
    if value is None:
        return None
    if not isinstance(value, list) or len(value) > len(options):
        raise ValueError(f"Invalid {name}.")
    result = [enum_value(item, options, name) for item in value]
    if len(set(result)) != len(result):
        raise ValueError(f"{name} must be distinct.")
    return result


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


def date_bound(value):
    return usage.date_bound(string_value(value, "date", 70))


def range_bounds(period, start=None, end=None):
    today = dt.datetime.now().astimezone().date()
    if period == "all":
        return None, None
    if period == "custom":
        if not start or not end:
            raise ValueError("Choose both dates for a custom range.")
        lower, upper = date_bound(start), date_bound(end)
        if lower >= upper:
            raise ValueError("The start date must precede the end date.")
        return lower, upper
    days = {"today": 1, "week": 7, "month": 30}[period]
    first = today - dt.timedelta(days=days - 1)
    tomorrow = today + dt.timedelta(days=1)
    return dt.datetime.combine(first, dt.time()).astimezone(), dt.datetime.combine(tomorrow, dt.time()).astimezone()


def chart_buckets(rows, start, end, period, months, hourly=True):
    today = dt.datetime.now().astimezone().date()
    first = start.astimezone().date() if start else today - dt.timedelta(days=29)
    last = (end - dt.timedelta(microseconds=1)).astimezone().date() if end else today
    first = max(first, last - dt.timedelta(days=364))
    if period == "all":
        index = today.year * 12 + today.month - 1 - months
        year, month_index = divmod(index, 12)
        previous = (dt.date(year + (month_index == 11), (month_index + 1) % 12 + 1, 1)
                    - dt.timedelta(days=1))
        anniversary = dt.date(year, month_index + 1, min(today.day, previous.day))
        activity_start = anniversary + dt.timedelta(days=1)
    else:
        activity_start = first
    day_values, hour_values = {}, {}
    for row in rows:
        stamp = row["_desktopDate"]
        if not stamp:
            continue
        stamp = stamp.astimezone()
        day = stamp.date()
        if not min(activity_start, first) <= day <= last:
            continue
        daily = day_values.setdefault(day, {})
        hours = (hour_values.setdefault(stamp.replace(minute=0, second=0, microsecond=0).isoformat(), {})
                 if hourly and first <= day <= last else None)
        for key in BUCKET_METRICS:
            value = usage.measure(row, key)
            if value is None:
                continue
            daily[key] = min(usage.agent.MAX_COUNT, daily.get(key, 0) + value)
            if hours is not None:
                hours[key] = min(usage.agent.MAX_COUNT, hours.get(key, 0) + value)

    def bucket(date, values):
        return {"date": date, **{key: values.get(key) for key in BUCKET_METRICS}}

    def calendar_days(begin):
        for offset in range((last - begin).days + 1):
            day = begin + dt.timedelta(days=offset)
            yield bucket(day.isoformat(), day_values.get(day, {}))

    if hourly and period == "today":
        cursor = start.astimezone(dt.timezone.utc)
        while cursor < end:
            hour_values.setdefault(cursor.astimezone().isoformat(), {})
            cursor += dt.timedelta(hours=1)
    return (list(calendar_days(first)), list(calendar_days(activity_start)),
            [bucket(date, hour_values[date]) for date in sorted(hour_values, key=dt.datetime.fromisoformat)])


def settings_patch(edit, patch):
    for key, value in patch.items():
        if key in ("showMenuBar", "showDock", "refreshPricesAutomatically", "installUpdatesAutomatically"):
            edit[key] = bool_value(value, key)
        elif key == "language":
            edit[key] = enum_value(value, ("english", "simplifiedChinese", "system"), "language")
        elif key in ("theme", "menuTheme"):
            edit[key] = enum_value(value, THEMES, "theme")
        elif key == "surfaceAppearance":
            surfaces = object_value(value, "materials")
            if set(surfaces) - {"app", "menu"}:
                raise ValueError("Invalid desktop material.")
            edit.setdefault(key, {})
            if edit[key] is None:
                edit[key] = {}
            edit[key].update({surface: enum_value(material, ("standard", "glass", "clearGlass"), "material")
                              for surface, material in surfaces.items()})
        elif key == "logoStyle":
            edit[key] = enum_value(value, ("official", "monochrome"), "provider icons")
        elif key == "appIcon":
            edit[key] = enum_value(value, ("dark", "light"), "app icon")
        elif key == "calendarMonths":
            usage.set_overview_calendar_months(edit, integer_value(value, 3, 12, "Overview calendar months"))
        elif key == "menuCalendarMonths":
            edit[key] = integer_value(value, 3, 12, "Menu calendar months")
        elif key == "modelUsageColumns":
            edit[key] = id_list(value, MODEL_FIELDS, "model columns")
        elif key == "providerOrder":
            edit[key] = id_list(value, usage.PROVIDERS, "provider order")
        elif key == "claudeSwitchPreference":
            edit[key] = enum_value(value, ("ask", "nextLaunch"), "Claude Code account switching")
        elif key in ("hostViewOrigins", "quotaAccountHostPreferences"):
            current = dict(edit.get(key) or {})
            configured = {"remote:" + item["destination"] for item in edit.get("remoteHosts", [])}
            for field, item in object_value(value, key).items():
                origin = origin_value(item)
                if origin.startswith("remote:") and origin not in configured:
                    raise ValueError("Choose a configured SSH host.")
                if key == "hostViewOrigins":
                    enum_value(field, ("settings", "menuPlans", "widgets"), "host selection surface")
                elif origin == "all" or not re.fullmatch(r"[a-z0-9-]+:[0-9a-f]{64}", field):
                    raise ValueError("Choose a configured host for this account.")
                current[field] = origin
            edit[key] = current
        elif key == "hostCLISwitches":
            saved = dict(edit.get(key) or {})
            for address, changes in object_value(value, "host CLI switches").items():
                host, _, provider = address.partition("/")
                if origin_value(host) == "all":
                    raise ValueError("Choose a specific host.")
                enum_value(provider, usage.PROVIDERS, "provider")
                fields = dict(saved.get(address) or {})
                for field, enabled in object_value(changes, "CLI switches").items():
                    enum_value(field, ("usageEnabled", "quotaVisible"), "CLI switch")
                    if bool_value(enabled, field):
                        fields.pop(field, None)
                    else:
                        fields[field] = False
                if fields:
                    saved[address] = fields
                else:
                    saved.pop(address, None)
            edit[key] = saved or None
        elif key == "liveSpeedSeconds":
            seconds = usage.duration(value) if isinstance(value, str) else value
            edit[key] = integer_value(seconds, 15, 60, "live output interval")
        elif key == "polling":
            polling = edit["polling"] = dict(edit.get("polling") or {})
            for provider, fields in object_value(value, "polling").items():
                choices = usage.PROVIDERS if provider == "all" else (enum_value(provider, usage.PROVIDERS, "provider"),)
                for choice in choices:
                    current = {**usage.polling_for(edit, choice)}
                    for field, amount in object_value(fields, "polling interval").items():
                        enum_value(field, ("usageSeconds", "quotaSeconds"), "polling kind")
                        current[field] = (None if amount is None else usage.duration(amount) if isinstance(amount, str)
                                          else integer_value(amount, 15, 86_400, "Polling seconds"))
                    polling[choice] = current
        elif key == "menuBarOptions":
            current = {**usage.MENU_DEFAULTS, **(edit.get(key) or {})}
            for field, item in object_value(value, "menu options").items():
                enums = {"label": ("iconOnly", "tokensToday", "spendToday", "spendTotal", "quota"),
                         "density": ("compact", "detailed"), "measure": ("used", "remaining"),
                         "quotaWindowPreference": ("fiveHour", "other"),
                         "order": ("configured", "mostUsed", "nearestReset", "name"),
                         "menuTab": ("plans", "tokens"), "tokenTrend": ("day", "week", "month", "total"),
                         "textLayout": ("single", "double")}
                if field in enums:
                    current[field] = enum_value(item, enums[field], field)
                elif field == "showPlanQuota":
                    usage.set_menu_plan_quota(current, bool_value(item, field))
                elif field in ("showStatusQuota", "showMultipleAccountLabels", "showLiveSpeed"):
                    current[field] = bool_value(item, field)
                elif field in ("customOrder", "visibleProviders"):
                    current[field] = id_list(item, usage.PROVIDERS, field)
                elif field == "statusQuotaProviders":
                    current[field] = id_list(item, usage.QUOTA_PROVIDERS, field)
                elif field == "tokenHost":
                    current[field] = origin_value(item)
                elif field == "tokenDisplay":
                    sections = {name: True for name in TOKEN_SECTIONS}
                    sections.update(current.get(field) or {})
                    for section, visible in object_value(item, "menu token sections").items():
                        sections[enum_value(section, TOKEN_SECTIONS, "menu section")] = bool_value(visible, section)
                    current[field] = sections
                else:
                    raise ValueError("Unknown menu option.")
            edit[key] = current
        elif key == "dashboardFilters":
            current = {"window": "all", "origin": "all", **(edit.get(key) or {})}
            filters = object_value(value, "dashboard filters")
            for field in filters:
                enum_value(field, ("window", "period", "origin", "from", "until", "customRange"), "dashboard filter")
            if "window" in filters or "period" in filters:
                current["window"] = enum_value(filters.get("window", filters.get("period")), PERIODS, "period")
            if "origin" in filters:
                current["origin"] = origin_value(filters["origin"])
            if "from" in filters or "until" in filters:
                start, end = range_bounds("custom", filters.get("from"), filters.get("until"))
                current["customRange"] = {"start": (start - usage.REFERENCE).total_seconds(),
                                          "duration": (end - start).total_seconds()}
            if "customRange" in filters:
                period = filters["customRange"]
                if period is None:
                    current.pop("customRange", None)
                else:
                    interval = object_value(period, "custom range")
                    start = interval.get("start")
                    duration = interval.get("duration")
                    if type(start) not in (int, float) or type(duration) not in (int, float) \
                            or not -3_100_000_000 <= start <= 253_000_000_000 or not 0 < duration <= 3_153_600_000:
                        raise ValueError("Invalid custom range.")
                    current["customRange"] = {"start": start, "duration": duration}
            edit[key] = current
        elif key == "dashboardOptions":
            current = {"enabled": False, **(edit.get(key) or {})}
            for field, item in object_value(value, "dashboard options").items():
                if field == "enabled":
                    current[field] = bool_value(item, field)
                elif field in ("overall", "provider"):
                    section = {"sectionOrder": [], "hiddenSections": [], "density": "comfortable", "columns": "automatic",
                               **(current.get(field) or {})}
                    for layout, change in object_value(item, "dashboard layout").items():
                        if layout in ("sectionOrder", "hiddenSections"):
                            section[layout] = id_list(change, SECTIONS, layout) or []
                        elif layout == "density":
                            section[layout] = enum_value(change, ("compact", "comfortable"), layout)
                        elif layout == "columns":
                            section[layout] = enum_value(change, ("automatic", "single", "double"), layout)
                        elif layout == "sectionWidths":
                            widths = dict(section.get(layout) or {})
                            for section_id, width in object_value(change, "section widths").items():
                                enum_value(section_id, SECTIONS, "dashboard section")
                                if width is None:
                                    widths.pop(section_id, None)
                                else:
                                    widths[section_id] = enum_value(width, ("half", "full"), "section width")
                            section[layout] = widths
                        else:
                            raise ValueError("Invalid dashboard layout field.")
                    current[field] = section
                else:
                    raise ValueError("Unknown dashboard option.")
            edit[key] = current
        elif key == "updateManifestURL":
            if value is not None:
                url = urlsplit(string_value(value, "update URL"))
                if url.scheme != "https" or not url.hostname or url.username or url.password:
                    raise ValueError("Use an HTTPS update URL.")
            edit[key] = value
        else:
            raise ValueError("Unknown desktop setting.")


def desktop_quota(status, config):
    windows = [{**window, "resetsAt": usage.read_storage_date(window.get("resetsAt"))}
               for window in status.get("windows", [])]
    selected = portable_accounts.quota_window_selection(windows, config)
    return {**status, "windows": selected.windows, "primaryWindow": selected.primary,
            "nextReset": usage.read_storage_date(selected.next_reset), "checkedAt": usage.read_storage_date(status.get("checkedAt"))}


class DesktopBridge:
    def __init__(self, store):
        self.store = store
        self.secrets = usage.Store(store.root / "Credentials")
        self.collector = usage.Collector(store)
        self.record_revision = None
        self.cached_records = []
        self.counts_by_origin = {}
        self.analytics_cache = None
        self.speed_cache = None
        self.live_speed = {}
        self.price_revision = None
        self.cached_prices = portable_accounts.PriceIndex({})
        self.session_cache_key = None
        self.session_cache_results = []
        self.tray_cache = None
        self.tray_report_cache = None
        self.local_host_cache = None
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
            counts = {}
            for row in rows:
                row["_desktopDate"] = usage.as_date(row.get("timestamp"))
                providers = counts.setdefault(row.get("origin") or "", {})
                name = row["provider"]
                providers[name] = providers.get(name, 0) + 1
            self.cached_records = rows
            self.counts_by_origin = counts
            self.record_revision = revision
        return self.cached_records

    def prices(self):
        revision = self.revision("prices.json")
        if self.price_revision != revision:
            self.cached_prices = portable_accounts.PriceIndex(self.store.read("prices.json", {}))
            self.price_revision = revision
        return self.cached_prices

    def query(self, params, config):
        selected = params.get("provider")
        if selected is not None and selected != "all":
            enum_value(selected, usage.PROVIDERS, "provider")
        else:
            selected = None
        origin = origin_value(params.get("origin", "all"))
        period = enum_value(params.get("period", params.get("window", "all")), PERIODS, "period")
        lower, upper = range_bounds(period, params.get("from"), params.get("until"))
        visible = usage.overview_providers(config, selected)
        search = string_value(params.get("search", ""), "search", 512, True).casefold()
        return selected, origin, period, lower, upper, visible, search

    @staticmethod
    def includes_origin(record, origin):
        return origin == "all" or (not record.get("origin") if origin == "local"
                                    else record.get("origin") == origin[7:])

    def scoped_rows(self, query, rows, config):
        _, origin, _, lower, upper, visible, search = query
        for row in rows:
            stamp = row["_desktopDate"]
            if row["provider"] not in visible or not self.includes_origin(row, origin):
                continue
            if not usage.host_cli_switch(config, row["provider"], row.get("origin"), "usageEnabled"):
                continue
            if ((lower or upper) and not stamp or lower and stamp < lower or upper and stamp >= upper):
                continue
            if search and not any(search in row.get(key, "").casefold()
                                  for key in ("model", "project", "title", "conversationID", "agentID")):
                continue
            yield row

    @staticmethod
    def project_query(params):
        project = params.get("project")
        if project is None:
            return None
        return (string_value(project, "project", empty=True),
                origin_value(params.get("projectOrigin") or "all"))

    def project_rows(self, rows, project, inventory):
        if project is None:
            return rows
        path, origin = project
        _, family = usage.conversation_hierarchy(rows, inventory)
        paths = {usage.conversation_key(row): row["project"] for row in inventory if row.get("project")}
        for row in rows:
            key = usage.conversation_key(row)
            if row.get("project") and not row.get("agentID") and key == family(row):
                paths.setdefault(key, row["project"])
        for row in rows:
            if row.get("project"):
                paths.setdefault(family(row), row["project"])
        return [row for row in rows if self.includes_origin(row, origin) and paths.get(family(row), "") == path]

    def dispatch(self, method, params):
        if not isinstance(method, str):
            raise ValueError("Invalid desktop operation.")
        operations = {"snapshot": self.snapshot, "conversations": self.conversations, "refresh": self.refresh,
                      "settings": self.settings, "sources": self.sources, "accounts": self.accounts,
                      "quota": self.quota, "ssh": self.ssh, "pricing": self.pricing, "hostSettings": self.host_settings,
                      "transfer": self.transfer, "reset": self.reset, "cursor": self.cursor, "tray": self.tray,
                      "trayStatus": self.tray_status, "remotePolling": self.remote_polling, "liveSpeed": self.live_output}
        if method not in operations:
            raise ValueError("Unknown desktop operation.")
        return operations[method](object_value(params, "parameters"))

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

    def analytics(self, params, config, state, catalog, order, speed_only=False):
        query = self.query(params, config)
        _, origin, period, lower, upper, visible, search = query
        sort = enum_value(params.get("sort", "tokens"), MODEL_FIELDS, "model sort")
        ascending = params.get("ascending")
        if ascending is not None:
            bool_value(ascending, "sort direction")
        months = 12 if bool_value(params.get("adaptiveActivity", False), "adaptive activity calendar") else usage.activity_calendar_months(config)
        records = self.records()
        project = self.project_query(params)
        inventory = state.get("inventory") or ()
        # Only inventory parent links can change the analytics without a usage or pricing change.
        parents = tuple((usage.conversation_key(row), row.get("parentConversationID"), row.get("project"))
                        for row in inventory if row.get("parentConversationID") or row.get("project"))
        key = (self.record_revision, self.price_revision, tuple(order), frozenset(visible), origin,
               period, lower, upper, search, sort, ascending, months, dt.date.today(), parents, project,
               config.get("hostCLISwitches"))
        cached = self.speed_cache if speed_only else self.analytics_cache
        if cached and cached[0] == key:
            return cached[1]
        rows = list(self.scoped_rows(query, records, config))
        project_options = {(row["project"], row.get("origin") or "") for source in (rows, inventory)
                           for row in source if row.get("project") and row.get("provider") in visible
                           and self.includes_origin(row, origin)}
        rows = self.project_rows(rows, project, inventory)
        workspace_projects = [{"path": path, "origin": host} for path, host in sorted(project_options)]
        if speed_only:
            result = {"outputSpeed": usage.output_token_speed(rows), "workspaceProjects": workspace_projects}, {}
            self.speed_cache = key, result
            return result
        report = usage.build_report("overview", rows, catalog, order)
        models = usage.build_report("models", rows, catalog, order, sort_by=sort,
                                    ascending=ascending, include_summary=False)["rows"]
        projects = []
        families = usage.conversation_hierarchy(rows, state.get("inventory") or ())[1]
        for project, events in usage.group(rows, lambda row: row.get("project")).items():
            if project:
                projects.append({"name": project, "project": project, "usage": usage.summarize(events, catalog),
                                 "conversationCount": len({families(row) for row in events}),
                                 "latest": max((row["timestamp"] for row in events if row.get("timestamp")),
                                               default=None)})
        projects.sort(key=lambda row: (-row["usage"]["total"]["sum"], row["project"].casefold()))
        daily, activity, hourly = chart_buckets(rows, lower, upper, period, months)
        result = {
            "summary": report["summary"], "models": models, "projects": projects,
            "conversationCount": len({families(row) for row in rows if any(row["tokens"].values())}),
            "activeDays": len({row["_desktopDate"].astimezone().date() for row in rows
                               if row["_desktopDate"] and any(row["tokens"].values())}),
            "daily": daily, "activity": activity, "hourly": hourly,
            "workspaceProjects": workspace_projects,
        }, {item["provider"]: item["usage"] for item in report["rows"]}
        self.analytics_cache = key, result
        return result

    def snapshot(self, params):
        config = self.store.settings()
        state = self.store.observations()
        catalog = self.prices()
        order = usage.display_order(config)
        origin = origin_value(params.get("origin", "all"))
        selected = params.get("provider")
        content = enum_value(params.get("content", "analytics"), ("analytics", "speed", "management"), "snapshot content")
        analytics, usage_rows = ({}, {}) if content == "management" else self.analytics(
            params, config, state, catalog, order, speed_only=content == "speed")
        cursor_credentials = (usage.cursor_usage_credentials(self.store)
                              if selected == "cursor" or state.get("cursorAccountUsage")
                              or (state["accounts"].get("cursor") or {}).get("windows") else (None, None, None))
        cursor_report, cursor_message = usage.cached_cursor_dashboard(state, cursor_credentials)
        visible = usage.overview_providers(config)
        quotas = [desktop_quota(row, config) for row in usage.account_rows(state, None, self.store, cursor_credentials)
                  if row["provider"] in visible and usage.host_cli_switch(config, row["provider"], None, "quotaVisible")]
        quota_rows = {item["provider"]: item for item in quotas}
        sources = self.source_rows(state, config, order)
        hosts = [{"destination": item["destination"], "status": state["remoteStatus"].get(item["destination"])}
                 for item in config["remoteHosts"]]
        wants_host_settings = bool_value(params.get("hostViews", False), "include host settings")
        menu_origin = (config.get("hostViewOrigins") or {}).get("menuPlans", "local")
        dashboard_needs_hosts = content == "analytics" and origin != "local" and bool(hosts)
        host_views = (self.host_views(state, config, sources, cursor_credentials)
                      if wants_host_settings or menu_origin != "local" or dashboard_needs_hosts else [])
        management_accounts = self.host_accounts(host_views, config, (config.get("hostViewOrigins") or {}).get("settings", "local"))
        menu_accounts = self.host_accounts(host_views, config, menu_origin, quota_only=True)
        dashboard_accounts = self.host_accounts(host_views, config, origin, quota_only=True) if dashboard_needs_hosts else None
        codex_accounts = self.codex_accounts(config)
        status_quotas = self.status_quotas(config, quota_rows, codex_accounts, menu_accounts)
        return {
            "revision": str(hash(tuple(self.revision(name) for name in
                                      ("usage.json", "observations.json", "prices.json", "settings.json")))),
            **analytics, "settings": config, "quotas": quotas,
            "providers": [{"id": provider, "name": usage.NAMES[provider], "usage": usage_rows.get(provider),
                           "quota": quota_rows.get(provider), "supportsUsage": provider in usage.USAGE_PROVIDERS,
                           "supportsQuota": provider in usage.QUOTA_PROVIDERS, "managed": provider in portable_profiles.METHODS,
                           "statusQuotaName": usage.status_quota_name(provider),
                           "methods": portable_profiles.METHODS.get(provider, []), "inlineMethods": (
                               ["geminiKey"] if provider == "antigravity" else
                               ["apiKey"] if provider == "codex" or provider in portable_profiles.KEY_VARIABLES else []),
                           "accountURL": ACCOUNT_URLS.get(provider)}
                          for provider in order],
            "planQuota": usage.plan_allowance(config, quotas) if not origin.startswith("remote:") else [],
            "sources": sources, "hosts": hosts, "profiles": self.profiles(),
            "hostViews": host_views if wants_host_settings else [], "hostedAccounts": management_accounts,
            "menuAccounts": menu_accounts,
            "dashboardAccounts": dashboard_accounts,
            "codexAccounts": codex_accounts,
            "trayLabel": self.tray_label(config, catalog, status_quotas),
            "statusQuotaProviderIDs": [provider for provider, _ in status_quotas],
            "scannedAt": usage.read_storage_date(state.get("scannedAt")),
            "cursorUsage": self.cursor_report(cursor_report),
            "cursorImportedUsage": self.cursor_report(state.get("cursorImportedUsage")),
            "cursorMessage": cursor_message,
        }

    def tray_status(self, params):
        config = self.store.settings()
        menu = {**usage.MENU_DEFAULTS, **(config.get("menuBarOptions") or {})}
        label = None
        if config.get("showMenuBar", True) and menu["label"] != "iconOnly":
            if menu["label"] != "quota":
                label = self.tray_label(config, self.prices(), [])
            elif usage.status_quota_enabled(menu) and menu.get("statusQuotaProviders") != []:
                state = self.store.observations()
                quotas = {row["provider"]: desktop_quota(row, config) for row in usage.account_rows(state, None, self.store)
                          if (config.get("sourceOptions") or {}).get(row["provider"], {}).get("mode") != "removed"}
                origin = (config.get("hostViewOrigins") or {}).get("menuPlans", "local")
                hosted = None
                if origin != "local":
                    sources = self.source_rows(state, config, usage.display_order(config))
                    credentials = usage.cursor_usage_credentials(self.store)
                    hosted = self.host_accounts(self.host_views(state, config, sources, credentials), config, origin, quota_only=True)
                codex = self.codex_accounts(config)
                label = self.tray_label(config, {}, self.status_quotas(config, quotas, codex, hosted))
        return {"settings": config, "trayLabel": label}

    def tray_label(self, config, catalog, status_quotas):
        menu = {**usage.MENU_DEFAULTS, **(config.get("menuBarOptions") or {})}
        label = menu["label"]
        if label in ("tokensToday", "spendToday", "spendTotal"):
            origin = menu.get("tokenHost") or "all"
            if origin not in ("all", "local") and (not isinstance(origin, str) or not origin.startswith("remote:")):
                return None
            providers = usage.overview_providers(config)
            now = dt.datetime.now().astimezone().date()
            records = self.records()
            key = (self.record_revision, self.price_revision, label, origin, now, frozenset(providers), config.get("hostCLISwitches"))
            if self.tray_cache is not None and self.tray_cache[0] == key:
                return self.tray_cache[1]
            rows = [row for row in records if row["provider"] in providers
                    and usage.host_cli_switch(config, row["provider"], row.get("origin"), "usageEnabled")
                    and self.includes_origin(row, origin) and (label == "spendTotal" or row["_desktopDate"]
                    and row["_desktopDate"].astimezone().date() == now)]
            if label == "tokensToday":
                amounts = [amount for row in rows if (amount := usage.record_total(row["tokens"])) is not None]
                text = f"{sum(amounts):,} Token" if amounts else None
            else:
                summary = usage.summarize(rows, catalog)["cost"]
                text = (f"${summary['estimatedUSD']:,.2f}" + (" +" if summary["unpricedEvents"] else "")
                        if summary["pricedEvents"] else None)
            self.tray_cache = key, text
            return text
        return " · ".join(f"{usage.status_quota_name(provider)} {min(100, max(0, percent)):.1f}".removesuffix(".0") + "%"
                          for provider, percent in status_quotas) or None

    def status_quotas(self, config, quotas, codex_accounts, menu_accounts):
        menu = config["menuBarOptions"]
        selected = menu.get("statusQuotaProviders")
        if menu["label"] != "quota" or not usage.status_quota_enabled(menu) or selected == []:
            return []
        names = selected if selected is not None else menu.get("visibleProviders")
        order = tuple(dict.fromkeys([*(menu.get("customOrder") or []), *usage.display_order(config)]))

        groups = {}
        if menu_accounts is None:
            for provider, status in quotas.items():
                if (usage.polling_for(config, provider).get("quotaSeconds")
                        and usage.host_cli_switch(config, provider, None, "quotaVisible")):
                    groups[provider] = [{"status": status, "origin": "local"}]
            signed = [row for row in codex_accounts if row["status"].get("primaryWindow")]
            if signed and "codex" in groups:
                groups["codex"] = signed
        else:
            for row in menu_accounts:
                if row["quotaEnabled"]:
                    groups.setdefault(row["provider"], []).append(row)

        choices = []
        for provider in order:
            if names is not None and provider not in names:
                continue
            rows = [row for row in groups.get(provider, []) if row["status"].get("primaryWindow")]
            if not rows:
                continue
            chosen = next((row for row in rows if row.get("isSelected")), rows[0])
            choices.append((provider, chosen["status"]))
        if menu["order"] == "mostUsed":
            choices.sort(key=lambda entry: -entry[1]["primaryWindow"]["usedPercent"])
        elif menu["order"] == "nearestReset":
            choices.sort(key=lambda entry: usage.as_date(entry[1].get("nextReset"))
                         or dt.datetime.max.replace(tzinfo=dt.timezone.utc))
        elif menu["order"] == "name":
            choices.sort(key=lambda entry: usage.NAMES[entry[0]].casefold())
        if selected is None and not menu.get("showMultipleAccountLabels"):
            choices = choices[:1]
        return [(provider, status["primaryWindow"]["usedPercent"]) for provider, status in choices]

    def tray(self, params):
        config = self.store.settings()
        menu = config.get("menuBarOptions") or {}
        origin = origin_value(params.get("origin") or menu.get("tokenHost") or "all")
        trend = enum_value(params.get("trend") or menu.get("tokenTrend") or "week",
                           ("day", "week", "month", "total"), "tray period")
        now = dt.datetime.now().astimezone()
        records = self.records()
        catalog = self.prices()
        visible = usage.overview_providers(config)
        months = usage.activity_calendar_months(config, menu=True)
        key = (self.record_revision, self.price_revision, frozenset(visible), months, origin, trend, now.date(),
               config.get("hostCLISwitches"))
        if self.tray_report_cache and self.tray_report_cache[0] == key:
            return self.tray_report_cache[1]
        rows = [row for row in records if row["provider"] in visible and self.includes_origin(row, origin)
                and usage.host_cli_switch(config, row["provider"], row.get("origin"), "usageEnabled")]
        windows = {"day": now.date(), "week": now.date() - dt.timedelta(days=6),
                   "month": now.date() - dt.timedelta(days=29)}
        recent = {period: [] for period in windows}
        totals = {}
        for row in rows:
            stamp = row["_desktopDate"]
            if not stamp or stamp > now:
                continue
            local = stamp.astimezone().date()
            for period, since in windows.items():
                if local >= since:
                    recent[period].append(row)
            tokens = usage.record_total(row["tokens"])
            if tokens is not None:
                totals[local] = totals.get(local, 0) + tokens
        cards = {period: usage.summarize(events, catalog) for period, events in recent.items()}
        _, activity, _ = chart_buckets(rows, None, None, "all", months, hourly=False)
        if trend == "total":
            first = min(totals, default=now.date())
            days = (now.date() - first).days + 1
            step = max(1, (days + 59) // 60)
            grouped = {}
            for date, value in totals.items():
                index = (date - first).days // step
                grouped[index] = grouped.get(index, 0) + value
            points = [{"date": (first + dt.timedelta(days=i * step)).isoformat(),
                       "total": min(grouped[i], usage.agent.MAX_COUNT) if i in grouped else None}
                      for i in range((days + step - 1) // step)] if totals else []
        else:
            period = "today" if trend == "day" else trend
            lower, upper = range_bounds(period)
            daily, _, hourly = chart_buckets(recent[trend], lower, upper, period, months, hourly=trend == "day")
            points = hourly if trend == "day" else daily
        selected = rows if trend == "total" else recent[trend]
        counts = {}
        for row in selected:
            value = usage.record_total(row["tokens"])
            if value is not None:
                model = row.get("model") or "Unknown model"
                counts[model] = counts.get(model, 0) + value
        total = sum(counts.values())
        models = [{"name": model, "tokens": min(value, usage.agent.MAX_COUNT), "share": value / total}
                  for model, value in sorted(counts.items(), key=lambda item: (-item[1], item[0].casefold())) if value > 0]
        result = {"cards": cards, "trend": points, "models": models,
                  "activity": activity, "activeDays": len([value for value in totals.values() if value > 0])}
        self.tray_report_cache = key, result
        return result

    def source_rows(self, state, config, order):
        options = config.get("sourceOptions") or {}
        self.records()
        providers_seen = set(self.counts_by_origin.get("", {}))
        providers_seen.update(row["provider"] for row in state.get("inventory") or [] if not row.get("origin"))
        for key, row in state["sources"].items():
            if row.get("detected") or row.get("files") or row.get("events"):
                providers_seen.add(key)
        providers_seen.update(key for key, item in state.get("accounts", {}).items()
                              if item.get("executablePath") or item.get("windows"))
        return [{"provider": name, "name": usage.NAMES[name], "files": 0, "events": 0, "failures": 0,
                 **state["sources"].get(name, {}), "detected": name in providers_seen,
                 "preference": options.get(name, {"mode": "automatic"}),
                 "supportsHooks": name in usage.extended_hooks.PROVIDERS,
                 "polling": usage.polling_for(config, name)}
                for name in order]

    def remote_polling(self, params):
        origin = origin_value(params.get("origin"))
        if not origin.startswith("remote:"):
            raise ValueError("Choose a configured SSH host.")
        selected = params.get("provider", "all")
        if selected != "all":
            selected = usage.provider(selected)
        values = []
        for key in ("usageMinutes", "quotaMinutes"):
            raw = params.get(key)
            seconds = usage.duration(raw) if raw is not None else None
            values.append(None if raw is None else "off" if seconds is None else str(seconds))
        return usage.update_remote_polling(self.store, origin[7:], selected, *values)

    def host_settings(self, params):
        origin = origin_value(params.get("origin", "all"))
        if origin == "local":
            return {}
        hosts = [item["destination"] for item in self.store.settings()["remoteHosts"]
                 if origin in ("all", "remote:" + item["destination"])]
        if origin != "all" and not hosts:
            raise ValueError("Choose a configured SSH host.")
        refresh = bool_value(params.get("refresh", False), "refresh host quotas")
        previous = self.store.observations()
        age = (dt.datetime.now(dt.timezone.utc) - usage.REFERENCE).total_seconds()
        if not refresh:
            readings = previous.get("hostSettings") or {}
            hosts = [host for host in hosts if not readings.get(host)
                     or age - (readings[host].get("checkedAt") or 0) >= 60]
        if not hosts:
            return {}
        with ThreadPoolExecutor(max_workers=4) as pool:
            results = dict(zip(hosts, pool.map(lambda host: usage.fetch_host_settings(host, refresh), hosts)))
        usage.save_remote_readings(self.store, results)
        return {host: status for host, (_, status) in results.items()}

    def host_views(self, state, config, sources, cursor_credentials):
        key = (*[self.revision(name) for name in ("usage.json", "observations.json", "settings.json", "accounts.json")],
               cursor_credentials[1])
        if self.local_host_cache and self.local_host_cache[0] == key:
            local = self.local_host_cache[1]
        else:
            local = usage.host_settings(self.store, state=state, cursor_credentials=cursor_credentials,
                                        local_sources={row["provider"]: row for row in sources})
            self.local_host_cache = key, local
        readings = state.get("hostSettings") or {}
        statuses = state.get("hostSettingsStatus") or {}
        inferred = {host: counts.copy() for host, counts in self.counts_by_origin.items() if host}
        for row in state.get("inventory") or []:
            if row.get("origin"):
                inferred.setdefault(row["origin"], {}).setdefault(row["provider"], 0)
        views = [{"origin": "local", "reading": local}]
        for entry in config["remoteHosts"]:
            host = entry["destination"]
            reading = readings.get(host)
            evidence = inferred.get(host, {})
            inferred_sources = {}
            for provider, count in evidence.items():
                prior = (reading or {}).get("sources", {}).get(provider, {})
                inferred_sources[provider] = {"files": 0, "failures": 0,
                                              "preference": {"mode": "automatic"},
                                              **prior, "provider": provider, "detected": True,
                                              "events": max(prior.get("events", 0), count)}
            views.append({"origin": "remote:" + host, "reading": reading, "error": statuses.get(host),
                          "sources": {**(reading or {}).get("sources", {}), **inferred_sources}})
        return views

    @staticmethod
    def host_accounts(host_views, config, origin, quota_only=False):
        if not host_views:
            return None
        selected = [view for view in host_views if origin in ("all", view["origin"])]
        if not selected:
            selected = host_views[:1]
        groups = {}
        preferences = config.get("quotaAccountHostPreferences") or {}
        for view in selected:
            reading = view["reading"] or {}
            for index, account in enumerate(reading.get("accounts", [])):
                provider = account["provider"]
                quota_visible = usage.host_cli_switch(config, provider, view["origin"][7:] if view["origin"] != "local" else None,
                                                      "quotaVisible")
                if quota_only and (not quota_visible or not account["status"].get("windows")):
                    continue
                bucket = (provider + ":" + account["identityKey"] if account.get("identityKey")
                          else f"{view['origin']}:{provider}:{index}")
                polling = (reading.get("polling") or {}).get(provider, {})
                groups.setdefault(bucket, []).append({
                    **account, "id": bucket, "origin": view["origin"], "status": desktop_quota(account["status"], config),
                    "quotaVisible": quota_visible,
                    "quotaEnabled": polling.get("quotaSeconds", usage.DEFAULT_POLLING_SECONDS) is not None,
                })
        accounts = []
        for key, group in groups.items():
            hosts = list(dict.fromkeys(row["origin"] for row in group))
            origin = preferences.get(key) if preferences.get(key) in hosts else hosts[0]
            copies = [row for row in group if row["origin"] == origin]
            chosen = next((row for row in copies if row["isSelected"]), copies[0])
            accounts.append({**chosen, "availableHosts": hosts})
        return accounts

    def conversations(self, params):
        config = self.store.settings()
        state = self.store.observations()
        catalog = self.prices()
        query = self.query(params, config)
        _, origin, _, _, _, visible, search = query
        project = self.project_query(params)
        session = params.get("session")
        if session is not None:
            session = string_value(session, "conversation")
        offset = integer_value(params.get("offset", 0), 0, 1_000_000, "Offset")
        limit = integer_value(params.get("limit", 100), 1, 250, "Conversation limit")
        records = self.records()
        metadata = [row for row in state.get("inventory") or []
                    if row.get("provider") in visible and self.includes_origin(row, origin)]
        inventory_key = tuple((usage.conversation_key(row), row.get("parentConversationID"), row.get("title"),
                               row.get("source"), row.get("project"), row.get("timestamp")) for row in metadata)
        key = (self.record_revision, self.price_revision, *query[:5], frozenset(visible), inventory_key,
               config.get("hostCLISwitches"))
        if session is None and key == self.session_cache_key:
            values = self.session_cache_results
        else:
            metadata = [{**row, "timestamp": usage.read_storage_date(row.get("timestamp"))} for row in metadata]
            all_rows = [row for row in records if row["provider"] in visible and self.includes_origin(row, origin)]
            scoped = list(self.scoped_rows(query[:6] + ("",), all_rows, config))
            if session:
                _, family = usage.conversation_hierarchy(all_rows, metadata)
                scoped = [row for row in scoped if family(row)[1] == session]
            # Retain parents outside the date range so their descendants still resolve.
            anchors = metadata + [row for row in all_rows if row.get("parentConversationID")]
            report = usage.build_report("sessions", scoped, catalog, usage.display_order(config), anchors,
                                        include_session_models=session is not None, include_summary=False)
            values = report["rows"]
            if session:
                for row in values:
                    groups = usage.group([event for event in scoped if family(event) == (
                        row["provider"], row["conversationID"], row.get("origin") or "")],
                        lambda event: event.get("agentID") or event["conversationID"])
                    row["memberDetails"] = [
                        {"id": member, "name": next((event["title"] for event in groups.get(member, []) if event.get("title")), member),
                         "usage": usage.summarize(groups.get(member, []), catalog)}
                        for member in row["members"]]
            else:
                self.session_cache_key, self.session_cache_results = key, values
        if project is not None:
            path, project_origin = project
            values = [row for row in values if (row.get("project") or "") == path
                      and self.includes_origin(row, project_origin)]
        if search:
            values = [row for row in values if any(search in (row.get(field) or "").casefold()
                                                   for field in ("project", "name", "conversationID", "provider"))
                      or any(search in member.casefold() for member in row["members"])]
        return {"rows": values[offset:offset + limit], "total": len(values)}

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

    def settings(self, params):
        if "patch" not in params:
            return self.store.settings()
        patch = object_value(params["patch"], "settings patch")
        self.store.mutate("settings.json", dict(usage.DEFAULTS), lambda edit: settings_patch(edit, patch))
        return self.store.settings()

    def sources(self, params):
        action = enum_value(params.get("action", "list"),
                            ("list", "add", "remove", "restore", "path", "hook", "cursorHook"), "source action")
        if action == "list":
            config = self.store.settings()
            return self.source_rows(self.store.observations(), config, usage.display_order(config))
        provider = enum_value(params.get("provider"), usage.PROVIDERS, "provider")
        if action == "cursorHook":
            if provider != "cursor":
                raise ValueError("This hook is available for Cursor.")
            value = enum_value(params.get("value", "status"), ("enable", "disable", "status"), "hook action")
            if value == "enable" and os.environ.get("APPIMAGE"):
                raise ValueError("Install the Ubuntu DEB to use persistent provider hooks.")
            return {"enabled": usage.configure_cursor_hook(value)}
        if action == "hook":
            value = enum_value(params.get("value", "status"), ("enable", "disable", "status"), "hook action")
            if value == "enable" and os.environ.get("APPIMAGE"):
                raise ValueError("Install the Ubuntu DEB to use persistent provider hooks.")
            return usage.extended_hooks.configure(provider, value, usage.agent.scan_home(), os.environ,
                usage.runtime_command(["sources", "notify", provider]),
                (self.store.settings().get("sourceOptions") or {}).get(provider, {}).get("path"))
        value = params.get("path", params.get("value"))
        if value is not None:
            value = string_value(value, "source path")
        args = SimpleNamespace(action=action, tool=provider, value=value, json=False)
        usage.manage_source(self.store, args, False)
        return {"settings": self.store.settings()}

    def profiles(self):
        registry = portable_profiles.registry(self.store)
        keys = self.secrets.read("profile-api-keys.json", {})
        gemini = self.secrets.read("gemini.json", {})
        active = registry.get("active", {})
        signed_in = set(registry.get("signedIn", []))
        aliases = self.store.settings()
        profiles = []
        for row in registry["profiles"]:
            name = row["provider"]
            identity = row["id"]
            labels = (aliases.get("codexAccountAliases") or {} if name == "codex"
                      else (aliases.get("quotaAccountAliases") or {}).get(name, {}))
            codex_auth = (name == "codex" and re.fullmatch(r"[0-9a-f-]{36}", identity, re.I)
                          and (self.store.root / "Account Homes" / name / identity / "auth.json").is_file())
            has_credential = identity in keys or identity in gemini or bool(codex_auth)
            profiles.append({**row, "label": labels.get(identity, row["name"]),
                             "isActive": active.get(name) == identity,
                             "hasCredential": has_credential, "isSignedIn": has_credential or identity in signed_in})
        return {"profiles": profiles, "active": active}

    def accounts(self, params):
        action = enum_value(params.get("action", "list"),
                            ("list", "add", "use", "remove", "alias", "login", "planStatus", "planConfigure"), "account action")
        if action == "list":
            return self.profiles()
        if action in ("planStatus", "planConfigure"):
            return self.plan(action, params)
        provider = enum_value(params.get("provider"), usage.QUOTA_PROVIDERS if action == "alias"
                              else portable_profiles.MANAGED, "account provider")
        selector = string_value(params.get("profile", "default"), "account profile", 80)
        if action == "add":
            name = string_value(params.get("name"), "account name", 80)
            method = enum_value(params.get("loginMethod", portable_profiles.METHODS[provider][0]),
                                portable_profiles.METHODS[provider], "sign-in method")
            with contextlib.redirect_stdout(io.StringIO()) as output:
                portable_profiles.run(SimpleNamespace(command="account", profile_action="add", provider=provider,
                                                       name=name, method=method, login=False),
                                      self.store, self.secrets, False)
            profile = next(row for row in self.profiles()["profiles"] if row["id"] == output.getvalue().strip())
            return {"profile": profile, **self.profiles()}
        if action == "alias":
            alias = string_value(params.get("alias", params.get("name", "-")), "account label", 80, True)
            profile_id = self.profile(provider, selector)["id"] if selector != "default" else "default"
            portable_profiles.save_account_alias(self.store, provider, profile_id, alias, False)
            return self.profiles()
        if action == "login":
            profile = self.profile(provider, selector)
            return self.login(profile, params)
        portable_profiles.run(SimpleNamespace(command="account", profile_action=action, provider=provider,
                                               profile=selector), self.store, self.secrets, False)
        return self.profiles()

    def profile(self, provider, selector):
        for row in portable_profiles.registry(self.store)["profiles"]:
            if row["provider"] == provider and selector.casefold() in (row["id"].casefold(), row["name"].casefold()):
                return row
        raise ValueError("Account profile was not found.")

    def login(self, profile, params):
        provider, method, identity = profile["provider"], profile["loginMethod"], profile["id"]
        direct = method == "geminiKey" or method == "apiKey" and (provider in portable_profiles.KEY_VARIABLES or provider == "codex")
        if not direct or params.get("secret") is None:
            return {"requiresTerminal": True, "profile": profile, "arguments": ["account", "login", provider, identity]}
        secret = string_value(params["secret"], "API key", 24_000).strip()
        if method == "geminiKey":
            self.secrets.mutate("gemini.json", {}, lambda values: values.update({identity: secret}))
        elif provider == "codex":
            executable = portable_accounts.find_executable(provider)
            if not executable:
                raise ValueError("Install Codex before signing in.")
            environment = portable_profiles.profile_environment(self.store, self.secrets, profile, os.environ)
            result = subprocess.run([executable, "login", "--with-api-key"], env=environment, text=True,
                                    input=secret + "\n", stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)
            if result.returncode:
                raise ValueError("Codex did not accept the API key.")
            portable_profiles.mark_signed_in(self.store, profile)
        else:
            self.secrets.mutate("profile-api-keys.json", {}, lambda values: values.update({identity: secret}))
        if provider != "claude" or self.store.settings().get("claudeSwitchPreference") == "nextLaunch":
            portable_profiles.select(self.store, provider, identity)
        return self.profiles()

    def plan(self, action, params):
        kind = enum_value(params.get("kind"), tuple(portable_profiles.PLAN_PROVIDERS), "plan")
        if action == "planConfigure":
            options = object_value(params.get("options", {}), "plan preferences").copy()
            for setting in ("authentication", "region", "workspace", "group", "model"):
                if setting in params:
                    options[setting] = params[setting]
            secrets = {}
            for name in ("apiKey", "cookie"):
                if name in params:
                    secrets[name] = params[name]
                if name in options:
                    secrets[name] = options.pop(name)
            if "secret" in params:
                secrets["apiKey"] = params["secret"]
            for name in ("apiKey", "cookie"):
                clear = "clear" + name[0].upper() + name[1:]
                if clear in params and bool_value(params[clear], clear):
                    secrets[name] = None
            for name, value in secrets.items():
                if name not in portable_profiles.PLAN_ENV[kind]:
                    raise ValueError("This plan does not support that credential.")
                if value is not None:
                    secrets[name] = string_value(value, "plan credential", 24_000).strip()
            if kind == "kimi" and secrets.get("apiKey") and not secrets["apiKey"].startswith("sk-kimi-"):
                raise ValueError("Use a Kimi Code Console key starting with sk-kimi- for membership quota.")
            if kind == "cursor" and secrets.get("cookie"):
                cookie = portable_accounts.cookie_header(secrets["cookie"], "WorkosCursorSessionToken")
                if not cookie:
                    raise ValueError("Use an authorized Cursor session cookie containing WorkosCursorSessionToken.")
                secrets["cookie"] = cookie
            for key, value in options.items():
                if key == "authentication":
                    options[key] = None if value in (None, "automatic") else enum_value(
                        value, portable_profiles.AUTH_MODES, "plan authentication")
                elif key not in ("region", "workspace", "group", "model") or key not in portable_profiles.PLAN_ENV[kind]:
                    raise ValueError("This option does not apply to the selected plan.")
                elif value in (None, "-", ""):
                    options[key] = None
                elif key == "region":
                    enum_value(value, ("global", "cn"), "plan region")
                elif not re.fullmatch(r"[A-Za-z0-9_.-]{1,128}", string_value(value, key, 128)):
                    raise ValueError("Invalid plan identifier.")

            def edit(state):
                entry = state.setdefault(kind, {})
                entry.setdefault("options", {}).update(options)
                for key, value in secrets.items():
                    if value is None:
                        entry.pop(key, None)
                    else:
                        entry[key] = value
            self.secrets.mutate("plans.json", {}, edit)
        saved = self.secrets.read("plans.json", {}).get(kind) or {}
        return {"options": saved.get("options", {}), "hasAPIKey": bool(saved.get("apiKey")),
                "hasCookie": bool(saved.get("cookie"))}

    def codex_accounts(self, config):
        values = portable_profiles.codex_quota_rows(self.store, self.secrets)
        for item in values:
            item["status"] = desktop_quota(item["status"], config)
        return values

    def quota(self, params):
        provider = params.get("provider")
        if provider is not None:
            provider = enum_value(provider, usage.QUOTA_PROVIDERS, "quota provider")
        if bool_value(params.get("refresh", False), "quota refresh"):
            self.collector.tick(selector=provider, mode="quota", force=True, refresh_pricing=False)
        config = self.store.settings()
        rows = [desktop_quota(row, config) for row in usage.account_rows(self.store.observations(), provider, self.store)]
        return {"quotas": rows, "planQuota": usage.plan_allowance(config, rows),
                "codexAccounts": self.codex_accounts(config) if provider in (None, "codex") else []}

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

    def pricing(self, params):
        action = enum_value(params.get("action", "list"), ("list", "refresh"), "pricing action")
        result = (portable_accounts.refresh_prices(self.store, usage.REFERENCE) if action == "refresh"
                  else self.store.read("prices.json", {}))
        return {**result, "sources": portable_accounts.pricing_sources(result)}

    def transfer(self, params):
        action = enum_value(params.get("action"), ("export", "import"), "transfer action")
        path = absolute_file(params.get("path"))
        if action == "export":
            config = self.store.settings()
            query = self.query(params, config)
            records = list(self.scoped_rows(query, self.records(), config))
            records = self.project_rows(records, self.project_query(params), self.store.observations().get("inventory") or ())
            rows = [{key: value for key, value in row.items() if key != "_desktopDate"}
                    for row in records]
            path.write_text(json.dumps(rows, ensure_ascii=True, indent=2) + "\n", encoding="utf-8")
            return {"count": len(rows)}
        provider = params.get("provider")
        if provider is not None:
            provider = enum_value(provider, usage.PROVIDERS, "provider")
        if path.suffix.lower() == ".csv" and provider in (None, "cursor"):
            report = portable_accounts.cursor_csv_report(path)
            self.store.mutate("observations.json", {}, lambda state: state.update(cursorImportedUsage=report))
            return {"count": sum(bucket["events"] for bucket in report["buckets"]), "provider": "cursor"}
        rows = usage.read_import(path, provider)
        if not rows:
            raise ValueError("No attributable usage records were found.")
        return {"count": usage.merge(self.store, rows)}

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
