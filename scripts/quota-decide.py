#!/usr/bin/env python3
"""Opt-in, read-only quota admission. No provider calls, writes, or reservations.

See docs/README-usage-calibration.md for the v1 policy and unit contracts.
Exit 0: allow, 1: wait, 2: invalid input, 3: disabled (not an admission).
"""
import argparse
import copy
import datetime as dt
import hashlib
import heapq
import json
import math
import os
from pathlib import Path
import re
import stat
import sys
import time

PROVIDERS = {"claude", "codex"}
WINDOWS = {"weekly", "five_hour"}
PHASES = {"normal", "sprint", "conserve"}
TIERS = PHASES | {"mechanical", "review"}
MAX_TIME = 32503680000  # seconds, not milliseconds
MAX_JSON = 262144
TAIL_BYTES = 1048576
RESET_SLOP = 180  # existing router's tolerance; compare to fixed anchors, never chain


def require(condition, message):
    if not condition:
        raise ValueError(message)


def number(value, low=0, high=100):
    return type(value) in (int, float) and math.isfinite(value) and low <= value <= high


def fields(value, required, optional=()):
    require(isinstance(value, dict) and set(required) <= value.keys()
            and value.keys() <= set(required) | set(optional), "invalid object fields")


def epoch(value):
    if isinstance(value, str):
        try:
            value = float(value)
        except ValueError:
            pass
    if number(value, 1, MAX_TIME):
        return float(value)
    require(isinstance(value, str), "time must be seconds or timezone-qualified ISO8601")
    try:
        # Python 3.9 accepts only 3 or 6 fractional digits; normalize to 6 so a
        # nine-digit rollout timestamp is not silently dropped.
        value = re.sub(r"(T\d\d:\d\d:\d\d)\.(\d+)", lambda m: m.group(1) + "." + (m.group(2) + "000000")[:6], value)
        stamp = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
        require(stamp.tzinfo is not None, "time requires a timezone")
        result = stamp.timestamp()
        require(number(result, 1, MAX_TIME), "time outside supported range")
        return result
    except (ValueError, OverflowError):
        raise ValueError("time must be seconds or timezone-qualified ISO8601") from None


def iso(value):
    return dt.datetime.fromtimestamp(value, dt.timezone.utc).isoformat().replace("+00:00", "Z")


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, "duplicate JSON key")
        result[key] = value
    return result


def read_json(path):
    # Do not block on a FIFO or read an arbitrarily large input.
    source = Path(path)
    require(stat.S_ISREG(source.stat().st_mode), "input must be a regular file")
    with source.open("rb") as stream:
        data = stream.read(MAX_JSON + 1)
    require(len(data) <= MAX_JSON, "input exceeds size limit")
    return json.loads(data, object_pairs_hook=unique_object)


