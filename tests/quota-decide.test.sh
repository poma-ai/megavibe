#!/usr/bin/env bash
# Synthetic policy/logs only. No provider calls, home writes or credit redemption.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
TASK_TMP=$(mktemp -d "${TMPDIR:-/tmp}/quota-decide-test.XXXXXX")
trap 'rm -rf "$TASK_TMP"' EXIT
python3 - "$REPO" "$TASK_TMP" <<'PY'
import copy
import datetime as dt
import json
import os
from pathlib import Path
import subprocess
import sys

repo, root = map(Path, sys.argv[1:])
command = repo / "scripts/quota-decide.py"
example = json.loads((repo / "template/quota-policy.example.json").read_text())
now = int(dt.datetime(2027, 1, 6, 10, tzinfo=dt.timezone.utc).timestamp())
reset = now + 7200
policy = copy.deepcopy(example)
policy["enabled"] = True
policy["overrides"] = []
unit = dict(kind="work", duration_minutes=20, eligible_providers=["claude", "codex"],
            cost_percent={"claude": {"weekly": 1, "five_hour": 5},
                          "codex": {"weekly": 1, "five_hour": 5}})

def point(used=87, at=now, reset_at=reset):
    return dict(used_percent=used, observed_at=at, resets_at=reset_at)

readings = dict(version=1, providers={
    "claude": {"weekly": point(70, reset_at=now + 86400), "forecast_percent": 80},
    "codex": {"weekly": point(), "five_hour": point(30), "forecast_percent": 180}})
env = dict(os.environ)
env.pop("MEGAVIBE_QUOTA_POLICY", None)
env.update(MEGAVIBE_HOME=str(root / "mv"), MEGAVIBE_USAGE_FILE=str(root / "claude.jsonl"),
           MEGAVIBE_CODEX_HOME=str(root / "codex"), PYTHONDONTWRITEBYTECODE="1")
tripwire = root / "bin"
tripwire.mkdir()
for name in ("codex", "claude", "curl", "wget", "launchctl", "osascript", "notify-send"):
    path = tripwire / name
    path.write_text('#!/bin/sh\nprintf invoked >> "$MEGAVIBE_HOME/tripwire"\nexit 99\n')
    path.chmod(0o755)
env["PATH"] = str(tripwire) + os.pathsep + env["PATH"]
(root / "mv").mkdir()
checks = 0

def check(label, condition):
    global checks
    if not condition:
        raise AssertionError(label)
    checks += 1

def write(name, value):
    path = root / name
    path.write_text(json.dumps(value))
    return str(path)

def call(p=None, r=None, u=None, *, local=False, extra=()):
    args = [sys.executable, str(command), "--now", str(now),
            "--policy", write("policy.json", policy if p is None else p),
            "--unit", write("unit.json", unit if u is None else u)]
    if not local:
        args += ["--readings", write("readings.json", readings if r is None else r)]
    proc = subprocess.run(args + list(extra), env=env, text=True, capture_output=True, timeout=5)
    check("no traceback/private diagnostics", not proc.stderr)
    return proc.returncode, json.loads(proc.stdout)

def only(provider, kind="work", duration=20):
    u = copy.deepcopy(unit)
    u.update(kind=kind, duration_minutes=duration, eligible_providers=[provider],
             cost_percent={provider: u["cost_percent"][provider]})
    return u

def candidate(out, provider="codex"):
    return next(c for c in out["candidates"] if c["provider"] == provider)

proc = subprocess.run([sys.executable, str(command), "--unit", str(root / "absent-unit"),
                       "--readings", str(root / "absent-readings")], env=env,
                      text=True, capture_output=True, timeout=5)
check("no policy: inert without opening unit or sources", proc.returncode == 3
      and json.loads(proc.stdout)["decision"] == "disabled")
code, out = call(p=example)
check("example is explicitly disabled", code == 3 and out["may_start"] is None)

r = dict(version=1, providers={"codex": {"weekly": point(40), "five_hour": point(20)}})
code, replay = call(r=r, u=only("codex"))
check("integer epoch replay allows the unit", code == 0 and replay["decision"] == "allow"
      and replay["evaluated_at"] == now)
for stamp in (str(float(now)), f"{now:.7e}", "2027-01-06T10:00:00Z"):
    code, out = call(r=r, u=only("codex"), extra=("--now", stamp))
    check("equivalent replay timestamp: " + stamp, code == 0 and out == replay)
