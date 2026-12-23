#!/usr/bin/env python3
"""Passive quota observations and user-entered reset credits; never perform resets."""
import argparse
import contextlib
import datetime as dt
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time

PROVIDERS = ("claude", "codex")
WINDOWS = ("weekly", "five-hour")
MAX_TIME = 32503680000  # year 3000; reject milliseconds in CLI/ledger
FRESH = 35 * 60
LEAD = 60 * 60
# Sessions report one reset a few seconds apart; usage-route.sh groups resets
# within three minutes of the selected epoch, so this helper does too.
JITTER = 180


def number(value, maximum=MAX_TIME):
    return type(value) in (int, float) and math.isfinite(value) and 0 <= value < maximum


def epoch(value):
    try:
        if re.fullmatch(r"[0-9]+", value):
            result = int(value)
        else:
            # Python 3.9 accepts only 3 or 6 fractional digits; normalize to 6.
            value = re.sub(r"(T\d\d:\d\d:\d\d)\.(\d+)", lambda m: m.group(1) + "." + (m.group(2) + "000000")[:6], value)
            date = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
            if date.tzinfo is None:
                raise ValueError()
            result = int(date.timestamp())
        if not number(result):
            raise ValueError()
        return result
    except (ValueError, OverflowError):
        raise ValueError("time must be epoch seconds or ISO8601 with an explicit timezone") from None


def iso(value):
    return dt.datetime.fromtimestamp(value, dt.timezone.utc).isoformat().replace("+00:00", "Z")


def identifier(value):
    if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_-]{0,47}", value):
        raise ValueError("credit ID must be 1–48 letters, digits, underscores or hyphens")
    return value


def validate(row):
    if not isinstance(row, dict) or row.get("version") != 1:
        raise ValueError("invalid ledger version")
    kind = row.get("kind")
    fields = {"credit": {"id", "provider", "window", "expires_at"},
              "observation": {"provider", "window", "observed_at", "resets_at", "used_percent"},
              "done": {"id"}, "receipt": {"id", "reason"}}
    if kind not in fields or set(row) != fields[kind] | {"version", "kind"}:
        raise ValueError("invalid ledger record")
    if "id" in row:
        identifier(row["id"])
    if "provider" in row and (row["provider"] not in PROVIDERS or row["window"] not in WINDOWS):
        raise ValueError("invalid provider or window")
    for key in ("expires_at", "observed_at", "resets_at"):
        if key in row and (type(row[key]) is not int or not number(row[key])):
            raise ValueError("invalid ledger timestamp")
    if kind == "observation" and (not number(row["used_percent"], 1001)
                                   or row["resets_at"] <= row["observed_at"]):
        raise ValueError("invalid window observation")
    if kind == "receipt" and row["reason"] not in ("expiry", "pressure"):
        raise ValueError("invalid receipt reason")
    return row


