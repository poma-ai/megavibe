#!/usr/bin/env python3
"""Megavibe: a growth log for the boot volume, so "the disk fills up again" has an answer.

  disk-growth.py record [--force]   one free-space sample (the mid-session hook calls this, rate limited)
  disk-growth.py scan               measure every watched directory once, now (foreground, minutes at most)
  disk-growth.py report [hours]     what moved in the window (default 24): free space, biggest drops,
                                    the largest watched directories and how each grew between scans
  disk-growth.py paths              the directories being watched

Design (2026-12-15): the hook only ever records free space, one statvfs, no process and no deadline to meet.
The expensive part, `du` over caches that can hold millions of files, is a separate command that nobody waits
on by accident: run `scan` when the disk is low (and again later: growth needs two scans). An earlier design
ran one `du` per hook call, round-robin, and drew a blocker in every review round: the caller reads the hook's
output only after it exits (a du delays the warning), a du in its own session survives a supervisor kill, a
user override had to beat an internal skip, and a 4 s budget had to cover a reap. Taking du out of the hook
removes that whole class instead of patching it.

Research notes: on the measured machine megavibe's own files were 0.25 GB of 192 GB used. The growers were
tools megavibe drives or sits beside: Codex session logs and state databases, Claude transcripts, the Go build
and module caches, npm, Playwright browsers and a Docker VM disk image (sparse, 64 GB maximum, 12.9 GB
allocated; it only shrinks when trimmed). Nothing in a snapshot explained a 30 GB swing after a restart, which
is why this records over time instead of guessing. `du -sk -x` counts allocated blocks, so sparse images are
measured by what they hold on disk, not their apparent size.

Limits: free-space samples exist only while a megavibe session is active (or when run by hand); directories
not on the list are invisible; a timed-out `du` is logged as a gap, never as zero; a `du` with unreadable
subdirectories is a lower bound: growth uses complete readings when there are two, otherwise (stock macOS
~/Library/Caches is never complete) the readable part, labelled. Read-only apart from its
own log. Never deletes anything.

Directories that do not exist or cannot be read on this machine are skipped, so the default list can be wide.
Not listed on purpose: another app's sandbox container (OrbStack's and Docker Desktop's data live under
~/Library/Group Containers and ~/Library/Containers; macOS answers "Operation not permitted" or shows a privacy
prompt from an unattended job). Add those through MEGAVIBE_DISK_GROWTH_PATHS if the terminal has access.

VM and container disk images are the one grower where freeing space may not free space: the image file shrinks
when the runtime hands the freed blocks back, which some do on their own and others only on request. `scan` and `report` say so for a watched directory that is
one, and print the user's own hint for it from ~/.megavibe/personal/disk-reclaim.hints (one `PATH<TAB>TEXT` per
line, ~ allowed, a hint applies to that path and everything below it). The text is only ever printed: this tool
never runs a reclaim, because that acts on another app's running VM and the commands differ per runtime.
MEGAVIBE_DISK_GROWTH_EXTRA_PATHS (colon-separated) adds directories to the list without replacing it.

Env: MEGAVIBE_DISK_GROWTH_DIR (default ~/.megavibe/disk-growth), MEGAVIBE_DISK_GROWTH_MINS (5, 0 = off, the
hook's own check interval is a floor), MEGAVIBE_DISK_PATH (volume whose free space is read, default $HOME, the
same as disk-watch.sh), MEGAVIBE_DISK_GROWTH_PATHS (colon-separated list replacing the default one),
MEGAVIBE_DISK_GROWTH_EXTRA_PATHS (added to whichever list is in effect), MEGAVIBE_DISK_RECLAIM_HINTS_FILE,
MEGAVIBE_DISK_GROWTH_DU_SECS (20 per directory), MEGAVIBE_DISK_GROWTH_SCAN_SECS (100: the scan runs out its
last directory within that budget, plus at most a second to reap a stuck du).
"""
import fcntl
import json
import math
import os
import shutil
import subprocess
import sys
import tempfile
import time
from datetime import datetime

HOME = os.path.expanduser("~")
LOGDIR = os.environ.get("MEGAVIBE_DISK_GROWTH_DIR") or os.path.join(HOME, ".megavibe", "disk-growth")
LOG = os.path.join(LOGDIR, "log.jsonl")
MAX_BYTES = 1_000_000  # about 10000 rows at roughly 100 bytes; trimmed to the newest 4000 lines


