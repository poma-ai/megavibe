#!/usr/bin/env python3
"""Watch the user-level model and effort default in Claude Code's user settings.

Typing /model or /effort in a running Claude Code session saves the choice in the
user settings file (top-level `model`, `effortLevel`, or `modelSettings.<model>.effortLevel`)
unless "this session only" is picked, so every later session starts on it. megavibe never
writes these keys, so a difference from the last launch is the user's.

  check   (the launcher, before each launch, fresh or resumed) compare with the last seen values; print one
          line when a key was set or changed, once per change; with MEGAVIBE_DEFAULT_AUTOCLEAR=1
          remove the changed keys instead and say so. Quiet when nothing changed, on the first
          run (it records a baseline), on a removed key, and on any error except a failed auto-clear, which says so and leaves the recorded values as they were.
  show    the current values and the settings that win over them.
  clear [model|effort]   remove them (both by default): a backup copy beside the file, an
          atomic write, refusal when the file is not valid JSON. Other keys stay untouched.

Settings file: MEGAVIBE_USER_SETTINGS, else $CLAUDE_CONFIG_DIR/settings.json, else ~/.claude/settings.json.
State: $MEGAVIBE_HOME/state/user-default.json. MEGAVIBE_DEFAULT_WATCH=0 turns `check` off.
"""
import datetime
import errno
import fcntl
import json
import os
import subprocess
import sys
import tempfile
import time

HOME = os.path.expanduser("~")
# Taken literally, as the launcher's shell and Claude Code take them: no ~ expansion, and no `..` collapsed
# (which would differ from the kernel's walk through a symlink); a relative path is made absolute from here.
# Spelled exactly as the launcher's user_settings_file and user_default_check spell it (plain concatenation,
# $PWD for the current directory), because that spelling is the key of the recorded values.
SETTINGS = os.environ.get("MEGAVIBE_USER_SETTINGS") or (
    (os.environ.get("CLAUDE_CONFIG_DIR") or HOME + "/.claude") + "/settings.json")
if not SETTINGS.startswith("/"):
    _pwd = os.environ.get("PWD", "")
    try:
        _here = _pwd if _pwd.startswith("/") and os.path.samefile(_pwd, ".") else os.getcwd()
    except OSError:
        _here = os.getcwd()
    SETTINGS = _here + "/" + SETTINGS
MV_HOME = os.environ.get("MEGAVIBE_HOME") or os.path.join(HOME, ".megavibe")
STATE_DIR = os.path.join(MV_HOME, "state")
STATE = os.path.join(STATE_DIR, "user-default.json")
LOCK = os.path.join(STATE_DIR, "user-default.lock")
HINT = ('/model and /effort save account-wide unless you pick "this session only" in the picker')


def tilde(p):
    return "~" + p[len(HOME):] if HOME not in ("", "/") and (p == HOME or p.startswith(HOME + "/")) else p


class Invalid(Exception):
    pass


def parse(raw):
    """Strict JSON as Claude Code reads it: NaN and Infinity are refused, a UTF-8 BOM is skipped."""
    def no_constant(c):
        raise ValueError(f"{c} is not JSON")
    text = raw.decode("utf-8-sig")
    return json.loads(text, parse_constant=no_constant) if text.strip() else {}


def blank(raw):
    """Missing, empty, whitespace or a lone BOM: what a file looks like while another program writes it.
    Never a baseline and never written from."""
    return raw is None or not raw.decode("utf-8-sig", "replace").strip()


def read_settings(path=None):
    """(raw bytes or None, parsed dict). None/{} when the file is missing; Invalid when it is not a JSON object."""
    try:
        with open(path or SETTINGS, "rb") as f:
            raw = f.read()
    except FileNotFoundError:
        return None, {}
    except OSError as e:
        raise Invalid(f"{SETTINGS} cannot be read ({e.strerror})")
    try:
        data = parse(raw)
    except (ValueError, UnicodeDecodeError, RecursionError) as e:
        raise Invalid(f"{SETTINGS} is not valid JSON ({safe(str(e))})")
    if not isinstance(data, dict):
        raise Invalid(f"{SETTINGS} is not a JSON object")
    return raw, data


def snapshot(d):
    ms = d.get("modelSettings")
    per = {}
    if isinstance(ms, dict):
        per = {k: v["effortLevel"] for k, v in ms.items() if isinstance(v, dict) and "effortLevel" in v}
    return {"model": d.get("model"), "effortLevel": d.get("effortLevel"), "modelEffort": per}


