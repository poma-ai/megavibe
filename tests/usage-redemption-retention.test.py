#!/usr/bin/env python3
"""A redemption's accepted evidence must keep the budget fresh after the refresh rows leave the retained history."""
import datetime
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

REPO = Path(__file__).resolve().parents[1]
NOW = 2000000040  # artificial epoch
RESET = NOW + 302400
PASS = FAIL = 0


def check(label, condition):
    global PASS, FAIL
    if condition:
        PASS += 1
    else:
        FAIL += 1
        print("FAIL:", label)


def row(t, used, sid="active", reset=RESET):
    return {"t": t, "sid": sid, "sd": {"p": used, "r": reset}}


with tempfile.TemporaryDirectory(prefix="usage-redemption-retention.") as tmp:
    root = Path(tmp)
    mv = root / "mv"
    usage = mv / "usage"
    usage.mkdir(parents=True)
    (mv / "scripts").mkdir()
    router = mv / "scripts/usage-route.sh"
    shutil.copyfile(REPO / "scripts/usage-route.sh", router)
    home = root / "home"
    home.mkdir()
    codex = root / "codex/sessions/fixture"
    codex.mkdir(parents=True)
    history = usage / "claude.jsonl"
    marks = usage / "claude-redeemed.jsonl"
    state = usage / "state.json"
    env = {k: v for k, v in os.environ.items() if not k.startswith("MEGAVIBE_")}
    env.update(HOME=str(home), MEGAVIBE_HOME=str(mv), MEGAVIBE_NOW=str(NOW),
               MEGAVIBE_USAGE_FILE=str(history), MEGAVIBE_USAGE_STATE=str(state),
               MEGAVIBE_CODEX_HOME=str(root / "codex"), MEGAVIBE_SPRINT="0")
    timestamp = datetime.datetime.fromtimestamp(NOW, datetime.timezone.utc).isoformat().replace("+00:00", "Z")
    (codex / "rollout-fixture.jsonl").write_text(json.dumps({
        "timestamp": timestamp, "payload": {"rate_limits": {"primary": {
            "used_percent": 60, "window_minutes": 10080, "resets_at": RESET}}}}) + "\n")

    def write(rows, forget_state=False):
        history.write_text("".join(json.dumps(r) + "\n" for r in rows))
        if forget_state and state.exists():
            os.remove(state)  # a fixture file of this test, not user data

    def run(mode, provider="claude", peek=True, now=NOW):
        result = subprocess.run(["bash", str(router), mode] + (["--peek"] if peek else []),
                                env=dict(env, MEGAVIBE_ROUTER_PROVIDER=provider, MEGAVIBE_NOW=str(now)),
                                capture_output=True, text=True, timeout=30, check=True)
        return result.stdout.strip()

    credit = NOW - 28800
    # Session a had a low reading; session b had a high reading before the credit.
    before = [row(credit - 600, 4, "a"), row(credit - 300, 98, "b")]
    marks.write_text(json.dumps({"t": credit, "st": {"a": 4, "b": 98}}) + "\n")
    # Session a refreshes below its recorded value: accepted post-credit evidence.
    write(before + [row(credit + 60, 2, "a")], forget_state=True)
    check("status accepts and persists the post-credit fall",
          run("status", peek=False, now=credit + 60).split("|")[1] == "2")
    saved = json.loads(state.read_text())["mx"]["sd"]
    check("state remembers the mark and accepted session", saved["mk"] == credit and saved["fl"] == {"a": credit + 60})
    check("forecast budget is available while the evidence is in the history",
          run("forecast", now=credit + 60).split("|")[8] == "93")
    # The refresh row leaves the retained history; sessions then report their
    # pre-credit value again (accepted for a, rejected for b). The
    # router's remembered acceptance state is kept, as it is in real use.
    tail = [row(NOW - i * 20, 98, "b") for i in range(300, 0, -1)] + [row(NOW, 4, "a")]
    write(tail)
    status = run("status").split("|")
    fields = run("forecast").split("|")
    check("status reports fresh accepted post-credit use", status[1] == "4" and status[4] == "0")
    check("forecast keeps the same used figure", fields[1] == "4")
    check("budget stays available from the remembered accepted evidence", fields[8] == "91" and fields[12] == "fresh")
    check("pace still requires retained accepted history", fields[3] == "" and fields[11] == "unavailable")
    balance = run("balance")
    check("balance does not redirect work away from the nearly empty provider",
          balance.startswith("claude|"))

    # Exercise the actual retention cap: rejected heartbeats crowd out the fall.
    write(before + [row(credit + 60, 2, "a")] +
          [row(NOW - i * 2, 98, "b") for i in range(5000, 0, -1)] + [row(NOW, 4, "a")])
    fields = run("forecast").split("|")
    check("5000-row retention preserves the accepted actual budget",
          fields[1] == "4" and fields[8] == "91" and fields[12] == "fresh" and fields[3] == "")

    # Retaining an old accepted row must not override fresh decision evidence.
    write([row(NOW - 21601, 2, "c")] + tail)
    fields = run("forecast").split("|")
    check("old pace rows do not stale the actual budget", fields[8] == "91" and fields[12] == "fresh")
    # The saved refresh map alone cannot freshen stale or missing readings.
    fields = run("forecast", now=NOW + 21601).split("|")
    check("stale accepted decision stays unavailable", fields[8] == "" and fields[12] == "unavailable")
    write(tail[:-1])
    fields = run("forecast").split("|")
    check("rejected heartbeats alone cannot freshen saved acceptance", fields[8] == "" and fields[12] == "unavailable")

    # Control: a mark with no accepted evidence anywhere still yields no budget.
    write(before + [row(NOW, 4, "a"), row(NOW, 98, "b")], forget_state=True)
    fields = run("forecast").split("|")
    check("mark without accepted evidence stays unavailable", fields[8] == "" and fields[12] == "unavailable")

print(f"passed={PASS} failed={FAIL}")
raise SystemExit(bool(FAIL))