def _int(name, default):
    v = os.environ.get(name, "")
    # isascii: str.isdigit() accepts characters like "²" that int() rejects
    return int(v) if v.isascii() and v.isdigit() and len(v) < 7 else default


MINS = _int("MEGAVIBE_DISK_GROWTH_MINS", 5)
DU_SECS = max(1, _int("MEGAVIBE_DISK_GROWTH_DU_SECS", 20))
SCAN_SECS = max(1, _int("MEGAVIBE_DISK_GROWTH_SCAN_SECS", 100))  # below a typical 2 minute tool timeout: a killed call loses the printed table


def _abs(p):
    """Absolute without normalising: os.path.abspath collapses `..` lexically, which differs from what the
    filesystem does when a symlink is part of the path."""
    return p if os.path.isabs(p) else os.path.join(os.getcwd(), p)


def short(p):
    """~ for the home directory at the START of a path only (a plain replace of /Users/alice also hits /Users/alicia)."""
    return "~" + p[len(HOME):] if HOME != "/" and (p == HOME or p.startswith(HOME + os.sep)) else p


def default_paths():
    """Likely growers on a developer machine; only entries that exist and are readable survive."""
    j = os.path.join
    gp = os.environ.get("GOPATH", "").split(os.pathsep)[0]
    gopath = _abs(gp) if gp else j(HOME, "go")
    envp = lambda n: _abs(os.environ[n]) if os.environ.get(n) else ""
    cands = [
        # build, package and language caches
        envp("GOCACHE"), j(HOME, "Library/Caches/go-build"), j(HOME, ".cache/go-build"),
        envp("GOMODCACHE"), j(gopath, "pkg/mod"),
        j(HOME, ".npm"), j(HOME, ".pnpm-store"), j(HOME, "Library/pnpm"), j(HOME, ".local/share/pnpm"),
        j(HOME, ".yarn"), j(HOME, ".bun"), j(HOME, ".cargo"), j(HOME, ".rustup"), j(HOME, ".gradle"), j(HOME, ".m2"),
        j(HOME, ".nvm"), j(HOME, ".pyenv"), j(HOME, ".conda"), j(HOME, ".local/share/uv"),
        j(HOME, ".cache"), j(HOME, "Library/Caches"),
        # local models
        j(HOME, ".ollama"), j(HOME, ".lmstudio"),
        # Xcode, simulators, Android
        j(HOME, "Library/Developer"), j(HOME, "Library/Android"), j(HOME, ".android"),
        # IDE and editor state, caches and extensions (JetBrains caches live under Library/Caches)
        j(HOME, "Library/Application Support/JetBrains"), j(HOME, "Library/Application Support/Code"),
        j(HOME, "Library/Application Support/Cursor"), j(HOME, "Library/Application Support/Zed"),
        j(HOME, ".vscode"), j(HOME, ".cursor"),
        # agent tool state and logs
        j(HOME, ".codex"), j(HOME, ".claude/projects"), j(HOME, ".megavibe"), j(HOME, "Library/Logs"),
        # container and VM disk images: they grow with builds and do not shrink by themselves.
        # OrbStack/Docker Desktop data is in another app's container and is deliberately absent (see the docstring).
        j(HOME, ".orbstack"), j(HOME, ".docker"), j(HOME, ".colima"), j(HOME, ".lima"), j(HOME, ".minikube"),
        j(HOME, ".local/share/containers"), j(HOME, "Parallels"), j(HOME, "Virtual Machines.localized"),
        "/private/var/vm", "/private/tmp", "/tmp",
    ]
    seen, out = set(), []
    for p in cands:
        if p and os.path.isdir(p) and os.access(p, os.R_OK | os.X_OK):
            r = os.path.realpath(p)
            if r not in seen:
                seen.add(r)
                out.append(p)
    return out


def _listed(env):
    """Paths from a colon-separated variable: ~ expanded, absolute (a relative path scanned from two working
    directories would be two unrelated trees under one name), deduplicated."""
    out = []
    for p in env.split(":"):
        a = _abs(os.path.expanduser(p)) if p else ""
        if a and a not in out:
            out.append(a)
    return out