code, out = call(r=r, u=only("codex"), extra=("--now", str(now + 0.125)))
check("fractional epoch seconds retain precision", code == 0
      and out["evaluated_at"] == now + 0.125 and out["valid_until"] == now + 60.125
      and out["selection"] == replay["selection"])
for stamp in ("nan", "inf", "1e309", "0", "32503680001"):
    code, out = call(r=r, u=only("codex"), extra=("--now", stamp))
    check("non-finite or out-of-range replay time is rejected", code == 2
          and out["decision"] == "error" and out["may_start"] is False)

code, out = call()
check("87 actual / 180 forecast still starts Codex", code == 0 and out["selection"]["provider"] == "codex")
check("sprint model and effort are explicit", out["selection"] == dict(provider="codex", phase="sprint", model="gpt-6-astra", effort="high"))
check("brief carries actual, goals, effort and non-reservation", "ACTUAL 87%" in out["brief"]
      and "effort=high" in out["brief"] and "weekly target 99%" in out["brief"]
      and "reserves no quota" in out["brief"])
check("decision expires promptly", out["valid_until"] == now + 60)

# An empty source variable means the default, as in the shell router, never cwd.
(root / "mv-empty/usage").mkdir(parents=True)
(root / "mv-empty/usage/claude.jsonl").write_text(json.dumps(
    {"t": now, "sd": {"p": 40, "r": reset}, "fh": {"p": 20, "r": reset}}) + "\n")
saved_env = dict(env)
env.update(MEGAVIBE_HOME=str(root / "mv-empty"), MEGAVIBE_USAGE_FILE="")
empty_code, empty_out = call(u=only("claude"), local=True)
env.clear(); env.update(saved_env)
check("empty MEGAVIBE_USAGE_FILE reads the default history", empty_code == 0
      and empty_out["selection"]["provider"] == "claude")

r = copy.deepcopy(readings)
r["providers"]["codex"]["forecast_percent"] = 999
_, again = call(r=r)
check("changing a forecast cannot change allocation", out["selection"] == again["selection"])
del r["providers"]["codex"]["forecast_percent"]
code, out = call(r=r, u=only("codex"))
check("missing forecast is not missing actual", code == 0)

for window in ("weekly", "five_hour"):
    r = copy.deepcopy(readings)
    r["providers"]["codex"][window]["used_percent"] = 100
    code, out = call(r=r, u=only("codex"))
    check("actual backstop: " + window, code == 1 and candidate(out)["reason"] == "actual_backstop:" + window)
    code, out = call(r=r)
    check("blocked provider falls back by a fresh decision", code == 0 and out["selection"]["provider"] == "claude")

r = copy.deepcopy(readings)
r["providers"]["codex"]["five_hour"]["used_percent"] = 96
code, out = call(r=r, u=only("codex"))
check("five-hour unit estimate plus reserve fits independently", code == 1 and candidate(out)["reason"] == "unit_headroom:five_hour")
r["providers"]["codex"]["five_hour"]["used_percent"] = 94
code, _ = call(r=r, u=only("codex"))
check("exact unit budget boundary is allowed", code == 0)

p = copy.deepcopy(policy)
p["providers"]["codex"].update(target_percent=95, reserve_percent=4.4)
u = only("codex")
u["cost_percent"]["codex"]["weekly"] = 0.4
r = copy.deepcopy(readings)
r["providers"]["codex"]["weekly"] = point(90.2, reset_at=now + 86400)
code, out = call(p=p, r=r, u=u)
check("decimal budget exactly at the target is allowed", code == 0)
proc = subprocess.run([sys.executable, str(command), "--policy", ""], env=env, text=True, capture_output=True, timeout=5)
check("explicit empty --policy is invalid, not disabled", proc.returncode == 2)
code, out = call(u=only("codex"), extra=("--readings", ""))
check("explicit empty --readings is invalid, not live logs", code == 2)

r = copy.deepcopy(readings)
r["providers"]["codex"]["weekly"] = point(94, reset_at=now + 86400)
code, out = call(r=r, u=only("codex"))
check("ordinary target is a budget reason, not hard stop", code == 1 and candidate(out)["reason"] == "target_budget:weekly")
code, out = call(r=r, u=only("codex", kind="review"))
check("required review may use target reserve without lowering tier", code == 0
      and out["selection"]["model"] == "gpt-6.1-sol" and out["selection"]["effort"] == "high")