def encoded(row):
    return json.dumps(row, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()


def record(kind, **values):
    return validate(dict(version=1, kind=kind, **values))


def regular(path):
    # Refuse special files (including FIFOs) before opening them.
    return stat.S_ISREG(path.lstat().st_mode)


def load(root):
    if not root.exists():
        return []
    rows = []
    for path in sorted(root.glob("*.json")):
        if not regular(path) or path.stat().st_size > 4096:
            raise ValueError("ledger exceeds limits or contains a non-regular record")
        row = validate(json.loads(path.read_text()))
        if path.name != hashlib.sha256(encoded(row)).hexdigest() + ".json":
            raise ValueError("ledger record name/content mismatch")
        rows.append(row)
    credits = {}
    for row in rows:
        if row["kind"] == "credit":
            if row["id"] in credits and credits[row["id"]] != row:
                raise ValueError("conflicting credit ID; reconcile the private ledger before continuing")
            credits[row["id"]] = row
    return rows


class LedgerAclError(ValueError):
    pass


def has_acl(path):
    # macOS lists ACL entries under `ls -lde` as indented "N: ..." lines.
    out = subprocess.run(["/bin/ls", "-lde", str(path)], capture_output=True, text=True, timeout=5)
    if out.returncode != 0:
        raise OSError("cannot inspect ledger permissions")
    return any(re.match(r"\s*\d+: ", line) for line in out.stdout.splitlines()[1:])


@contextlib.contextmanager
def locked(root):
    created = not root.exists()
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    if sys.platform == "darwin":
        # Mode 0700/0600 is not private if an inherited ACL grants other users
        # read access (a shared sync parent can). Strip ACLs only from a ledger
        # directory created here; never touch one that already existed.
        try:
            if created:
                subprocess.run(["/bin/chmod", "-N", str(root)], check=True, timeout=5, capture_output=True)
            elif has_acl(root.resolve()):  # a symlinked ledger: inspect its target
                raise LedgerAclError()
        except subprocess.SubprocessError as error:
            raise OSError("cannot set ledger permissions") from error
    fd = os.open(root / ".lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield
    finally:
        os.close(fd)


def save(root, rows):
    for row in rows:
        data = encoded(row)
        path = root / (hashlib.sha256(data).hexdigest() + ".json")
        if path.exists():
            continue
        # Same-directory replacement: readers see a complete immutable record.
        with tempfile.NamedTemporaryFile(dir=root, prefix=".pending-", delete=False) as out:
            out.write(data + b"\n")
            out.flush()
            os.fsync(out.fileno())
        os.replace(out.name, path)


def compact(root, rows, new, now):
    """Bound derived history; never prune credits, dismissals or receipts.

    Keep the first/last observation of each minute in the current window's
    history from six hours before the latest usable observation, or before a
    peak at most FRESH older (at most about 790 per provider/window), plus the
    epoch's peak and its anchor row. Keep one future point
    separately so clock skew cannot displace the latest usable observation.
    Read-only commands never compact, and a peer's unpruned merge is readable.
    """
    combined = rows + new
    keep = {encoded(r): r for r in combined if r["kind"] != "observation"}
    for provider in PROVIDERS:
        for window in WINDOWS:
            points = [r for r in combined if r["kind"] == "observation"
                      and r["provider"] == provider and r["window"] == window]
            latest = selected(points, provider, window, now)
            group, _, anchor_row = epoch_rows([r for r in points if r["observed_at"] <= now], window)
            if anchor_row is not None:
                # The row that sets the epoch's reset stamp also fixes its settle
                # window: dropping it would let a carried-over row count again.
                keep[encoded(anchor_row)] = anchor_row
            future = [r for r in points if r["observed_at"] > now]
            if future:
                row = max(future, key=lambda r: (r["observed_at"], r["used_percent"]))
                keep[encoded(row)] = row
            if latest is None:
                # A window that opened moments ago: keep its rows until one settles.
                for row in group:
                    keep[encoded(row)] = row
                continue
            # selected() reports the epoch's peak; keep the row that carries it.
            _, peak, _ = epoch_rows([r for r in points if r["observed_at"] <= now], window)
            keep[encoded(peak)] = peak
            # Pace is timed from a fresh peak, so keep six hours before it too;
            # an old peak cannot drive a forecast and widens nothing.
            fresh_peak = latest["observed_at"] - peak["observed_at"] <= FRESH
            since = min(latest["observed_at"], peak["observed_at"] if fresh_peak else latest["observed_at"]) - 21600
            buckets = {}
            for row in points:
                if (abs(row["resets_at"] - latest["resets_at"]) > JITTER
                        or not since <= row["observed_at"] <= latest["observed_at"]):
                    continue
                buckets.setdefault(row["observed_at"] // 60, []).append(row)
            for bucket in buckets.values():
                key = lambda r: (r["observed_at"], r["used_percent"])
                for row in (min(bucket, key=key), max(bucket, key=key)):
                    keep[encoded(row)] = row
    # Publish retained records before removing derived observations. Only remove
    # validated records we loaded, not unseen files arriving via private sync.
    save(root, keep.values())
    for row in rows:
        data = encoded(row)
        if row["kind"] == "observation" and data not in keep:
            path = root / (hashlib.sha256(data).hexdigest() + ".json")
            path.unlink(missing_ok=True)


def tail_rows(path):
    try:
        # A usage log may be a symlink to a regular file (as the statusline and
        # router accept); special files are still refused. Ledger reads stay strict.
        if not path.exists() or not stat.S_ISREG(path.stat().st_mode):
            return
        with path.open("rb") as stream:
            offset = max(0, path.stat().st_size - 1048576)
            stream.seek(offset)
            if offset:
                stream.readline()  # partial JSON line
            for line in stream:
                try:
                    row = json.loads(line)
                    if isinstance(row, dict):
                        yield row
                except (ValueError, UnicodeError):
                    continue  # a partially appended source row is not evidence
    except OSError:
        # Usage logs are optional evidence. An unavailable or disappearing file
        # must not suppress other sources or saved credit expiries. Ledger reads
        # use load(), not this best-effort reader, and still fail closed.
        return


def observations(mv, now):
    found = []

    def add(provider, window, at, percent, reset):
        if not number(at) or at > now or not number(percent, 1001):
            return
        try:
            # Claude statusline versions have supplied seconds, ms and ISO8601.
            if isinstance(reset, str):
                reset = epoch(reset)
            if number(reset, MAX_TIME * 1000) and reset > 100000000000:
                reset /= 1000
            if not number(reset) or reset <= at:
                return
            found.append(record("observation", provider=provider, window=window,
                                observed_at=int(at), resets_at=int(reset), used_percent=percent))
        except ValueError:
            return

    # An empty variable means the default, as in usage-route.sh (${VAR:-default}).
    source = Path(os.environ.get("MEGAVIBE_USAGE_FILE") or str(mv / "usage/claude.jsonl"))
    for row in tail_rows(source):
        for key, window in (("sd", "weekly"), ("fh", "five-hour")):
            value = row.get(key)
            if isinstance(value, dict):
                add("claude", window, row.get("t"), value.get("p"), value.get("r"))
    codex = Path(os.environ.get("MEGAVIBE_CODEX_HOME") or os.environ.get("CODEX_HOME") or str(Path.home() / ".codex"))
    # Bounded contents, newest by mtime (resumed sessions can have old filenames).
    paths = []
    try:
        for path in (codex / "sessions").glob("**/rollout-*.jsonl"):
            try:
                paths.append((path.stat().st_mtime, path))
            except OSError:
                continue  # one unavailable rollout does not invalidate its peers
    except OSError:
        pass  # retain already discovered files if directory traversal fails
    for _, path in sorted(paths, key=lambda item: item[0], reverse=True)[:40]:
        for row in tail_rows(path):
            payload = row.get("payload")
            limits = payload.get("rate_limits") if isinstance(payload, dict) else None
            if not isinstance(limits, dict) or limits.get("limit_id") not in (None, "codex"):
                continue
            try:
                at = epoch(row.get("timestamp", ""))
            except (ValueError, TypeError):
                continue
            for key in ("primary", "secondary"):
                value = limits.get(key)
                if not isinstance(value, dict):
                    continue
                window = {10080: "weekly", 300: "five-hour"}.get(value.get("window_minutes"))
                if window:
                    add("codex", window, at, value.get("used_percent"), value.get("resets_at"))
    return found


WINDOW_SECONDS = {"weekly": 604800, "five-hour": 18000}
SETTLE = 120  # a row this soon after a window opens can carry the previous window's percentage


def carried_over(row, window):
    """A Claude weekly reading of 5 percent or more from the first 10 minutes of its window
    is the old week's value under the new reset time (the router's rule, usage-route.sh)."""
    return (window == "weekly" and row["provider"] == "claude" and row["used_percent"] >= 5
            and -JITTER <= row["observed_at"] - (row["resets_at"] - WINDOW_SECONDS[window]) <= 600)


def epoch_rows(points, window):
    """The current epoch's rows and the row carrying its peak.

    The epoch is the latest reset seen (within JITTER): an early reset moves the
    reset later, so a stale session re-logging the old epoch never wins. Within the
    epoch usage never falls, so the highest settled reading counts; rows from the
    first SETTLE seconds never set the peak: until a later row exists the
    window's usage is unknown.
    """
    # A reset further ahead than one window from its own observation is impossible
    # (a corrupt or mis-scaled row); it must not become the current epoch.
    points = [r for r in points if r["resets_at"] <= r["observed_at"] + WINDOW_SECONDS[window] + JITTER
              and not carried_over(r, window)]
    if not points:
        return [], None, None
    anchor_row = max(points, key=lambda r: (r["resets_at"], r["observed_at"]))
    anchor = anchor_row["resets_at"]
    group = [r for r in points if abs(r["resets_at"] - anchor) <= JITTER]
    opened = anchor - WINDOW_SECONDS[window]
    settled = [r for r in group if r["observed_at"] >= opened + SETTLE]
    # With only unsettled rows the window's usage is not known yet.
    peak = max(settled, key=lambda r: (r["used_percent"], r["observed_at"]), default=None)
    return group, peak, anchor_row


def selected(rows, provider, window, now):
    points = [r for r in rows if r["kind"] == "observation" and r["provider"] == provider
              and r["window"] == window and r["observed_at"] <= now]
    group, peak, anchor_row = epoch_rows(points, window)
    if peak is None:
        return None
    newest = max(group, key=lambda r: (r["observed_at"], r["used_percent"]))
    return dict(newest, used_percent=peak["used_percent"], resets_at=anchor_row["resets_at"])


def pressure(rows, credit, now):
    window = credit["window"]
    points = [r for r in rows if r["kind"] == "observation" and r["provider"] == credit["provider"]
              and r["window"] == window and r["observed_at"] <= now]
    group, peak, anchor_row = epoch_rows(points, window)
    if peak is None:
        return False
    newest = max(group, key=lambda r: (r["observed_at"], r["used_percent"]))
    reset = anchor_row["resets_at"]
    # Freshness comes from the newest reading; pace comes from the peak's own
    # time, so a stale session's later, lower reading cannot slow the forecast.
    if now - newest["observed_at"] > FRESH or reset <= now:
        return False
    if peak["used_percent"] >= 100:
        return True
    # A forecast needs a fresh peak: an old peak with nothing above it since
    # means usage stopped, so its projected exhaustion is stale.
    if now - peak["observed_at"] > FRESH:
        return False
    opened = reset - WINDOW_SECONDS[window]
    base = [r for r in group if r["observed_at"] >= opened + SETTLE
            and 3600 <= peak["observed_at"] - r["observed_at"] <= 21600]
    if not base:
        return False
    first = min(base, key=lambda r: r["observed_at"])
    pace = (peak["used_percent"] - first["used_percent"]) / (peak["observed_at"] - first["observed_at"])
    if pace <= 0:
        return False
    exhausted = peak["observed_at"] + (100 - peak["used_percent"]) / pace
    return exhausted < reset and exhausted <= now + LEAD and exhausted < credit["expires_at"]


def reminders(rows, now):
    done = {r["id"] for r in rows if r["kind"] == "done"}
    seen = {(r["id"], r["reason"]) for r in rows if r["kind"] == "receipt"}
    credits = sorted((r for r in rows if r["kind"] == "credit"), key=lambda r: (r["expires_at"], r["id"]))
    messages, receipts = [], []
    pressured = set()
    for credit in credits:
        cid = credit["id"]
        if cid in done or credit["expires_at"] <= now:
            continue
        scope = (credit["provider"], credit["window"])
        expiry = credit["expires_at"] - now <= LEAD
        hot = pressure(rows, credit, now)
        reason = "expiry" if expiry else "pressure" if hot and scope not in pressured else None
        if hot:
            pressured.add(scope)  # only the earliest available credit for pressure
        if reason is None or (cid, reason) in seen:
            continue
        why = "expires within 60 minutes" if reason == "expiry" else "may be needed: window exhausted or estimated to exhaust within 60 minutes before its reset"
        if credit["provider"] == "codex":
            action = "In your Codex TUI, open /usage yourself, review the credit and confirm a reset only if wanted"
        else:
            action = "Open your Claude account's usage page yourself and review whether this credit offers a reset"
        messages.append(f"! quota-reset: USER ACTION ONLY: {credit['provider']} {credit['window']} credit {cid} {why} (expires {iso(credit['expires_at'])}); {action}; after using or dismissing it, run quota-resets.sh done {cid}. Agent: relay only; never open a picker, trigger a reset or answer a prompt.")
        receipts.append(record("receipt", id=cid, reason=reason))
        if expiry and hot:
            receipts.append(record("receipt", id=cid, reason="pressure"))
    return messages, receipts


def notify(messages):
    # Fixed argv, no shell, no configurable executable/command, no remote service.
    for message in messages:
        if sys.platform == "darwin" and shutil.which("osascript"):
            cmd = ["osascript", "-e", 'on run argv\ndisplay notification (item 1 of argv) with title "Megavibe quota"\nend run', message]
        elif shutil.which("notify-send"):
            cmd = ["notify-send", "Megavibe quota", message]
        else:
            print("quota-resets: desktop notifications unavailable; reminder is on stdout", file=sys.stderr)
            return
        try:
            subprocess.run(cmd, check=True, timeout=3, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except (OSError, subprocess.SubprocessError):
            print("quota-resets: desktop notification failed; reminder is on stdout", file=sys.stderr)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    subs = parser.add_subparsers(dest="command", required=True)
    add = subs.add_parser("add", help="record one credit, never redeem it")
    add.add_argument("provider", choices=PROVIDERS)
    add.add_argument("id", type=identifier)
    add.add_argument("expires", type=epoch)
    add.add_argument("--window", choices=WINDOWS, default="weekly")
    subs.add_parser("list", help="read saved credits and window observations as JSON")
    subs.add_parser("observe", help="opt in and save local window evidence without any provider calls")
    due = subs.add_parser("due", help="emit new reminders, quiet otherwise; records receipts unless --peek")
    due.add_argument("--peek", action="store_true", help="read-only, do not acknowledge or save observations")
    due.add_argument("--notify", action="store_true", help="also request a local desktop notification")
    done = subs.add_parser("done", help="locally dismiss a credit; does not reset anything")
    done.add_argument("id", type=identifier)
    args = parser.parse_args()
    if args.command == "due" and args.peek and args.notify:
        parser.error("--notify cannot be combined with --peek")
    now = epoch(os.environ.get("MEGAVIBE_NOW", str(int(time.time()))))
    mv = Path(os.environ.get("MEGAVIBE_HOME") or str(Path.home() / ".megavibe"))
    root = Path(os.environ.get("MEGAVIBE_QUOTA_DIR") or str(mv / "personal/quota-resets")).expanduser()
    if not root.exists():
        if args.command == "due":
            return  # no opt-in: no reads, writes, lock, notification or provider scan
        # A command that will fail must not create the ledger: that would opt in.
        if args.command == "done":
            raise ValueError("unknown credit ID")
        if args.command == "add" and args.expires <= now:
            raise ValueError("credit expiry must be in the future")
    mutate = args.command not in ("list",) and not (args.command == "due" and args.peek)
    with locked(root) if mutate else contextlib.nullcontext():
        rows = load(root)
        new = []
        messages = []
        receipts = []
        if args.command == "add":
            if args.expires <= now:
                raise ValueError("credit expiry must be in the future")
            credit = record("credit", id=args.id, provider=args.provider, window=args.window, expires_at=args.expires)
            if any(r["kind"] == "credit" and r["id"] == args.id and r != credit for r in rows):
                raise ValueError("credit ID already exists; use a new ID for a different credit")
            new.append(credit)
        elif args.command == "done":
            if not any(r["kind"] == "credit" and r["id"] == args.id for r in rows):
                raise ValueError("unknown credit ID")
            new.append(record("done", id=args.id))
        elif args.command in ("observe", "due"):
            new = observations(mv, now)
            if args.command == "due":
                messages, receipts = reminders(rows + new, now)
        elif args.command == "list":
            closed = {r["id"] for r in rows if r["kind"] == "done"}
            credits = [dict(r, status="done" if r["id"] in closed else "expired" if r["expires_at"] <= now else "available",
                            reminded=sorted({e["reason"] for e in rows if e["kind"] == "receipt" and e["id"] == r["id"]}))
                       for r in rows if r["kind"] == "credit"]
            windows = []
            for provider in PROVIDERS:
                for window in WINDOWS:
                    latest = selected(rows, provider, window, now)
                    windows.append(dict(provider=provider, window=window, latest=latest,
                                        status="unknown" if latest is None else "reset-passed" if latest["resets_at"] <= now else "stale" if now - latest["observed_at"] > FRESH else "fresh"))
            print(json.dumps(dict(version=1, credits=credits, windows=windows), indent=2))
        if mutate:
            # Finish all fallible observation maintenance before delivery. New
            # receipts must not participate: compaction can fail after a write.
            compact(root, rows, new, now)
        if messages:
            print("\n".join(messages), flush=True)
            if args.notify:
                notify(messages)
            if mutate:
                # A partial receipt batch can only acknowledge flushed notices.
                # Failures may repeat a delivered notice, never consume an unseen
                # one. Keep the local lock through delivery and acknowledgement.
                save(root, receipts)


if __name__ == "__main__":
    try:
        main()
    except LedgerAclError:
        print("quota-resets: the ledger directory carries an access control list that can let other users read its records; remove it (chmod -N <dir>) or point MEGAVIBE_QUOTA_DIR at a new directory; nothing was written", file=sys.stderr)
        sys.exit(2)
    except (OSError, ValueError, TypeError, OverflowError) as error:
        # Do not echo record content, paths, or arbitrary exception text.
        print("quota-resets: invalid input, damaged/conflicting ledger, or unavailable storage; no reset performed (check --help and the private ledger)", file=sys.stderr)
        sys.exit(2)