def watched():
    env = os.environ.get("MEGAVIBE_DISK_GROWTH_PATHS")
    base = _listed(env) if env is not None else default_paths()
    # extras are the user's own list: kept as given even when missing (a missing one shows as a gap, which says so)
    real = {os.path.realpath(p) for p in base}
    for p in _listed(os.environ.get("MEGAVIBE_DISK_GROWTH_EXTRA_PATHS", "")):
        if os.path.realpath(p) not in real:
            base.append(p)
            real.add(os.path.realpath(p))
    return base


# Directories that hold VM or container disk images (OrbStack, Docker, Colima, Lima, minikube, Podman, Parallels, VMware).
VM_DIRS = (".orbstack", ".docker", ".colima", ".lima", ".minikube", ".local/share/containers", "Parallels", "Virtual Machines.localized")
HINTS_FILE = os.environ.get("MEGAVIBE_DISK_RECLAIM_HINTS_FILE") or os.path.join(HOME, ".megavibe", "personal", "disk-reclaim.hints")


def _hints():
    """[(path prefix, text)] from the user's hints file; a missing or unreadable file is no hints."""
    out = []
    try:
        with open(HINTS_FILE, encoding="utf-8-sig", errors="replace") as f:  # utf-8-sig: an editor-added BOM is not part of the first path
            for line in f:
                if line.startswith("#") or "\t" not in line:
                    continue
                pre, text = line.rstrip("\n").split("\t", 1)
                text = "".join(c for c in text.replace("\t", " ") if c.isprintable())[:300].strip()  # printed as plain text, never run
                if pre.strip() and text and "\x00" not in pre:
                    try:
                        out.append((_abs(os.path.expanduser(pre.strip())).rstrip(os.sep) or os.sep, text))
                    except ValueError:
                        continue  # one malformed line costs that line, not the report
    except OSError:
        pass
    return out


def _under(p, pre):
    """p is pre or inside it; `/` contains every absolute path (pre + os.sep would be `//`)."""
    return pre == os.sep or p == pre or p.startswith(pre + os.sep)


def reclaim_lines(paths):
    """What to say about VM disk images among these watched paths: the general rule once, then the user's own hints."""
    paths = [p.rstrip(os.sep) or os.sep for p in paths if isinstance(p, str)]  # a trailing slash must not hide a match
    lines = []
    vm = [p for p in paths if any(p == os.path.join(HOME, n) or p.endswith(os.sep + n) for n in VM_DIRS)]
    if vm:
        lines.append(f"VM or container disk images ({', '.join(short(p) for p in vm)}) may not shrink when the guest frees space: some runtimes hand freed blocks back on their own, "
                     "others only on request. If the file stays large after you free space inside the guest, use the runtime's own reclaim. "
                     "This tool never runs one.")
    for pre, text in _hints():
        hit = next((p for p in paths if _under(p, pre)), None)
        if hit:
            lines.append(f"  hint for {short(hit)}: {text}")
    return lines


def du_kb(path, limit=None):
    """(allocated kB, partial) of a directory; kB is None when du fails or exceeds the deadline (a gap, never a zero)."""
    # -H: a watched path that is itself a symlink (dotfile-managed ~/.cache, a cache moved to an external
    # drive) must be followed, or macOS du reports the link (0 kB), a wrong reading rather than a gap.
    # `--` so a path starting with a dash is a path. Output goes to a file, not a pipe: a grandchild holding a
    # pipe open would stall the wait past the kill.
    # `du -H` on a dangling symlink (a cache on a disconnected drive) exits 0 and prints 0: that would be a complete zero
    # and, once the drive is back, invented growth. A watched path that does not resolve to a readable directory is a gap.
    if not (os.path.isdir(path) and os.access(path, os.R_OK | os.X_OK)):
        return None, False
    try:
        with tempfile.TemporaryFile() as out:
            p = subprocess.Popen(["du", "-skxH", "--", path], stdout=out, stderr=subprocess.DEVNULL)
            try:
                p.wait(timeout=limit if limit is not None else DU_SECS)
            except subprocess.TimeoutExpired:
                p.kill()
                try:
                    p.wait(timeout=1)  # a du stuck in uninterruptible I/O (hung mount) cannot be reaped: give up on it
                except subprocess.TimeoutExpired:
                    pass
                return None, False
            out.seek(0)
            first = out.read(64).split(b"\t", 1)[0].strip()
        # du exits non-zero for unreadable subdirectories but still prints a total: a lower bound, flagged as partial
        return (int(first), p.returncode != 0) if first.isdigit() else (None, False)
    except OSError:
        return None, False


