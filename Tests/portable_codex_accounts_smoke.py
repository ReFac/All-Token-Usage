"""Codex account isolation and reset confirmation via a synthetic app-server."""

import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "remote"))
import portable_profiles as profiles
import token_usage as usage


class Terminal(io.StringIO):
    def isatty(self):
        return True


def run():
    with tempfile.TemporaryDirectory(prefix="portable-codex-accounts-") as folder:
        home = Path(folder)
        store = usage.Store(home / "usage")
        credentials = usage.Store(home / "credentials")
        server = home / "fake server.py"
        calls = home / "requests"
        calls.mkdir()
        server.write_text(
            """import json
import os
from pathlib import Path
import sys

workspace = Path(os.environ['CODEX_HOME']).name
user = Path(os.environ['FAKE_USER_FILE']).read_text().strip()
request_log = Path(os.environ['FAKE_CALLS_DIR']) / f"{os.getpid()}.jsonl"
for line in sys.stdin:
    call = json.loads(line)
    with request_log.open('a', encoding='utf-8') as output:
        output.write(json.dumps({'workspace': workspace, **call}) + '\\n')
    key = call.get('id')
    if key == 1:
        result = {}
    elif key == 2:
        result = {'accountId': workspace, 'ordinaryUsageAllowed': False,
                  'rateLimits': {'primary': {'usedPercent': 25, 'windowDurationMins': 300}},
                  'rateLimitResetCredits': {'availableCount': 2, 'credits': [
                  {'id': 'private-credit-id', 'status': 'available', 'expiresAt': 1795867000}]}}
    elif key == 3:
        result = {'userId': user, 'account': {'type': 'chatgpt', 'chatgptAccountId': workspace,
                  'email': 'a-private-fixture@example.local', 'planType': 'unified_pro'}}
    elif key == 4:
        result = {'outcome': 'reset'}
    else:
        continue
    print(json.dumps({'id': key, 'result': result}), flush=True)
""", encoding="utf-8")
        user_file = home / "user.txt"
        user_file.write_text("tester", encoding="utf-8")
        base = {**os.environ, "CODEX_HOME": str(home / "default"), "FAKE_CALLS_DIR": str(calls),
                "FAKE_USER_FILE": str(user_file), "OPENAI_API_KEY": "must-not-propagate-to-profiles"}
        original_popen = subprocess.Popen

        def fake_popen(command, *args, **kwargs):
            assert command[1:] == ("app-server", "--listen", "stdio://")
            env = kwargs["env"]
            if Path(env["CODEX_HOME"]).name != "default":
                assert "OPENAI_API_KEY" not in env
            return original_popen([sys.executable, str(server)], *args, **kwargs)

        def command(arguments, answers=None, modify_identity=False):
            args = usage.argument_parser().parse_args(arguments.split())
            prompts = Terminal()
            input_stream = Terminal(answers) if answers is not None else io.StringIO()
            if modify_identity:
                class ChangingInput(Terminal):
                    def readline(self, *args):
                        line = super().readline(*args)
                        if len(self.getvalue()) == self.tell():
                            user_file.write_text("another-login", encoding="utf-8")
                        return line
                input_stream = ChangingInput(answers)
            output = io.StringIO()
            with patch.object(sys, "stdin", input_stream), contextlib.redirect_stderr(prompts), contextlib.redirect_stdout(output):
                ret = profiles.run(args, store, credentials, zh=False)
            assert ret == 0
            return output.getvalue(), prompts.getvalue()

        def requests(method):
            # Each synthetic server logs privately because default and named accounts are read concurrently.
            return [row for trace in calls.glob("*.jsonl") for line in trace.read_text(encoding="utf-8").splitlines()
                    if (row := json.loads(line))["method"] == method]

        with patch.dict(os.environ, base, clear=True), patch.object(profiles, "find_executable", return_value="fixture-codex"), \
                patch.object(profiles.subprocess, "Popen", side_effect=fake_popen):
            named = command("account add codex Work")[0].strip()
            third = command("account add codex API --method apiKey")[0].strip()
            command("account use codex Work")
            command("account alias codex Work Work-Label")
            command("account alias codex default Default-Label")
            rows = json.loads(command("account quotas codex --json")[0])
            assert len(rows) == 3 and [row["id"] for row in rows] == ["default", named, third]
            assert [row["label"] for row in rows] == ["Default-Label", "Work-Label", "API"]
            assert rows[1]["isSelected"] and rows[1]["ordinaryUsageAllowed"] is False
            assert rows[1]["status"]["planName"] == "Pro" and rows[1]["availableCredits"] == 2
            assert "availableCredits" not in rows[2] and not rows[2]["status"]["windows"]
            assert sorted(row["workspace"] for row in requests("account/rateLimits/read")) == sorted(["default", named])
            assert not requests("account/rateLimitResetCredit/consume")
            stored = (store.root / "observations.json").read_text()
            assert "private-credit-id" not in stored and "private-fixture" not in stored and "accountFingerprint" not in stored

            command("account alias codex Work -")
            cached = json.loads(command("account quotas codex --cached --json")[0])
            assert cached[1]["label"] == "Work"
            assert len(requests("account/rateLimits/read")) == 2

            observed = usage.Collector(store).tick("codex", mode="quota", force=True)
            assert observed["accountSelection"]["codex"] == named
            assert observed["accounts"]["codex"]["windows"][0]["usedPercent"] == 25
            assert len(requests("account/rateLimits/read")) == 4

            try:
                command("account reset codex Work")
                raise AssertionError("Noninteractive reset must be rejected")
            except ValueError as error:
                assert "interactive terminal" in str(error)
            assert len(requests("account/rateLimits/read")) == 4
            assert "Type yes to continue" in command("account reset codex Work", "no\n")[1]
            assert "Type yes to redeem" in command("account reset codex Work", "yes\nno\n")[1]
            assert not requests("account/rateLimitResetCredit/consume")
            try:
                command("account reset codex Work", "yes\nyes\n", modify_identity=True)
                raise AssertionError("A changed account identity must prevent reset")
            except ValueError as error:
                assert "changed" in str(error)
            assert not requests("account/rateLimitResetCredit/consume")
            command("account reset codex Work", "yes\nyes\n")
            redemptions = requests("account/rateLimitResetCredit/consume")
            assert len(redemptions) == 1 and redemptions[0]["workspace"] == named
            assert len(redemptions[0]["params"]["idempotencyKey"]) == 36


if __name__ == "__main__":
    run()
    print("portable Codex account fixtures passed")
