"""Integration checks through the packaged Rust CLI and Electron's JSONL protocol."""
from datetime import datetime, timezone, timedelta
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile

BINARY = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(prefix="atu-native-live-") as folder:
    home = Path(folder)
    state = home / "state"
    state.mkdir()
    scripts = home / "bin"
    scripts.mkdir()
    owner = home / "owner"
    count = home / "calls"
    owner.write_text("initial")
    fake = scripts / "sample.py"
    fake.write_text("""import json, os, sys
from pathlib import Path
owner = Path(os.environ['TEST_OWNER']).read_text()
if 'Account Homes' in os.environ['CODEX_HOME']:
    assert 'OPENAI_API_KEY' not in os.environ
for line in sys.stdin:
    call = json.loads(line)
    key = call.get('id')
    if key == 1: reply = {}
    elif key == 2:
        reply = {'accountId':owner,'rateLimitResetCredits':{'availableCount':2},'rateLimits':{'primary':{'usedPercent':17,'windowDurationMins':300,'resetsAt':1800000000}}}
    elif key == 3: reply = {'userId':'tester','account':{'type':'chatgpt','chatgptAccountId':owner,'planType':'plus'}}
    elif key == 4:
        with open(os.environ['TEST_CALLS'],'a') as stream: stream.write(call['params']['idempotencyKey']+'\\n')
        reply = {'outcome':'reset'}
    else: continue
    print(json.dumps({'id':key,'result':reply}),flush=True)
""", encoding="utf-8")
    if os.name == "nt":
        (scripts / "codex.cmd").write_text(f'@"{sys.executable}" "{fake}" %*\r\n')
    else:
        command = scripts / "codex"
        command.write_text(f"#!/bin/sh\nexec {shlex.quote(sys.executable)} {shlex.quote(str(fake))} \"$@\"\n")
        command.chmod(0o700)
    env = {**os.environ, "HOME": folder, "USERPROFILE": folder, "TOKEN_USAGE_DATA_DIR": str(state),
           "PATH": str(scripts) + os.pathsep + os.defpath, "CODEX_HOME": str(home / "default"),
           "OPENAI_API_KEY": "synthetic-must-not-leak", "TEST_OWNER": str(owner), "TEST_CALLS": str(count)}
    # Records use the shared Swift Foundation epoch on disk. Good titles can live only on the parent.
    stamp = (datetime.now(timezone.utc) - timedelta(seconds=2)).timestamp() - 978307200
    row = {"provider":"claude","eventID":"message","conversationID":"child","parentConversationID":"parent",
           "model":"model","timestamp":stamp,"tokens":{"output":52}}
    (state / "usage.json").write_text(json.dumps({"event":row}))
    (state / "observations.json").write_text(json.dumps({"inventory":[{"provider":"claude","conversationID":"parent","title":"Report search"}]}))
    def run(*args):
        return subprocess.check_output([BINARY,*args],env=env,text=True,timeout=35)
    sample=json.loads(run("speed","--live","--provider","claude","--json"))
    assert [(r["title"],r["output"]) for r in sample["sessions"]]==[("Report search",52)],sample
    assert sample["tokensPerSecond"] == sample["sessions"][0]["tokensPerSecond"] == 52 / sample["windowSeconds"]
    assert json.loads(run("speed","--live","--origin","remote:fixture","--json"))["sessions"]==[]
    profile=run("account","add","codex","Work").strip()
    run("account","use","codex",profile)
    run("account","alias","codex","Work","Personal label")
    rows=json.loads(run("account","quotas","codex","--json"))
    assert rows[1]["label"]=="Personal label" and rows[1]["isSelected"]
    assert rows[1]["status"]["windows"][0]["resetsAt"].startswith("2027-01-15"),rows
    assert not count.exists()
    with subprocess.Popen([BINARY,"__desktop-rpc"],env=env,stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True) as worker:
        def rpc(action, **fields):
            worker.stdin.write(json.dumps({"id":1,"method":"reset","params":{"action":action,**fields}})+"\n")
            worker.stdin.flush()
            return json.loads(worker.stdout.readline())
        review=rpc("prepare",profile=profile)["result"]["reviewID"]
        assert "error" in rpc("redeem",reviewID=review)
        assert rpc("confirm",reviewID=review)["result"]["confirmed"]
        owner.write_text("other")
        assert "error" in rpc("redeem",reviewID=review) and not count.exists()
        review=rpc("prepare",profile=profile)["result"]["reviewID"]
        assert rpc("cancel",reviewID=review)["result"]["cancelled"]
        assert "error" in rpc("confirm",reviewID=review)
        review=rpc("prepare",profile=profile)["result"]["reviewID"]
        assert rpc("confirm",reviewID=review)["result"]["confirmed"]
        assert rpc("redeem",reviewID=review)["result"]["outcome"]=="reset"
        assert "error" in rpc("redeem",reviewID=review)
        assert count.read_text().splitlines()==[review]
        worker.stdin.close()
    run("account","remove","codex","Work")
    assert (state/"Account Homes"/"codex"/profile/"config.toml").is_file()
    assert not json.loads(run("account","list","codex","--json"))["profiles"]
print("Rust live output, account isolation, quotas and two-confirmation reset passed.")