def _num(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v)


def read_log():
    rows = []
    try:
        with open(LOG, encoding="utf-8", errors="replace") as f:  # a stray non-UTF-8 byte costs one line, not every later sample
            for line in f:
                try:
                    r = json.loads(line)
                    # bool is an int subclass and json accepts NaN/Infinity: neither may become a timestamp or a size
                    if (isinstance(r, dict) and _num(r.get("t")) and isinstance(r.get("free_kb"), int)
                            and not isinstance(r.get("free_kb"), bool)):
                        rows.append(r)
                except ValueError:
                    continue  # a torn or foreign line is skipped, not fatal
    except OSError:
        pass
    return rows


def _lock():
    """The log's lock, or None while another sample or scan holds it. The caller keeps the returned file open."""
    os.makedirs(LOGDIR, mode=0o700, exist_ok=True)
    lock = open(os.path.join(LOGDIR, ".lock"), "a")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        lock.close()
        return None
    return lock


def _vol():
    """The path whose volume is measured (what disk-watch.sh measures). Stored in every row: a trend or a rate limit
    must never mix two volumes, which a changed MEGAVIBE_DISK_PATH would otherwise do."""
    return _abs(os.environ.get("MEGAVIBE_DISK_PATH") or HOME)


def _usage():
    """(free kB, total kB) of the measured volume from ONE statvfs, or None. The total is the volume identity stored
    in every row: the same path can be re-pointed (a mount, a symlink) at another volume, and the total changes then.
    st_dev would too, but device numbers are not stable across reboots, which would cut the history exactly where a
    restart swing is to be explained. Known limit: two different volumes of identical size mounted alternately at
    one path are not told apart, and a filesystem whose total moves with other datasets (ZFS) splits its own trend."""
    try:
        u = shutil.disk_usage(_vol())
        return u.free // 1024, u.total // 1024
    except OSError:
        return None


def _append(row):
    with open(LOG, "a", encoding="utf-8") as f:
        f.write(json.dumps(row) + "\n")
    try:
        if os.path.getsize(LOG) > MAX_BYTES:
            keep = read_log()[-4000:]
            tmp = LOG + ".tmp"
            with open(tmp, "w", encoding="utf-8") as f:
                f.writelines(json.dumps(r) + "\n" for r in keep)
            os.replace(tmp, LOG)
    except OSError:
        pass


def record(force):
    try:
        return _record(force)
    except OSError:
        return 0  # unwritable or dangling log directory: stay silent, the caller is a hook


def _record(force):
    if MINS == 0 and not force:
        return 0
    lock = _lock()
    if lock is None:
        return 0  # another sample or a scan is running
    now = int(time.time())
    # the hook stamps at its start and the row's t is taken later, so two fires 5 minutes apart can be 299 s apart in the log
    usage = _usage()
    if usage is None:
        return 0  # no free-space reading, no sample
    free_kb, tot = usage
    vol = _vol()
    last = next((r["t"] for r in reversed(read_log()) if not r.get("path") and r.get("vol") == vol and r.get("tot") == tot), None)
    if last is not None and not force and 0 <= now - last < MINS * 60 - min(60, MINS * 12):  # a future-dated row (clock jump) must not stop sampling
        return 0
    _append({"t": now, "free_kb": free_kb, "vol": vol, "tot": tot})
    return 0


def size(kb):
    return f"{kb / 1048576:.1f} GB" if kb >= 1048576 else f"{kb / 1024:.1f} MB"