r["providers"]["codex"]["weekly"]["used_percent"] = 100
code, _ = call(r=r, u=only("codex", kind="review"))
check("review does not bypass actual hard stop", code == 1)

for at, reset_at, reason in ((now - 600, reset, "stale_reading:weekly"),
                             (now + 1, reset, "future_reading:weekly"),
                             (now - 60, now, "reset_needs_reading:weekly")):
    r = copy.deepcopy(readings)
    r["providers"]["codex"]["weekly"] = point(87, at, reset_at)
    code, out = call(r=r, u=only("codex"))
    check(reason, code == 1 and candidate(out)["reason"] == reason)
r["providers"]["codex"]["weekly"] = point(100, now - 1200)
code, out = call(r=r, u=only("codex"))
check("stale same-window actual cap remains a lower bound", code == 1 and candidate(out)["reason"] == "actual_backstop:weekly")
r["providers"]["codex"]["weekly"] = point(87, now - 599)
code, out = call(r=r, u=only("codex"))
check("freshness bounds decision validity", code == 0 and out["valid_until"] == now + 1)

r = copy.deepcopy(readings)
del r["providers"]["codex"]["five_hour"]
code, out = call(r=r, u=only("codex"))
check("missing required short window is unknown", code == 1 and candidate(out)["reason"] == "unknown_reading:five_hour")
code, _ = call(u=only("claude"))
check("Claude weekly-only opt-in works", code == 0)
r["providers"]["claude"]["five_hour"] = point(100)
code, _ = call(r=r, u=only("claude"))
check("reported optional short window can still stop admission", code == 1)
u = only("codex")
del u["cost_percent"]["codex"]["five_hour"]
code, out = call(u=u)
check("do not reuse weekly cost for short window", code == 1 and candidate(out)["reason"] == "missing_cost:five_hour")

code, out = call(u=only("codex", kind="mechanical"))
check("mechanical sprint stays cheap", code == 0 and out["selection"]["model"] == "gpt-6-luna")
code, out = call(u=only("codex", duration=45))
check("long unit receives ordinary target and tier", code == 0 and out["selection"]["phase"] == "normal")
p = copy.deepcopy(example)
p["enabled"] = True
code, out = call(p=p)
check("one temporary rule selects Codex and spares Claude", code == 0 and out["selection"]["provider"] == "codex"
      and candidate(out, "claude")["phase"] == "conserve" and candidate(out, "claude")["target_percent"] == 80)
check("brief includes expiry and goals for all workers", "Temporary codex-before-reset" in out["brief"]
      and "2027-01-06T12:00:00Z" in out["brief"] and "claude: weekly target 80%" in out["brief"])
code, out = call(p=p, u=only("codex", duration=45))
check("forced sprint never grants a long unit", code == 1 and candidate(out)["reason"] == "split_sprint_unit")
r = copy.deepcopy(readings)
r["providers"]["codex"]["weekly"] = point(2, reset_at=now + 604800)
_, out = call(p=p, r=r)
check("early reset ends window-bound override", candidate(out)["override"] is None)
for rule in p["overrides"]:
    rule["expires_at"] = now
_, out = call(p=p)
check("exact expiry restores base policy without cleanup", not out["active_overrides"]
      and candidate(out, "claude")["phase"] == "normal" and candidate(out, "claude")["target_percent"] == 95)
p = copy.deepcopy(policy)
p["overrides"] = [dict(id="future-rule", provider="codex", starts_at=now + 10, expires_at=reset,
                       set=dict(priority=10))]
_, out = call(p=p)
check("future override bounds validity but is not active", out["valid_until"] == now + 10 and not out["active_overrides"])
p["overrides"][0]["starts_at"] = now
p["overrides"][0]["expires_at"] = now + 10
_, out = call(p=p)
check("override expiry bounds validity", out["valid_until"] == now + 10 and len(out["active_overrides"]) == 1)