def safe(t, cap=120):
    """Printable form of text from the settings file or the environment: control characters escaped, long values cut."""
    t = "".join(c if c.isprintable() else c.encode("unicode_escape", "backslashreplace").decode("ascii") for c in t)
    return t if len(t) <= cap else t[:cap] + "..."


def fmt(v):
    return "unset" if v is None else safe(v if isinstance(v, str) else json.dumps(v))


def changes(old, new):
    """[(kind, label, old, new)] for every key that is set now and differs from before. A removal is not listed."""
    out = []
    for k, label in (("model", "model"), ("effortLevel", "effort")):
        if new.get(k) is not None and new.get(k) != old.get(k):
            out.append((k, label, old.get(k), new[k]))
    om, nm = old.get("modelEffort") or {}, new.get("modelEffort") or {}
    for m in sorted(nm):
        if nm[m] is not None and nm[m] != om.get(m):
            out.append(("modelEffort:" + m, f"effort for {m}", om.get(m), nm[m]))
    return out


def locked(fn):
    """Run fn under the state lock; give up quietly after 3 s (a launch must never hang on it)."""
    os.makedirs(STATE_DIR, exist_ok=True)
    fd = os.open(LOCK, os.O_CREAT | os.O_RDWR, 0o600)
    try:
        deadline = time.monotonic() + 3
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except OSError as e:
                if e.errno not in (errno.EAGAIN, errno.EACCES) or time.monotonic() > deadline:
                    return None
                time.sleep(0.05)
        return fn()
    finally:
        os.close(fd)


def load_state():
    try:
        with open(STATE) as f:
            s = json.load(f)
        return s if isinstance(s, dict) else {}
    except (OSError, ValueError):
        return {}


def atomic_write(path, text, mode):
    d = os.path.dirname(path) or "."
    fd, tmp = tempfile.mkstemp(prefix="." + os.path.basename(path) + ".", dir=d)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def save_state(snap):
    s = load_state()
    if (s.get("files") or {}).get(SETTINGS) == snap:
        return
    s.setdefault("files", {})[SETTINGS] = snap
    atomic_write(STATE, json.dumps(s, indent=2, sort_keys=True) + "\n", 0o600)


def strip(d, kinds):
    """Remove the given keys from d in place; kinds: 'model', 'effortLevel', 'modelEffort' or 'modelEffort:<m>'.
    Inside modelSettings only effortLevel goes; the entry and modelSettings itself stay, even when left empty.
    Returns [(kind, label, value)] with kind as in changes()."""
    removed = []
    for k, label in (("model", "model"), ("effortLevel", "effortLevel")):
        if k in kinds and k in d:
            removed.append((k, label, d.pop(k)))
    ms = d.get("modelSettings")
    if isinstance(ms, dict):
        for m, v in ms.items():
            if isinstance(v, dict) and "effortLevel" in v and ("modelEffort" in kinds or "modelEffort:" + m in kinds):
                removed.append(("modelEffort:" + m, f"effort for {m}", v.pop("effortLevel")))
    return removed


def acknowledge(seen, after):
    """The baseline after megavibe removed keys: every key now absent from the file is unset (removals are never
    reported), every other key keeps its last seen value, so a change that has not been reported yet stays
    pending for the next check."""
    new = {"model": seen.get("model") if after.get("model") is not None else None,
           "effortLevel": seen.get("effortLevel") if after.get("effortLevel") is not None else None}
    am, sm = after.get("modelEffort") or {}, seen.get("modelEffort") or {}
    new["modelEffort"] = {m: sm[m] for m in sm if am.get(m) is not None}
    return new