def scan():
    nolog = None  # why the log could not be written; the sizes are printed regardless
    lock = None
    try:
        lock = _lock()
        if lock is None:
            print("disk growth: another sample or scan is running, try again in a minute", file=sys.stderr)
            return 1
    except OSError as e:
        nolog = e
    paths = watched()
    if not paths:
        print("disk growth: none of the watched directories exist on this machine")
        return 0
    start = time.monotonic()
    deadline = start + SCAN_SECS
    u0 = _usage()
    done, skipped, vol, tot, saved = [], [], _vol(), (u0[1] if u0 else None), 0
    for p in paths:
        remaining = deadline - time.monotonic()
        if remaining < 0.5:
            skipped.append(p)
            continue
        kb, partial = du_kb(p, min(DU_SECS, remaining))
        done.append((kb, p, partial))
        u = _usage()
        free_kb = u[0] if u else None
        if nolog is None:
            if free_kb is None:
                nolog = "no free-space reading for MEGAVIBE_DISK_PATH"
            else:
                row = {"t": int(time.time()), "free_kb": free_kb, "vol": vol, "tot": tot, "path": p, "kb": kb}
                if partial:
                    row["partial"] = True
                try:
                    _append(row)  # row by row: an interrupted scan keeps what it measured
                    saved += 1
                except OSError as e:
                    nolog = e
    print(f"disk growth scan: {len(done)} of {len(paths)} directories in {time.monotonic() - start:.0f} s (sizes are allocated blocks)")
    for kb, p, partial in sorted(done, key=lambda d: (d[0] is None, -(d[0] or 0))):
        head = "no reading" if kb is None else size(kb)
        tag = "  [gap, not zero]" if kb is None else ("  [lower bound: unreadable parts]" if partial else "")
        print(f"  {head:>10}  {short(p)}{tag}")
    if skipped:
        print(f"not started before the {SCAN_SECS} s scan limit: " + ", ".join(short(q) for q in skipped))
    for line in reclaim_lines([p for _, p, _ in done]):
        print(line)
    if nolog is not None:
        print(f"disk growth: the log could not be written ({nolog}); {saved} of {len(done)} measurements were recorded", file=sys.stderr)
        return 1
    print("nested entries overlap (a cache inside ~/Library/Caches counts in both); run it again later and `disk-watch.sh growth report` shows what grew between scans")
    return 0


def gb(kb):
    """Signed size with its unit: GB from 1 GB up, MB below (a 3 MB change must not read as +0.0)."""
    if abs(kb) >= 1048576:
        return f"{kb / 1048576:+.1f} GB"
    return f"{kb / 1024:+.1f} MB"


def ts(t):
    return datetime.fromtimestamp(t).strftime("%m-%d %H:%M")


