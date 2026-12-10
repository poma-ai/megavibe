#!/usr/bin/env python3
"""Synthetic retained-window peaks, credit boundaries and bounded scan time."""
import datetime
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time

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


with tempfile.TemporaryDirectory(prefix="usage-window-peak.") as tmp:
    root = Path(tmp)
    mv = root / "mv"
    usage = mv / "usage"
    usage.mkdir(parents=True)
    (mv / "scripts").mkdir()
    router = mv / "scripts/usage-route.sh"
    shutil.copyfile(REPO / "scripts/usage-route.sh", router)
    home = root / "home"
    home.mkdir()
    project = root / "project"
    (project / ".agent/LOGS").mkdir(parents=True)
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
            "used_percent": 37, "window_minutes": 10080, "resets_at": RESET}}}}) + "\n")

    def write(rows):
        history.write_text("".join(json.dumps(r) + "\n" for r in rows))
        state.unlink(missing_ok=True)  # every assertion must work without a remembered peak

    def run(mode, provider="claude"):
        result = subprocess.run(["bash", str(router), mode, "--peek"],
                                env=dict(env, MEGAVIBE_ROUTER_PROVIDER=provider),
                                capture_output=True, text=True, timeout=10, check=True)
        return result.stdout.strip()

    def budget(label, used, points):
        fields = run("forecast").split("|")
        check(label + ": forecast used and actual points", fields[1] == str(used) and fields[8] == str(points))
        check(label + ": daily budget", bool(fields[10]) and abs(float(fields[10]) - points / 3.5) < 1e-8)
        check(label + ": status agrees", run("status").split("|")[1] == str(used))
        check(label + ": combined status agrees", run("status-pace").split("|")[1] == str(used))

    # A still-fresh peak followed by more than a short tail of idle heartbeats.
    peak = [row(NOW - 15600, 99)]
    heartbeats = [row(NOW - i * 300, 3, "idle") for i in range(50, -1, -1)]
    write(peak + heartbeats)
    budget("retained peak", 99, 0)
    balance = run("balance")
    check("peak makes Codex the optional-work preference", balance.startswith("codex|") and "Claude 99% used; 0.00 points" in balance)
    hook = subprocess.run(["bash", str(REPO / "template/.claude/hooks/usage-advisory.sh")],
                          input='{"hook_event_name":"SessionStart","session_id":"fixture"}',
                          cwd=project, env=env, text=True, capture_output=True, timeout=15, check=True)
    context = json.loads(hook.stdout)["hookSpecificOutput"]["additionalContext"]
    check("real hook reports peak budget and Codex preference", "Claude 99% used; 0.00 points" in context and "on Codex for equal task costs" in context)

    # A mark alone or an unchanged sleeper cannot establish post-credit capacity.
    credit = NOW - 14400
    subprocess.run(["bash", str(router), "redeemed", str(credit)], env=env,
                   capture_output=True, text=True, timeout=10, check=True)
    check("redemption records the pre-credit session values",
          json.loads(marks.read_text())["st"] == {"active": 99, "idle": 3})
    fields = run("forecast").split("|")
    check("mark and sleepers supply no accepted budget", fields[1] == fields[8] == fields[10] == "" and fields[12] == "unavailable")
    check("status is unknown until post-credit evidence", run("status").split("|")[1] == "")
    # Accepted fall, accepted new peak, then enough sleepers to exceed the old marked tail.
    post = [row(credit + 30, 12), row(credit + 60, 28)]
    sleepers = [row(NOW - i * 20, 3, "idle") for i in range(449, -1, -1)]
    write(peak + post + sleepers)
    budget("accepted post-credit peak", 28, 67)
    # An unchanged high sleeper must also remain excluded even when logged last.
    marks.write_text(json.dumps({"t": credit, "st": {"active": 99, "idle": 3, "sleeper": 98}}) + "\n")
    write(peak + post + sleepers + [row(NOW, 98, "sleeper")])
    budget("rejected high sleeper", 28, 67)
    fields = subprocess.run(["bash", str(router), "forecast"], env=dict(env, MEGAVIBE_NOW=str(NOW + 21601)),
                            capture_output=True, text=True, timeout=10, check=True).stdout.strip().split("|")
    check("sleepers do not freshen accepted evidence", fields[8] == "" and fields[12] == "unavailable")

    marks.unlink()
    # An expired window, including a late heartbeat carrying it, is never a floor.
    write([row(NOW - 18000, 99, reset=RESET - 604800)] + heartbeats +
          [row(NOW, 99, "old", RESET - 604800)])
    budget("old window excluded", 3, 92)
    # A different still-live window also cannot contribute to the selected window.
    write([row(NOW - 18000, 99, reset=NOW + 86400)] + heartbeats)
    budget("other live window excluded", 3, 92)

    # Keep the peak at the beginning of the full retained history. Measure wall time
    # with a monotonic clock and enough slack for shared runners, not shell seconds.
    write(peak + [row(NOW - i * 3, 3, "idle") for i in range(4998, -1, -1)])
    for mode in ("status", "forecast"):
        start = time.monotonic()
        fields = run(mode).split("|")
        elapsed = time.monotonic() - start
        check("5000 rows: " + mode + " retains peak", fields[1] == "99")
        check("5000 rows: " + mode + " completes under four seconds", elapsed < 4)
        print(f"timing {mode}: {elapsed:.3f}s")

    marks.write_text(json.dumps({"t": credit, "st": {"active": 99, "idle": 3}}) + "\n")
    write(peak + post + [row(NOW - i * 2, 3, "idle") for i in range(4996, -1, -1)])
    for mode in ("status", "forecast"):
        start = time.monotonic()
        fields = run(mode).split("|")
        elapsed = time.monotonic() - start
        check("5000 marked rows: " + mode + " retains accepted peak", fields[1] == "28")
        check("5000 marked rows: " + mode + " completes under four seconds", elapsed < 4)
        print(f"timing marked {mode}: {elapsed:.3f}s")

print(f"passed={PASS} failed={FAIL}")
raise SystemExit(bool(FAIL))