def validate_policy(policy):
    fields(policy, {"version", "enabled", "providers", "overrides"})
    require(type(policy["version"]) is int and policy["version"] == 1, "unsupported policy version")
    require(type(policy["enabled"]) is bool, "enabled must be a boolean")
    providers = policy["providers"]
    require(isinstance(providers, dict) and providers and providers.keys() <= PROVIDERS,
            "invalid providers")
    for cfg in providers.values():
        fields(cfg, {"hard_stop_actual_percent", "target_percent", "reserve_percent", "priority",
                     "max_reading_age_seconds", "required_windows", "sprint", "tiers"})
        hard = cfg["hard_stop_actual_percent"]
        require(number(hard, 1, 100) and number(cfg["target_percent"], 1, hard)
                and number(cfg["reserve_percent"], 0, hard), "invalid quota thresholds")
        require(number(cfg["priority"], 0, 100), "invalid priority")
        require(number(cfg["max_reading_age_seconds"], 1, 3600), "invalid reading age")
        required = cfg["required_windows"]
        require(isinstance(required, list) and all(isinstance(w, str) for w in required)
                and "weekly" in required and set(required) <= WINDOWS
                and len(set(required)) == len(required), "invalid required windows")
        sprint = cfg["sprint"]
        fields(sprint, {"enabled", "within_hours", "target_percent", "max_unit_minutes"})
        require(type(sprint["enabled"]) is bool and number(sprint["within_hours"], 0.01, 24)
                and number(sprint["target_percent"], cfg["target_percent"], hard)
                and number(sprint["max_unit_minutes"], 1, 60), "invalid sprint")
        fields(cfg["tiers"], TIERS)
        for tier in cfg["tiers"].values():
            fields(tier, {"model", "effort"})
            require(isinstance(tier["model"], str)
                    and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._:-]{0,95}", tier["model"]),
                    "invalid model token")
            require(isinstance(tier["effort"], str)
                    and tier["effort"] in {"minimal", "low", "medium", "high", "xhigh", "max"},
                    "invalid effort")
    overrides = policy["overrides"]
    require(isinstance(overrides, list), "overrides must be an array")
    seen = set()
    intervals = {provider: [] for provider in providers}
    for rule in overrides:
        fields(rule, {"id", "provider", "starts_at", "expires_at", "set"}, {"weekly_reset_at"})
        require(isinstance(rule["id"], str) and re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,63}", rule["id"])
                and rule["id"] not in seen, "invalid or duplicate override ID")
        seen.add(rule["id"])
        require(isinstance(rule["provider"], str) and rule["provider"] in providers,
                "invalid override provider")
        start, end = epoch(rule["starts_at"]), epoch(rule["expires_at"])
        require(start < end, "override must expire after it starts")
        if "weekly_reset_at" in rule:
            require(start < epoch(rule["weekly_reset_at"]) and end <= epoch(rule["weekly_reset_at"]),
                    "override cannot outlive its bound reset")
        intervals[rule["provider"]].append((start, end))
        patch = rule["set"]
        fields(patch, (), {"target_percent", "priority", "phase"})
        require(bool(patch), "empty override")
        if "target_percent" in patch:
            require(number(patch["target_percent"], 1, providers[rule["provider"]]["hard_stop_actual_percent"]),
                    "override target exceeds actual backstop")
        if "priority" in patch:
            require(number(patch["priority"], 0, 100), "invalid override priority")
        if "phase" in patch:
            require(isinstance(patch["phase"], str) and patch["phase"] in PHASES, "invalid override phase")
    for spans in intervals.values():
        spans.sort()
        require(all(left[1] <= right[0] for left, right in zip(spans, spans[1:])),
                "overlapping overrides for one provider")


def validate_unit(unit, policy):
    fields(unit, {"kind", "duration_minutes", "eligible_providers", "cost_percent"})
    require(isinstance(unit["kind"], str) and unit["kind"] in {"work", "mechanical", "review"},
            "invalid unit kind")
    require(number(unit["duration_minutes"], 1, 1440), "invalid unit duration")
    eligible = unit["eligible_providers"]
    require(isinstance(eligible, list) and eligible and all(isinstance(p, str) for p in eligible)
            and set(eligible) <= policy["providers"].keys() and len(set(eligible)) == len(eligible),
            "invalid eligible providers")
    fields(unit["cost_percent"], set(eligible))
    for costs in unit["cost_percent"].values():
        fields(costs, {"weekly"}, {"five_hour"})
        require(all(number(value, 0.001, 100) for value in costs.values()),
                "costs must be positive percentage points per window")


def reading(value):
    fields(value, {"used_percent", "observed_at", "resets_at"})
    require(number(value["used_percent"], 0, 1000), "invalid actual usage")
    result = dict(value, observed_at=epoch(value["observed_at"]), resets_at=epoch(value["resets_at"]))
    require(result["observed_at"] < result["resets_at"], "invalid reading window")
    return result


def supplied_readings(path):
    data = read_json(path)
    fields(data, {"version", "providers"})
    require(type(data["version"]) is int and data["version"] == 1, "unsupported readings version")
    fields(data["providers"], (), PROVIDERS)
    result = {}
    for provider, values in data["providers"].items():
        fields(values, (), WINDOWS | {"forecast_percent"})
        result[provider] = {}
        for window in WINDOWS:
            if values.get(window) is not None:
                result[provider][window] = reading(values[window])
        forecast = values.get("forecast_percent")
        require(forecast is None or number(forecast, 0, 10000), "invalid advisory forecast")
        result[provider]["forecast_percent"] = forecast
    return result