def report(hours):
    rows = read_log()
    if not rows:
        print("disk growth: no samples yet (free space is sampled during active sessions; `disk-growth.py scan` measures the directories now)")
        return 0
    cut = time.time() - hours * 3600
    win = [r for r in rows if r["t"] >= cut]
    if not win:
        print(f"disk growth: no samples in the last {hours:g} h; newest is from {ts(rows[-1]['t'])}")
        return 0
    # The trend volume is that of the newest free-space row (a scan of another MEGAVIBE_DISK_PATH must not hide it); a trend
    # over two volumes would show drops that never happened. Directory rows carry the free space of a scan, which is not a trend point.
    fr = [r for r in win if not r.get("path")]
    last = fr[-1] if fr else win[-1]
    same = [r for r in win if r.get("vol") == last.get("vol") and r.get("tot") == last.get("tot")]
    other = len(fr) - len([r for r in same if not r.get("path")])
    free = [r for r in same if not r.get("path")]
    n = len(free)
    print(f"disk growth: {n} free-space sample{'s' if n != 1 else ''}" + (f" {ts(free[0]['t'])} -> {ts(free[-1]['t'])}" if n >= 2 else "")
          + (f" ({other} sample(s) of another volume left out)" if other else ""))
    if n >= 2:
        f0, f1 = free[0]["free_kb"], free[-1]["free_kb"]
        print(f"free: {f0 / 1048576:.1f} GB -> {f1 / 1048576:.1f} GB ({gb(f1 - f0)}), low {min(r['free_kb'] for r in free) / 1048576:.1f} GB, high {max(r['free_kb'] for r in free) / 1048576:.1f} GB")
        steps = sorted(((b["free_kb"] - a["free_kb"], a["t"], b["t"]) for a, b in zip(free, free[1:])), key=lambda s: s[0])
        drops = [s for s in steps if s[0] < -262144][:3]
        if drops:
            print("biggest drops between samples (free space, includes everything on the volume):")
            for d, t0, t1 in drops:
                print(f"  {gb(d):>9}  {ts(t0)} -> {ts(t1)}")
    by, latest = {}, {}
    for i, r in enumerate(win):
        if isinstance(r.get("path"), str) and r["path"]:
            kb = r.get("kb") if isinstance(r.get("kb"), int) and not isinstance(r.get("kb"), bool) else None
            latest[r["path"]] = (i, kb)  # the newest reading of any kind, a gap included; the row index orders rows of one second
            if kb is not None:
                by.setdefault(r["path"], []).append((r["t"], kb, bool(r.get("partial")), i))
    if not by:
        print("no directory has been measured in this window: run `disk-watch.sh growth scan` (and again later to see growth)")
    else:
        top = sorted(((v[-1][1], p, v[-1][2]) for p, v in by.items()), reverse=True)[:8]
        print("largest watched directories at their last measurement:")
        for kb, p, partial in top:
            print(f"  {size(kb):>9}  {short(p)}" + ("  [lower bound: unreadable parts]" if partial else ""))
    for line in reclaim_lines(list(latest)):  # every watched path with any reading, a gap included
        print(line)
    # A partial du (unreadable subtrees) is a lower bound. Complete readings are compared when there are two. A directory
    # that is never complete (stock macOS: ~/Library/Caches has protected subfolders, so every scan is partial) is
    # compared on its readable part, labelled: the unreadable set is the same on every scan, and a change in permissions
    # between two scans would show up as growth. One complete plus some partial readings are not comparable.
    grow, incomparable, once = [], [], []
    for p, v in by.items():
        full = [x for x in v if not x[2]]
        part = [x for x in v if x[2]]
        if len(full) >= 2:
            grow.append((full[-1][1] - full[0][1], p, full[0], full[-1], len(part), "complete"))
        elif len(part) >= 2 and not full:
            grow.append((part[-1][1] - part[0][1], p, part[0], part[-1], 0, "readable"))
        elif len(v) >= 2:
            incomparable.append(p)
        else:
            once.append(p)
    grow.sort(reverse=True)
    if grow:
        print("growth between the first and last scan in the window:")
        for d, p, a, b, skipped, basis in grow:
            what = f"{size(b[1]):>9} at the last complete scan" if basis == "complete" else f"{size(b[1]):>9} readable part"
            lb = f"  [{skipped} partial reading(s) left out: unreadable parts]" if skipped else ""
            if basis == "readable":
                lb = "  [readable part only: unreadable parts excluded, a permission change would show as growth]"
            nw = "  [a newer reading is incomplete or a gap, see above]" if latest[p][0] > b[3] else ""
            print(f"  {gb(d):>9}  {what}  {short(p)}  ({ts(a[0])} -> {ts(b[0])}){lb}{nw}")
    if incomparable:
        print("growth not computed (one complete and some partial readings are not comparable): " + ", ".join(short(q) for q in sorted(incomparable)))
    if once:
        print(f"measured once so far, so no growth yet: {len(once)} directories (run `scan` again later)")
    gaps = sorted(p for p, (_, kb) in latest.items() if kb is None)  # only where the newest reading is a gap
    if gaps:
        print("timed out or unreadable (gap, not zero): " + ", ".join(short(p) for p in gaps))
    print("covers only the watched directories and scans that were run; a drop with no matching directory is unattributed (an unlisted place, or no scan around it): see `disk-watch.sh top`.")
    return 0


def main(argv):
    cmd = argv[1] if len(argv) > 1 else ""
    if cmd == "record":
        return record("--force" in argv[2:])
    if cmd == "scan":
        return scan()
    if cmd == "report":
        h = argv[2] if len(argv) > 2 else "24"
        try:
            hours = float(h)
            if not 0 < hours < 100000:
                raise ValueError
        except ValueError:
            print("usage: disk-growth.py report [hours]", file=sys.stderr)
            return 2
        return report(hours)
    if cmd == "paths":
        print("\n".join(watched()))
        return 0
    print("usage: disk-growth.py record [--force] | scan | report [hours] | paths", file=sys.stderr)
    return 2


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv))
    except BrokenPipeError:
        sys.exit(0)