def rewrite(select):
    """Remove select(data) (a set of kinds, decided again on every attempt from the data that will be
    written) from the settings file. Returns (removed, backup path) or raises Invalid.
    Writes through a symlink to its target. Re-reads before replacing and retries when the file
    changed in between (Claude Code may write it at the same moment)."""
    for _ in range(5):
        # Resolved on every attempt, and the file read is the file backed up, compared and replaced:
        # a symlink retargeted meanwhile never sends the write to a file other than the one read.
        real = os.path.realpath(SETTINGS)
        raw, data = read_settings(real)  # Invalid (partial, not JSON, not an object) propagates: no write
        if blank(raw):
            return [], None, None  # missing or empty (possibly mid-write): never written from, never a baseline
        removed = strip(data, select(data))
        if not removed:
            return [], None, data
        text = json.dumps(data, indent=2, ensure_ascii=False)
        try:
            text.encode("utf-8")
        except UnicodeEncodeError:  # a lone surrogate escape: keep it escaped
            text = json.dumps(data, indent=2)
        text += "\n" if raw.endswith(b"\n") else ""
        st = os.stat(real)
        stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        backup = f"{real}.megavibe-backup-{stamp}"
        n = 0
        while os.path.lexists(backup):
            n += 1
            backup = f"{real}.megavibe-backup-{stamp}-{n}"
        bfd = os.open(backup, os.O_WRONLY | os.O_CREAT | os.O_EXCL, st.st_mode & 0o777)
        with os.fdopen(bfd, "wb") as f:
            f.write(raw)
            f.flush()
            os.fsync(f.fileno())
        with open(real, "rb") as f:
            same = f.read() == raw
        if not same or os.path.realpath(SETTINGS) != real:  # changed, or the link now names another file
            os.unlink(backup)
            continue
        atomic_write(real, text, st.st_mode & 0o7777)
        return removed, backup, data
    raise Invalid(f"{SETTINGS} kept changing while being rewritten; nothing changed")


def cmd_check():
    if os.environ.get("MEGAVIBE_DEFAULT_WATCH", "1") == "0":
        return 0
    auto = os.environ.get("MEGAVIBE_DEFAULT_AUTOCLEAR", "0") == "1"

    def run():
        try:
            raw, data = read_settings()
        except Invalid:
            return  # Claude Code reports a broken settings file itself; nothing to compare
        if blank(raw):
            return  # missing or empty: possibly caught mid-write; never the baseline a later write acts on
        now = snapshot(data)
        seen = (load_state().get("files") or {}).get(SETTINGS)
        if seen is None:
            save_state(now)  # first run: the baseline, not a change
            return
        ch = changes(seen, now)
        if ch and auto:
            try:
                removed, backup, written = rewrite(lambda d: {c[0] for c in changes(seen, snapshot(d))})
            except (Invalid, OSError) as e:
                print(f"  megavibe: could not remove the changed default ({e}); remove it with: megavibe default clear")
                return  # baseline kept: the read that failed may be partial, so the next launch decides again
            if removed:
                what = ", ".join(f"{safe(label)} {fmt(v)}" for _, label, v in removed)
                print(f"  megavibe: removed the changed Claude default ({what}) from {safe(tilde(SETTINGS))} "
                      f"(MEGAVIBE_DEFAULT_AUTOCLEAR=1); backup {safe(tilde(backup), 400)}", flush=True)
            if written is not None:  # also after a retry found nothing left to remove
                save_state(acknowledge(seen, snapshot(written)))
            return
        if ch:  # printed before the state is saved: a failed save repeats the line, never loses it
            what = "; ".join(f"{safe(label)} {fmt(new)} (was {fmt(old)})" for _, label, old, new in ch)
            print(f"  megavibe: your Claude default changed in {safe(tilde(SETTINGS))}: {what}. New sessions start from this saved default unless something pins them or megavibe's usage router moves them; "
                  f"{HINT}. Remove it: megavibe default clear", flush=True)
        save_state(now)

    try:
        locked(run)
    except Exception:
        pass  # never block a launch over this
    return 0


def project_root():
    try:
        r = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True, timeout=5)
        if r.returncode == 0 and r.stdout.strip():
            return r.stdout.strip()
    except (OSError, subprocess.SubprocessError):
        pass
    return os.getcwd()