def tail_rows(path):
    try:
        if not stat.S_ISREG(path.stat().st_mode):
            return
        with path.open("rb") as stream:
            size = os.fstat(stream.fileno()).st_size
            offset = max(0, size - TAIL_BYTES)
            stream.seek(offset)
            if offset:
                stream.readline()
            # A concurrently growing file cannot extend this read indefinitely.
            for line in stream.read(TAIL_BYTES).splitlines():
                try:
                    value = json.loads(line)
                    if isinstance(value, dict):
                        yield value
                except (ValueError, UnicodeError):
                    continue
    except OSError:
        return


def local_readings(now, providers):
    """Same passive sources as usage-route; deliberately no cache or forecast gate."""
    points = {p: {w: [] for w in WINDOWS} for p in providers}
    snapshots = {}
    reported_windows = {p: set() for p in providers}
    future = {}  # earliest row stamped after now, per provider: it can change the decision then

    def snapshot(provider, at, present, reported):
        try:
            at = epoch(at)
        except (ValueError, TypeError, OverflowError):  # a corrupt row is skipped, not fatal
            return
        if at > now:
            # Even an incomplete snapshot changes the decision once it is current.
            future[provider] = min(future.get(provider, at), at)
            return
        reported_windows[provider].update(reported)
        previous = snapshots.get(provider)
        if previous is None or at > previous[0]:
            snapshots[provider] = (at, present)
        elif at == previous[0]:
            snapshots[provider] = (at, present & previous[1])

    def carried_over(val, at):
        """A weekly reading of 5 percent or more from the first 10 minutes of its window is the
        old week's value under the new reset time (the router's rule, usage-route.sh)."""
        used, reset = val.get("p"), val.get("r")
        if not (number(used, 5, 1000) and number(at, 0, MAX_TIME) and number(reset, 1, MAX_TIME * 1000)):
            return False
        if reset > 100000000000:
            reset /= 1000
        return -RESET_SLOP <= at - (reset - 604800) <= 600

    def add(provider, window, at, used, reset):
        try:
            if number(reset, 100000000000, MAX_TIME * 1000):
                reset /= 1000  # statusline versions can report reset milliseconds
            row = reading(dict(observed_at=at, used_percent=used, resets_at=reset))
            if row["observed_at"] <= now:
                points[provider][window].append(row)
                return True
            future[provider] = min(future.get(provider, row["observed_at"]), row["observed_at"])
        except (ValueError, TypeError, OverflowError):  # a corrupt row is skipped, not fatal
            pass
        return False

    if "claude" in providers:
        mv = Path(os.environ.get("MEGAVIBE_HOME") or str(Path.home() / ".megavibe"))
        source = Path(os.environ.get("MEGAVIBE_USAGE_FILE") or str(mv / "usage/claude.jsonl"))
        for row in tail_rows(source):
            present = set()
            reported = set()
            for key, window in (("sd", "weekly"), ("fh", "five_hour")):
                val = row.get(key)
                if window == "weekly" and isinstance(val, dict) and carried_over(val, row.get("t")):
                    # Ignored, not missing: it says nothing about the other readings.
                    reported.add(window)
                    present.add(window)
                    continue
                unreported = val is None or (isinstance(val, dict) and {"p", "r"} <= val.keys()
                                              and val["p"] is None and val["r"] is None)
                if not unreported:
                    reported.add(window)
                if isinstance(val, dict) and add("claude", window, row.get("t"), val.get("p"), val.get("r")):
                    present.add(window)
            if "sd" in row or "fh" in row:
                snapshot("claude", row.get("t"), present, reported)
    if "codex" in providers:
        root = Path(os.environ.get("MEGAVIBE_CODEX_HOME") or os.environ.get("CODEX_HOME")
                    or str(Path.home() / ".codex"))

        def paths():
            for path in (root / "sessions").glob("**/rollout-*.jsonl"):
                try:
                    yield path.stat().st_mtime, str(path)
                except OSError:
                    continue

        for _, name in heapq.nlargest(40, paths()):
            for row in tail_rows(Path(name)):
                payload = row.get("payload")
                limits = payload.get("rate_limits") if isinstance(payload, dict) else None
                if not isinstance(limits, dict) or limits.get("limit_id") not in (None, "codex"):
                    continue
                present = set()
                invalid = set()
                reported = set()
                for key in ("primary", "secondary"):
                    val = limits.get(key)
                    if not isinstance(val, dict):
                        continue
                    minutes = val.get("window_minutes")
                    window = "weekly" if minutes == 10080 else "five_hour" if minutes == 300 else None
                    if window:
                        reported.add(window)
                    if window and add("codex", window, row.get("timestamp"), val.get("used_percent"), val.get("resets_at")):
                        present.add(window)
                    elif window:
                        invalid.add(window)
                # A valid sibling cannot clear uncertainty about the same window.
                snapshot("codex", row.get("timestamp"), present - invalid, reported)
    result = {}
    for provider, windows in points.items():
        result[provider] = {"_next_row_at": future[provider]} if provider in future else {}
        for window, rows in windows.items():
            if window in reported_windows[provider] and window not in snapshots[provider][1]:
                result[provider].setdefault("_missing", []).append(window)
            if not rows:
                continue
            # Group jitter against each group's first reset, not adjacent rows:
            # successive small movements must not merge unrelated windows.
            anchors = {}
            anchor = None
            for reset in sorted({r["resets_at"] for r in rows}):
                if anchor is None or reset - anchor > RESET_SLOP:
                    anchor = reset
                anchors[reset] = anchor
            latest = max(rows, key=lambda r: (r["observed_at"], r["used_percent"]))
            selected = anchors[latest["resets_at"]]
            other = [r for r in rows if anchors[r["resets_at"]] != selected]
            if any(abs(r["resets_at"] - selected) <= RESET_SLOP
                   or r["observed_at"] == latest["observed_at"]
                   or (r["resets_at"] > now and anchors[r["resets_at"]] > selected)
                   for r in other):
                # Newer generations conflict, and simultaneous ones even after the
                # earlier reset passes. A lower group's
                # live reset within jitter of the selected anchor is ambiguous
                # too, even after that reset passes: the selected window is still
                # live, and a grouping boundary cannot discard nearby cap evidence.
                result[provider].setdefault("_conflicts", []).append(window)
            same = [r for r in rows if anchors[r["resets_at"]] == selected]
            result[provider][window] = dict(latest, resets_at=selected,
                                            used_percent=max(r["used_percent"] for r in same))
    return result