# Inputs fail closed, including duplicate keys, NaN, booleans-as-percent and typos.
for bad in (None, [], {}, dict(policy, version=2), dict(policy, enabled="false"),
            dict(policy, extra="ignored-typo")):
    path = root / "bad.json"
    path.write_text(json.dumps(bad))
    proc = subprocess.run([sys.executable, str(command), "--policy", str(path)], env=env,
                          text=True, capture_output=True, timeout=5)
    check("invalid top-level policy", proc.returncode == 2 and not proc.stderr)
for text in ('{"enabled":false,"enabled":true}', 'null'):
    path = root / "bad.json"
    path.write_text(text)
    proc = subprocess.run([sys.executable, str(command), "--policy", str(path)], env=env,
                          text=True, capture_output=True, timeout=5)
    check("ambiguous JSON", proc.returncode == 2)
for value in (True, -1, 101, float("nan")):
    p = copy.deepcopy(policy)
    p["providers"]["codex"]["hard_stop_actual_percent"] = value
    code, _ = call(p=p)
    check("invalid threshold", code == 2)
for mutation in ("overlap", "no_timezone", "raise_cap", "expired_invalid", "unknown_field"):
    p = copy.deepcopy(example)
    p["enabled"] = True
    rule = p["overrides"][0]
    if mutation == "overlap":
        duplicate = dict(rule, id="overlap")
        p["overrides"].append(duplicate)
    elif mutation == "no_timezone":
        rule["expires_at"] = "2027-01-06T12:00:00"
    elif mutation == "raise_cap":
        rule["set"]["hard_stop_actual_percent"] = 101
    elif mutation == "expired_invalid":
        rule.update(starts_at=now - 200, expires_at=now - 100, set=dict(target_percent=101))
    else:
        rule["set"]["effrot"] = "high"
    code, _ = call(p=p)
    check(mutation + " rejected", code == 2)
u = only("codex")
u["cost_percent"]["codex"]["weekly"] = 0
code, _ = call(u=u)
check("zero costs cannot invent free work", code == 2)
r = copy.deepcopy(readings)
r["providers"]["codex"]["weekly"]["used_percent"] = True
code, _ = call(r=r)
check("malformed snapshot refuses all admission", code == 2)

# Live adapters: actual local log shapes, high water, early reset, primary/secondary.
cx = root / "codex/sessions/test"
cx.mkdir(parents=True)
def rollout(at, used, reset_at=reset, *, swap=False, limit_id="codex"):
    week = dict(used_percent=used, resets_at=reset_at, window_minutes=10080)
    short = dict(used_percent=30, resets_at=reset, window_minutes=300)
    return dict(timestamp=dt.datetime.fromtimestamp(at, dt.timezone.utc).isoformat(),
                payload=dict(rate_limits=dict(limit_id=limit_id, primary=short if swap else week,
                                              secondary=week if swap else short)))

def logs(rows):
    (cx / "rollout-fixture.jsonl").write_text("\n".join(json.dumps(row) for row in rows) + "\n")

(root / "claude.jsonl").write_text(json.dumps(dict(t=now, sd=dict(p=70, r=(now + 86400) * 1000),
                                                fh=dict(p=None, r=None))) + "\n")
logs([rollout(now - 60, 87), rollout(now, 86), rollout(now + 60, 100)])
code, out = call(local=True)
check("live adapter keeps same-window high water and ignores future rows", code == 0
      and candidate(out)["windows"]["weekly"]["used_percent"] == 87)
check("Claude milliseconds reset normalized", candidate(out, "claude")["windows"]["weekly"]["resets_at"] == now + 86400)
logs([rollout(now - 60, 100), rollout(now, 98, swap=True)])
code, out = call(local=True, u=only("codex"))
check("lagging low record cannot hide actual backstop", code == 1 and candidate(out)["reason"] == "actual_backstop:weekly")
logs([rollout(now - 60, 100), rollout(now, 2, now + 604800, swap=True)])
code, out = call(local=True, u=only("codex"))
check("new reset discards old-window high water", code == 0 and candidate(out)["windows"]["weekly"]["used_percent"] == 2)
logs([rollout(now, 100, limit_id="other-bucket")])
code, out = call(local=True, u=only("codex"))
check("unrelated model bucket gives no Codex capacity", code == 1 and candidate(out)["reason"].startswith("unknown_reading:"))
logs([rollout(now - 7200, 87)])
code, out = call(local=True, u=only("codex"))
check("old local burn reading cannot authorize new work", code == 1 and candidate(out)["reason"].startswith("stale_reading:"))
logs([rollout(now, 87)])
with (cx / "rollout-fixture.jsonl").open("a") as stream:
    stream.write('{"incomplete":')