def cmd_show():
    try:
        _, data = read_settings()
    except Invalid as e:
        print(f"megavibe default: {e}", file=sys.stderr)
        return 2
    s = snapshot(data)
    where = safe(SETTINGS, 400) + (f" -> {safe(os.path.realpath(SETTINGS), 400)}" if os.path.islink(SETTINGS) else "")
    print(f"User settings: {where}{'' if os.path.exists(SETTINGS) else ' (missing)'}")
    print(f"  model:       {fmt(s['model'])}")
    print(f"  effortLevel: {fmt(s['effortLevel'])}")
    for m in sorted(s["modelEffort"]):
        print(f"  effort for {safe(m)}: {fmt(s['modelEffort'][m])}  (modelSettings)")
    print("These are where a new session starts. megavibe's usage router may move them on a launch in the")
    print("over/under band; an environment variable or a project setting below is a pin it leaves alone.")
    pins = []
    for v in ("ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_MODEL", "CLAUDE_CODE_EFFORT_LEVEL"):
        if os.environ.get(v):
            pins.append(f"{v}={safe(os.environ[v])} (environment)")
    env = data.get("env") if isinstance(data.get("env"), dict) else {}
    for v in ("ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_MODEL", "CLAUDE_CODE_EFFORT_LEVEL"):
        if env.get(v):
            pins.append(f"{v}={fmt(env[v])} (env block of the user settings)")
    root, seen = project_root(), set()
    for d in (root, os.getcwd()):  # the root's settings apply to a launch; this directory's only with --no-normalize
        for name in ("settings.json", "settings.local.json"):
            p = os.path.join(d, ".claude", name)
            rp = os.path.realpath(p)
            if rp in seen or not os.path.isfile(p) or os.path.exists(SETTINGS) and os.path.samefile(p, SETTINGS):
                continue
            seen.add(rp)
            try:
                with open(p, "rb") as f:
                    pd = parse(f.read())
            except (OSError, ValueError, UnicodeDecodeError, RecursionError):
                continue
            if not isinstance(pd, dict):
                continue
            pe = pd.get("env") if isinstance(pd.get("env"), dict) else {}
            for k, val in (("model", pd.get("model")), ("effortLevel", pd.get("effortLevel")),
                           ("ANTHROPIC_MODEL", pe.get("ANTHROPIC_MODEL")),
                           ("ANTHROPIC_DEFAULT_MODEL", pe.get("ANTHROPIC_DEFAULT_MODEL")),
                           ("CLAUDE_CODE_EFFORT_LEVEL", pe.get("CLAUDE_CODE_EFFORT_LEVEL"))):
                if val:
                    note = "" if os.path.realpath(d) == os.path.realpath(root) else "; a launch from the repository root ignores it unless --no-normalize"
                    pins.append(f"{k}={fmt(val)} ({safe(p, 400)}{note})")
    print("Set elsewhere (wins over the user file):" + (" none" if not pins else ""))
    for p in pins:
        print(f"  {p}")
    print(f"{HINT}.")
    print("Remove: megavibe default clear [model|effort]")
    return 0


def cmd_clear(args):
    what = args[0] if args else "all"
    kinds = {"all": {"model", "effortLevel", "modelEffort"}, "model": {"model"},
             "effort": {"effortLevel", "modelEffort"}}.get(what)
    if kinds is None or len(args) > 1:
        print("usage: megavibe default clear [model|effort]", file=sys.stderr)
        return 2
    result = {}

    def run():
        try:
            result["r"] = rewrite(lambda d: kinds)
        except Invalid as e:
            result["err"] = str(e)
            return
        try:
            seen = (load_state().get("files") or {}).get(SETTINGS)
            if seen is None:
                raw_after, after = read_settings()
                if not blank(raw_after):
                    save_state(snapshot(after))  # no baseline yet: this is it
            elif result["r"][0]:
                save_state(acknowledge(seen, snapshot(result["r"][2])))
        except (Invalid, OSError):
            pass  # the file is already changed; the next launch's check records it

    try:
        if locked(run) is None and not result:
            print("megavibe default: another megavibe is updating this right now; try again", file=sys.stderr)
            return 1
    except OSError as e:
        print(f"megavibe default: {e}; nothing changed", file=sys.stderr)
        return 1
    if "err" in result:
        print(f"megavibe default: {result['err']}; nothing changed", file=sys.stderr)
        return 2
    removed, backup, _ = result["r"]
    if not removed:
        print(f"Nothing to clear in {safe(SETTINGS, 400)}.")
        return 0
    print(f"Removed from {safe(SETTINGS, 400)}: " + ", ".join(f"{safe(label)} {fmt(v)}" for _, label, v in removed))
    print(f"Backup: {safe(backup, 400)}")
    return 0


def main(argv):
    cmd = argv[0] if argv else "show"
    if cmd == "check":
        return cmd_check()
    if cmd in ("show", "list"):
        return cmd_show()
    if cmd == "clear":
        return cmd_clear(argv[1:])
    print("usage: megavibe default [show | clear [model|effort]]", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