# Each deadline is one absolute timestamp, used both to admit and to expire a
# decision: comparing now - x with a span can disagree with x + span by an ulp.
def last_start(weekly, unit):
    return weekly["resets_at"] - round(unit["duration_minutes"] * 60, 6)


def sprint_opens(weekly, sprint):
    return weekly["resets_at"] - round(sprint["within_hours"] * 3600, 6)


def stale_at(row, cfg):
    return row["observed_at"] + cfg["max_reading_age_seconds"]


def candidate(provider, cfg, values, unit, now, active):
    weekly = values.get("weekly")
    phase = cfg.get("phase", "normal")
    target = cfg["target_percent"]
    left = (weekly["resets_at"] - now) / 3600 if weekly else 0
    sprint = cfg["sprint"]
    if ("phase" not in cfg and sprint["enabled"] and weekly
            and sprint_opens(weekly, sprint) <= now < weekly["resets_at"]
            and unit["duration_minutes"] <= sprint["max_unit_minutes"]
            and now < last_start(weekly, unit)):
        phase = "sprint"
        # An override's explicit target wins over the ordinary sprint target.
        if not active or "target_percent" not in active["set"]:
            target = sprint["target_percent"]
    tier_name = unit["kind"] if unit["kind"] in {"mechanical", "review"} else phase
    result = dict(provider=provider, phase=phase, target_percent=target,
                  hard_stop_actual_percent=cfg["hard_stop_actual_percent"], reserve_percent=cfg["reserve_percent"],
                  priority=cfg["priority"], model=cfg["tiers"][tier_name]["model"],
                  effort=cfg["tiers"][tier_name]["effort"], override=active["id"] if active else None,
                  windows={w: values[w] for w in WINDOWS if w in values},
                  forecast_percent=values.get("forecast_percent"), reason="eligible", eligible=True)

    def deny(reason):
        result.update(eligible=False, reason=reason)
        return result

    uncertain = set(values.get("_missing", [])) | set(values.get("_conflicts", []))
    considered = set(cfg["required_windows"]) | (values.keys() & WINDOWS) | uncertain
    # Report a known actual backstop even when another required window is missing.
    for window in sorted(considered):
        row = values.get(window)
        if window not in uncertain and row and row["observed_at"] <= now < row["resets_at"] and row["used_percent"] >= cfg["hard_stop_actual_percent"]:
            return deny("actual_backstop:" + window)
    for window in sorted(considered):
        if window in values.get("_conflicts", []):
            return deny("conflicting_reset:" + window)
        if window in values.get("_missing", []):
            return deny("unknown_reading:" + window)
        row = values.get(window)
        if not row:
            return deny("unknown_reading:" + window)
        if row["observed_at"] > now:
            return deny("future_reading:" + window)
        if row["resets_at"] <= now:
            return deny("reset_needs_reading:" + window)
        if now >= stale_at(row, cfg):
            return deny("stale_reading:" + window)
        cost = unit["cost_percent"][provider].get(window)
        if cost is None:
            return deny("missing_cost:" + window)
        # The target is a soft weekly allocation budget. Other windows and required
        # review use the actual cap, still with a per-unit estimate and reserve.
        ceiling = target if window == "weekly" and unit["kind"] != "review" else cfg["hard_stop_actual_percent"]
        # Round away binary float noise: 90.2 + 0.4 + 4.4 must equal a 95 ceiling.
        if round(row["used_percent"] + cost + cfg["reserve_percent"], 9) > ceiling:
            return deny(("target_budget:" if ceiling < cfg["hard_stop_actual_percent"] else "unit_headroom:") + window)
    if phase == "sprint" and (unit["duration_minutes"] > sprint["max_unit_minutes"]
                              or now >= last_start(weekly, unit)):
        return deny("split_sprint_unit")
    # Spend the greater remaining target deficit per hour, normalized by this
    # unit's estimated cost on that subscription. Forecasts never veto admission.
    result["allocation_score"] = max(0, target - weekly["used_percent"] - cfg["reserve_percent"]) / left / unit["cost_percent"][provider]["weekly"]
    return result