code, _ = call(local=True, u=only("codex"))
check("partial appended line is not evidence", code == 0)
nine = rollout(now - 1, 100)
nine["timestamp"] = dt.datetime.fromtimestamp(now - 1, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.123456789Z")
logs([rollout(now - 60, 40), nine])
code, out = call(local=True, u=only("codex"))
check("nine-digit fractional timestamp at the cap is not dropped", code == 1
      and candidate(out)["reason"] == "actual_backstop:weekly")
logs([rollout(now, 87)])
with (cx / "rollout-fixture.jsonl").open("a") as stream:
    stream.write('{"timestamp":"2027-01-06T09:59:00Z","payload":{"rate_limits":{"limit_id":"codex","primary":{"window_minutes":10080,"used_percent":' + "9" * 309 + ',"resets_at":' + str(reset) + '}}}}\n')
code, _ = call(local=True, u=only("codex"))
check("a corrupt row with a huge number is skipped, not fatal", code == 0)
logs([rollout(now, 87)])
# A row stamped one second ahead (clock skew) is not evidence yet, but the
# decision expires when it becomes evidence; the same files then wait.
saved_claude = (root / "claude.jsonl").read_text()
(root / "claude.jsonl").write_text("".join(json.dumps(dict(t=t_, sd=dict(p=p_, r=now + 86400), fh=dict(p=None, r=None))) + "\n"
                                           for t_, p_ in ((now - 60, 40), (now + 1, 100))))
code, out = call(local=True, u=only("claude"))
check("an allow expires when a future-stamped row becomes evidence", code == 0 and out["valid_until"] == now + 1)
code, out = call(local=True, u=only("claude"), extra=("--now", str(now + 1)))
check("the same log at that moment waits on the cap", code == 1
      and candidate(out, "claude")["reason"] == "actual_backstop:weekly")
(root / "claude.jsonl").write_text(json.dumps(dict(t=now - 60, sd=dict(p=40, r=now + 86400), fh=dict(p=None, r=None))) + "\n"
                                   + json.dumps(dict(t=now + 1, sd=dict(p=None, r=None), fh=dict(p=None, r=None))) + "\n")
code, out = call(local=True, u=only("claude"))
check("an incomplete future snapshot also caps validity", code == 0 and out["valid_until"] == now + 1)
code, out = call(local=True, u=only("claude"), extra=("--now", str(now + 1)))
check("the incomplete snapshot then makes the window unknown", code == 1
      and candidate(out, "claude")["reason"] == "unknown_reading:weekly")
(root / "claude.jsonl").write_text(saved_claude)
# Resets R-180, R and R+2 for one Claude window: the 100% reading at R stays
# ambiguous evidence after the clock passes R, while R+2 is still live.
saved_claude = (root / "claude.jsonl").read_text()
(root / "claude.jsonl").write_text("".join(json.dumps(dict(t=now - 300 + 100 * i, sd=dict(p=p_, r=r_), fh=dict(p=None, r=None))) + "\n"
                                           for i, (p_, r_) in enumerate(((89, now - 180), (100, now), (90, now + 2)))))
for at in (now - 1, now, now + 1):
    code, out = call(local=True, u=only("claude"), extra=("--now", str(at)))
    check(f"jittered reset at the cap never admits at now{at - now:+d}", code == 1)
(root / "claude.jsonl").write_text(saved_claude)

# A valid duplicate cannot hide an invalid entry for the same recognized window.
p = copy.deepcopy(policy)
p["providers"]["codex"]["required_windows"] = ["weekly"]
for invalid_key, valid_key in (("secondary", "primary"), ("primary", "secondary")):
    for missing in ("resets_at", "used_percent"):
        partial = rollout(now, 40)
        partial["timestamp"] = now
        limits = partial["payload"]["rate_limits"]
        limits[valid_key] = dict(used_percent=40, window_minutes=10080, resets_at=reset)
        limits[invalid_key] = dict(used_percent=100, window_minutes=10080, resets_at=reset)
        limits[invalid_key][missing] = None
        logs([partial])
        code, out = call(p=p, local=True, u=only("codex"))
        check(f"invalid duplicate {invalid_key}.{missing} keeps weekly capacity unknown", code == 1
              and out["decision"] == "wait" and out["may_start"] is False
              and out["selection"] is None and candidate(out)["reason"] == "unknown_reading:weekly")
        complete = copy.deepcopy(partial)
        complete["payload"]["rate_limits"][invalid_key][missing] = reset if missing == "resets_at" else 100
        logs([complete])
        code, out = call(p=p, local=True, u=only("codex"))
        check("complete duplicate preserves the actual cap", code == 1
              and candidate(out)["reason"] == "actual_backstop:weekly"
              and candidate(out)["windows"]["weekly"]["used_percent"] == 100)
    complete["payload"]["rate_limits"][invalid_key]["used_percent"] = 45
    logs([complete])
    code, out = call(p=p, local=True, u=only("codex"))
    check("valid duplicates below the cap still allow using the higher reading", code == 0
          and candidate(out)["windows"]["weekly"]["used_percent"] == 45)
    logs([partial, rollout(now + 1, 40)])
    code, out = call(p=p, local=True, u=only("codex"), extra=("--now", str(now + 1)))
    check("a later complete snapshot clears duplicate uncertainty", code == 0
          and candidate(out)["windows"]["weekly"]["used_percent"] == 40)

# Independent-review regressions: reset jitter, lagging sessions and absent windows.
boundary_rows = [rollout(now - 120, 97, reset - 180),
                 rollout(now - 60, 100), rollout(now, 97, reset + 1)]
logs(boundary_rows)
code, out = call(local=True, u=only("codex"))
check("nearby reset groups cannot discard a recorded cap", code == 1
      and out["decision"] == "wait" and out["may_start"] is False
      and out["selection"] is None and candidate(out)["reason"] == "conflicting_reset:weekly")
logs(boundary_rows[1:])
code, out = call(local=True, u=only("codex"))
check("without the older anchor nearby cap stays in the same group", code == 1
      and candidate(out)["reason"] == "actual_backstop:weekly"
      and candidate(out)["windows"]["weekly"]["used_percent"] == 100)
logs(boundary_rows + [rollout(now + 60, 97, reset + 181)])
code, out = call(local=True, u=only("codex"), extra=("--now", str(now + 60)))
check("later reading in an overlapping group cannot settle the reset", code == 1
      and candidate(out)["reason"] == "conflicting_reset:weekly")
logs(boundary_rows + [rollout(now, 2, now + 604800)])
code, out = call(local=True, u=only("codex"))
check("simultaneous distinct generation does not settle the reset", code == 1
      and candidate(out)["reason"] == "conflicting_reset:weekly")
logs(boundary_rows + [rollout(now + 60, 2, now + 604800)])
code, out = call(local=True, u=only("codex"), extra=("--now", str(now + 60)))
check("clearly newer reset clears the ambiguous groups", code == 0
      and candidate(out)["windows"]["weekly"]["used_percent"] == 2)

logs([rollout(now - 15, 100), rollout(now, 98, reset + 2)])
p = copy.deepcopy(example)
p["enabled"] = True
u = only("codex", kind="review")
u["cost_percent"]["codex"]["weekly"] = 0.5
code, out = call(p=p, local=True, u=u)
check("two-second reset jitter cannot erase cap or override", code == 1
      and candidate(out)["reason"] == "actual_backstop:weekly"
      and candidate(out)["override"] == "codex-before-reset")
logs([rollout(now - 60, 81), rollout(now - 30, 100, now + 604800), rollout(now, 81)])
code, out = call(p=p, local=True, u=only("codex"))
check("lagging old generation cannot hide newer cap or revive override", code == 1
      and candidate(out)["reason"] == "conflicting_reset:weekly"
      and candidate(out)["override"] is None)
logs([rollout(now, 81), rollout(now, 2, now + 604800)])
code, out = call(local=True, u=only("codex"))
check("equal timestamp reset generations are ambiguous", code == 1
      and candidate(out)["reason"] == "conflicting_reset:weekly")
logs([rollout(now, 87, limit_id=None)])
code, _ = call(local=True, u=only("codex"))
check("null limit ID is the legacy default Codex bucket", code == 0)
partial = rollout(now, 87)
partial["payload"]["rate_limits"]["secondary"] = None
logs([rollout(now - 60, 87), partial])
code, out = call(local=True, u=only("codex"))
check("fresh explicit absent short window cannot borrow old evidence", code == 1
      and candidate(out)["reason"] == "unknown_reading:five_hour")
for short in (dict(p=100, r=None), dict(p=None, r=reset), dict(p="invalid", r=reset), {}, "invalid"):
    (root / "claude.jsonl").write_text(json.dumps(dict(t=now, sd=dict(p=40, r=reset), fh=short)) + "\n")
    code, out = call(local=True, u=only("claude"))
    check("first incomplete optional short window is unknown", code == 1
          and candidate(out, "claude")["reason"] == "unknown_reading:five_hour")
(root / "claude.jsonl").write_text(json.dumps(dict(t=now, sd=dict(p=100, r=reset),
                                                fh=dict(p=20, r=None))) + "\n")
code, out = call(local=True, u=only("claude"))
check("known cap is reported before another window's missing evidence", code == 1
      and candidate(out, "claude")["reason"] == "actual_backstop:weekly")

r = copy.deepcopy(readings)
r["providers"]["codex"]["weekly"] = point(87, reset_at=now + 604)
code, out = call(r=r, u=only("codex", duration=10))
check("automatic sprint validity ends at last viable start", code == 0
      and out["valid_until"] == now + 4)
code, out = call(r=r, u=only("codex", duration=10), extra=("--now", str(now + 4)))
check("last viable instant itself needs a new decision", code == 0
      and out["selection"]["phase"] == "normal")
p = copy.deepcopy(policy)
p["overrides"] = [dict(id="forced", provider="codex", starts_at=now - 60,
                       expires_at=now + 1215, set=dict(phase="sprint", target_percent=99))]
r["providers"]["codex"]["weekly"] = point(87, reset_at=now + 1215)
code, out = call(p=p, r=r, u=only("codex"))
check("forced sprint validity ends at last viable start", code == 0
      and out["valid_until"] == now + 15)
code, out = call(p=p, r=r, u=only("codex"), extra=("--now", str(now + 15)))
check("forced sprint at last viable instant must split", code == 1
      and candidate(out)["reason"] == "split_sprint_unit")
r["providers"]["codex"]["weekly"] = point(87, reset_at=now + 4 * 3600 + 10)
code, out = call(r=r, u=only("codex"))
check("decision expires when automatic sprint starts", code == 0 and out["valid_until"] == now + 10)
# 31 minutes as hours times 60 is 31.000000000000004: compare in exact seconds.
p = copy.deepcopy(policy)
p["providers"]["codex"]["sprint"]["max_unit_minutes"] = 45
r["providers"]["codex"]["weekly"] = point(87, reset_at=now + 31 * 60)
code, out = call(p=p, r=r, u=only("codex", duration=31))
check("automatic sprint excludes a unit exactly as long as the time left", code == 0
      and out["selection"]["phase"] == "normal")
p["overrides"] = [dict(id="forced31", provider="codex", starts_at=now - 60,
                       expires_at=now + 31 * 60, set=dict(phase="sprint", target_percent=99))]
code, out = call(p=p, r=r, u=only("codex", duration=31))
check("forced sprint splits a unit exactly as long as the time left", code == 1
      and candidate(out)["reason"] == "split_sprint_unit")
# 16.4 min is 983.9999999999999 s in floats; with exactly 984 s left the unit
# is outside an automatic sprint (normal 95% target waits) and splits a forced one.
p = copy.deepcopy(policy)
p["providers"]["codex"].update(target_percent=95, reserve_percent=1)
r["providers"]["codex"]["weekly"] = point(96, reset_at=now + 984)
u = only("codex", duration=16.4)
u["cost_percent"]["codex"]["weekly"] = 1
code, out = call(p=p, r=r, u=u)
check("fractional unit at the exact cutoff is outside an automatic sprint", code == 1
      and candidate(out)["reason"] == "target_budget:weekly")
p["overrides"] = [dict(id="forced164", provider="codex", starts_at=now - 60,
                       expires_at=now + 984, set=dict(phase="sprint", target_percent=99))]
code, out = call(p=p, r=r, u=u)
check("fractional unit at the exact cutoff splits a forced sprint", code == 1
      and candidate(out)["reason"] == "split_sprint_unit")
# A fractional reset epoch: the unit needs exactly the time left. Admission and
# expiry use one absolute last-start timestamp, so both paths agree.
p = copy.deepcopy(policy)
p["providers"]["codex"].update(target_percent=95, reserve_percent=1)
r["providers"]["codex"]["weekly"] = point(96, reset_at=now + 985.2)
u = only("codex", duration=16.42)
u["cost_percent"]["codex"]["weekly"] = 1
code, out = call(p=p, r=r, u=u)
check("fractional reset at the exact cutoff is outside an automatic sprint", code == 1)
p["overrides"] = [dict(id="forced1642", provider="codex", starts_at=now - 60,
                       expires_at=now + 985, set=dict(phase="sprint", target_percent=99))]
code, out = call(p=p, r=r, u=u)
check("fractional reset at the exact cutoff splits a forced sprint", code == 1
      and candidate(out)["reason"] == "split_sprint_unit")
# Reading age at exactly the limit with fractional values is stale, never an
# allow that has already expired.
p = copy.deepcopy(policy)
p["providers"]["codex"]["max_reading_age_seconds"] = 599.8
r = copy.deepcopy(readings)
r["providers"]["codex"]["weekly"] = point(40, at=now - 599.8, reset_at=now + 86400)
r["providers"]["codex"]["five_hour"] = point(20, at=now - 599.8)
code, out = call(p=p, r=r, u=only("codex"))
check("fractional reading age at the limit is stale", code == 1
      and candidate(out)["reason"].startswith("stale_reading:"))
r = copy.deepcopy(readings)
# 1.13 h is 4067.9999999999995 s in floats; exactly 4068 s left is inside.
p = copy.deepcopy(policy)
p["providers"]["codex"]["sprint"]["within_hours"] = 1.13
r["providers"]["codex"]["weekly"] = point(87, reset_at=now + 4068)
code, out = call(p=p, r=r, u=only("codex", duration=10))
check("sprint window boundary is exact in seconds", code == 0 and out["selection"]["phase"] == "sprint")
# Two rows stamped in the same second name different generations: still a
# conflict after the earlier reset passes.
saved_claude = (root / "claude.jsonl").read_text()
(root / "claude.jsonl").write_text("".join(json.dumps(dict(t=now - 1, sd=dict(p=p_, r=r_), fh=dict(p=None, r=None))) + "\n"
                                           for p_, r_ in ((10, now), (40, now + 600000))))
code, out = call(local=True, u=only("claude"))
check("simultaneous generations stay a conflict after the earlier reset", code == 1
      and candidate(out, "claude")["reason"] == "conflicting_reset:weekly")
(root / "claude.jsonl").write_text(saved_claude)

# A stale high weekly value from the first minutes of a week does not count.
opened = now - 300
def logged(at, used):
    return json.dumps(dict(t=at, sd=dict(p=used, r=opened + 604800), fh=dict(p=1, r=now + 3600))) + "\n"
(root / "claude.jsonl").write_text(logged(now - 100, 3) + logged(now - 60, 99))
code, out = call(local=True, u=only("claude"))
check("an early-window carried reading is ignored", code == 0 and out["selection"]["provider"] == "claude"
      and "ACTUAL 3%" in out["brief"])
(root / "claude.jsonl").write_text(saved_claude)

# Fresh process + same inputs gives the same decision; no memory or policy writes.
args = [sys.executable, str(command), "--now", str(now), "--policy", write("policy.json", policy),
        "--unit", write("unit.json", unit), "--readings", write("readings.json", readings)]
def snapshot():
    return {str(p.relative_to(root)): p.read_bytes() for p in root.rglob("*") if p.is_file()}
before = snapshot()
first = subprocess.run(args, env=env, capture_output=True, timeout=5)
second = subprocess.run(args, env=env, capture_output=True, timeout=5)
check("restarts/compaction cannot lose policy", first.returncode == 0 and first.stdout == second.stdout)
brief = subprocess.run(args + ["--format", "brief"], env=env, text=True, capture_output=True, timeout=5)
check("brief renderer uses the same decision", brief.stdout.strip() == json.loads(first.stdout)["brief"])
check("decision command writes nothing", snapshot() == before)
check("no provider, network, scheduler or notification command", not (root / "mv/tripwire").exists())
print(f"passed={checks} failed=0")
PY