def decide(policy, unit, readings, now):
    configs = copy.deepcopy(policy["providers"])
    active = {}
    valid_until = now + 60
    for rule in policy["overrides"]:
        start, end = epoch(rule["starts_at"]), epoch(rule["expires_at"])
        if start > now:
            valid_until = min(valid_until, start)
        if start <= now < end:
            values = readings.get(rule["provider"], {})
            weekly = values.get("weekly")
            if "weekly_reset_at" in rule and (not weekly or "weekly" in values.get("_conflicts", [])
                    or "weekly" in values.get("_missing", [])
                    or abs(weekly["resets_at"] - epoch(rule["weekly_reset_at"])) > RESET_SLOP):
                continue
            configs[rule["provider"]].update(rule["set"])
            active[rule["provider"]] = rule
            valid_until = min(valid_until, end)
    candidates = []
    for provider in sorted(unit["eligible_providers"]):
        # A row stamped after now is not evidence yet, but the decision must be
        # re-made when it becomes evidence (clock skew between writers).
        upcoming = readings.get(provider, {}).get("_next_row_at")
        if upcoming is not None and upcoming > now:
            valid_until = min(valid_until, upcoming)
        candidates.append(candidate(provider, configs[provider], readings.get(provider, {}),
                                    unit, now, active.get(provider)))
        cfg = configs[provider]
        weekly = readings.get(provider, {}).get("weekly")
        if weekly and (cfg.get("phase") == "sprint" or
                       ("phase" not in cfg and cfg["sprint"]["enabled"]
                        and unit["duration_minutes"] <= cfg["sprint"]["max_unit_minutes"])):
            boundaries = [last_start(weekly, unit)]
            if "phase" not in cfg:
                boundaries.append(sprint_opens(weekly, cfg["sprint"]))
            for boundary in boundaries:
                if boundary > now:
                    valid_until = min(valid_until, boundary)
    eligible = [c for c in candidates if c["eligible"]]
    selected = max(eligible, key=lambda c: (c["priority"], c["allocation_score"], c["provider"]), default=None)
    if selected:
        for row in selected["windows"].values():
            valid_until = min(valid_until, row["resets_at"],
                              stale_at(row, configs[selected["provider"]]))
    digest = hashlib.sha256(json.dumps(policy, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
    result = dict(version=1, decision="allow" if selected else "wait", may_start=bool(selected),
                  policy_sha256=digest, evaluated_at=now, valid_until=valid_until,
                  selection=({k: selected[k] for k in ("provider", "model", "effort", "phase")} if selected else None),
                  candidates=candidates, active_overrides=[dict(id=r["id"], provider=r["provider"],
                                                               expires_at=epoch(r["expires_at"])) for r in active.values()])
    lines = ["Quota policy " + digest[:12] + "; decision=" + result["decision"] + "; recheck by " + iso(valid_until) + "."]
    for provider, cfg in sorted(configs.items()):
        match = next((c for c in candidates if c["provider"] == provider), None)
        target = match["target_percent"] if match else cfg["target_percent"]
        lines.append(f"{provider}: weekly target {target:g}%; hard stop at ACTUAL {cfg['hard_stop_actual_percent']:g}% in any observed window; reserve {cfg['reserve_percent']:g} points; priority {cfg['priority']:g}.")
    for rule in result["active_overrides"]:
        lines.append(f"Temporary {rule['id']} ({rule['provider']}) expires {iso(rule['expires_at'])}.")
    if selected:
        lines.append(f"This {unit['kind']} unit: {selected['provider']}, model={selected['model']}, effort={selected['effort']}, phase={selected['phase']}; estimated duration {unit['duration_minutes']:g} minutes.")
        for window, row in sorted(selected["windows"].items()):
            lines.append(f"{window}: ACTUAL {row['used_percent']:g}%, estimate +{unit['cost_percent'][selected['provider']][window]:g} points, observed {iso(row['observed_at'])}, resets {iso(row['resets_at'])}.")
    else:
        lines.append("Do not start this unit: " + "; ".join(c["provider"] + " " + c["reason"] for c in candidates) + ".")
    lines.append("Forecasts are advisory, never the hard backstop. Finish the defined unit and its verification; do not lower review quality or invent work to consume quota. Re-evaluate before another unit, retry, fallback or spawn. This decision reserves no quota.")
    result["brief"] = "\n".join(lines)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--policy", help="explicit private policy path (default: $MEGAVIBE_QUOTA_POLICY); no auto-discovery")
    parser.add_argument("--unit", help="JSON unit: kind, duration_minutes, eligible_providers, cost_percent")
    parser.add_argument("--readings", help="normalized JSON snapshot instead of passive local usage logs")
    parser.add_argument("--now", help="fixed epoch seconds or timezone-qualified ISO8601 (replay/tests only)")
    parser.add_argument("--format", choices=("json", "brief"), default="json")
    args = parser.parse_args()
    try:
        # An unset or empty variable means no policy; an explicit empty --policy is invalid.
        path = args.policy if args.policy is not None else (os.environ.get("MEGAVIBE_QUOTA_POLICY") or None)
        require(path != "", "empty --policy path")
        policy = read_json(path) if path else None
        if path:
            validate_policy(policy)
        if policy is None or not policy["enabled"]:
            result = dict(version=1, decision="disabled", may_start=None, brief="Quota policy disabled; no admission decision.")
            code = 3
        else:
            require(args.unit is not None, "enabled policy requires --unit")
            unit = read_json(args.unit)
            validate_unit(unit, policy)
            now = epoch(args.now) if args.now is not None else time.time()
            readings = supplied_readings(args.readings) if args.readings is not None else local_readings(now, unit["eligible_providers"])
            result = decide(policy, unit, readings, now)
            code = 0 if result["may_start"] else 1
    except (OSError, ValueError, TypeError, UnicodeError, OverflowError, RecursionError):
        # Inputs and paths can contain private identifiers. Diagnostics deliberately
        # do not echo their values or a raw exception/traceback.
        result = dict(version=1, decision="error", may_start=False,
                      brief="Invalid or unreadable quota input; check the v1 policy, unit and readings contracts.")
        code = 2
    print(result["brief"] if args.format == "brief" else json.dumps(result, sort_keys=True, allow_nan=False))
    return code


if __name__ == "__main__":
    sys.exit(main())
