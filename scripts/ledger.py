#!/usr/bin/env python3
"""megavibe ledger: an opt-in system of record, one JSON file per decision, task, question, read or incident.

A ledger is a folder named `ledger` holding `ledger.json` (the level it belongs to) and one `<id>.json` per item.
Ids count up ("17"); sub-items hang below their parent ("17.2").

  megavibe ledger init LEVEL [--title T]      create ./ledger (or the folder given with -L)
  megavibe ledger add --title T [--kind K] [--detail TEXT] [--parent ID] [--state S] [--owner O] [--tag T]...
                      [--choice KEY=TEXT]... [--suggest KEY] [--by WHO]
  megavibe ledger set ID KEY=VALUE... [--by WHO]
  megavibe ledger note ID TEXT [--by WHO]
  megavibe ledger answer ID TEXT --by WHO [--done] [--revise]
  megavibe ledger show ID [--json]
  megavibe ledger list [--all] [--state S] [--owner O] [--tag T] [--json]
  megavibe ledger render                      write OPEN.md, the page of open items
  megavibe ledger where                       print the ledger that applies here (exit 1: none)
  megavibe ledger counts                      print the numbers open, in-work, waiting, deferred (exit 1: not known)

kinds:  decision task question read incident (default: task)
states: open in-work deferred done dropped, and waiting-<word> for a named party; done and dropped are closed
set:    kind state owner title detail tags repos links blocked_on suggestion choices
        (tags, repos: comma separated; links: space separated; choices: JSON [{"key":..,"text":..}])
TEXT given as `-` is read from standard input (also for `set ID detail=-`).

-L DIR (before the command) names the ledger. Otherwise it is $MEGAVIBE_LEDGER when that is an absolute path
(0 switches recognition off), else the nearest valid ledger/ledger.json here or above: eight folders at most, none above
the home folder. A folder in a linked git worktree uses the ledger its counterpart in the main checkout uses.
Below an invalid ledger.json nothing is written.
Nothing is ever deleted: an item that is over becomes done or dropped, a replaced answer is kept in the item, and
every change is logged in it with time and author (--by, else the login name; for `answer`, --by says whose answer
it is and the log says who recorded it). Fields and files this tool does not know are left as they are.
Exit 1 also means that an item file could not be used; it is named on stderr and never overwritten.
"""
import argparse, contextlib, datetime, fcntl, json, os, re, stat, sys, time, unicodedata

KINDS = ("decision", "task", "question", "read", "incident")
CLOSED = ("done", "dropped")
STATE_RE = re.compile(r"open|in-work|deferred|done|dropped|waiting-[a-z][a-z0-9-]*")
ID_RE = re.compile(r"[A-Za-z]?[0-9]{1,6}(\.[0-9]{1,6}){0,8}")
LISTS = {"tags": ",", "repos": ",", "links": None}  # field: separator in `set` (None: white space)
SET_KEYS = ("kind", "state", "owner", "title", "detail", *LISTS, "blocked_on", "suggestion", "choices")
KNOWN = SET_KEYS + ("id", "parent", "answer", "earlier_answers", "created", "updated", "log")

def die(msg, code=2):
    print(f"ledger: {msg}", file=sys.stderr)
    sys.exit(code)

def now():
    return datetime.datetime.now().astimezone().strftime("%Y-%m-%dT%H:%M:%S%z")

def is_control(c):
    return unicodedata.category(c) in ("Cc", "Cs", "Zl", "Zp")

def one_line(name, s, allow_empty=False):
    s = s.strip()
    if not s and not allow_empty:
        die(f"{name} must not be empty")
    if any(map(is_control, s)):
        die(f"{name} is one line without control characters")
    return s

def words(name, s, sep=","):
    return [one_line(name, x) for x in s.split(sep) if x.strip()]

def long_text(name, s, allow_empty=False):
    if s == "-":
        try:
            s = sys.stdin.buffer.read().decode("utf-8-sig")
        except UnicodeError:
            die(f"{name} on standard input is not UTF-8 text")
    if not s.strip() and not allow_empty:
        die(f"{name} must not be empty")
    s = re.sub(r"\A(?:[^\S\n]*\n)+", "", s).rstrip()  # the first line of several keeps its indentation
    return s if "\n" in s else s.strip()

def author(given=None):
    """--by, else the login name. A ledger may be committed and published, so never an e-mail address."""
    if given is None:
        name = (os.environ.get("USER") or os.environ.get("LOGNAME") or "").split("@")[0]
        return "".join(c for c in name if not is_control(c)).strip() or "unknown"
    if re.search(r"\S@\S", given):
        die("--by is a name, not an e-mail address")
    return one_line("--by", given)

def shown(s, keep=""):
    """Item text for a terminal or a page: no escape sequences and no direction overrides, whoever wrote the file."""
    s = re.sub("[\u202a-\u202e\u2066-\u2069]", "\ufffd", str(s))
    return "".join(c if c in keep or not is_control(c) else " " if c in "\n\t\r" else "\ufffd" for c in s)

# The folder

def parse_json(text):
    """Strict: what a rewrite would lose or could not write back (a repeated key, NaN) is an error."""
    def unique(pairs):
        if len(dict(pairs)) < len(pairs):
            raise ValueError("an object holds the same key twice")
        return dict(pairs)
    def refuse(constant):
        raise ValueError(f"{constant} is not JSON")
    try:
        return json.loads(text, object_pairs_hook=unique, parse_constant=refuse)
    except RecursionError:
        raise ValueError("nested too deeply")

def read_json(path, limit=None):
    with open(path, encoding="utf-8-sig") if stat.S_ISREG(os.stat(path).st_mode) else contextlib.nullcontext() as f:
        if f is None or (limit and os.fstat(f.fileno()).st_size >= limit):
            raise ValueError("not a regular file" + (f" under {limit // 1024} KB" if limit else ""))
        return parse_json(f.read())

def read_meta(d):
    """ledger.json of a valid ledger; the ValueError or OSError says why it is not one."""
    m = read_json(os.path.join(d, "ledger.json"), 64 * 1024)
    if not isinstance(m, dict) or not isinstance(m.get("level"), str) or not m["level"].strip():
        raise ValueError("ledger.json names no level")
    return m

def start_folder():
    """The current folder; in a linked git worktree its counterpart in the main checkout, so all worktrees share a ledger."""
    here = cur = os.getcwd()
    while True:
        git = os.path.join(cur, ".git")
        with contextlib.suppress(OSError):
            if os.path.isfile(git):
                with open(git, "rb") as f:
                    m = re.fullmatch(r"gitdir: ((.*)/\.git/worktrees/[^/\n]+)/?\s*", os.fsdecode(f.read(65536)))
                if m and os.path.isdir(os.path.join(cur, m[1])):  # git may record it relative to the worktree
                    there = os.path.normpath(os.path.join(os.path.realpath(os.path.join(cur, m[2])), os.path.relpath(here, cur)))
                    while not os.path.isdir(there):
                        there = os.path.dirname(there)
                    return os.path.realpath(there)
        if cur == os.path.dirname(cur):  # any other .git, a submodule's or a nested repository's, is passed over
            return here
        cur = os.path.dirname(cur)

def nearest_ledger(write):
    """The nearest valid ledger, or None. Reading passes over an invalid nearer one with a warning, writing refuses."""
    cur, home = start_folder(), os.path.expanduser("~")
    for _ in range(8):
        d = os.path.join(cur, "ledger")
        p = os.path.join(d, "ledger.json")
        try:
            read_meta(d)
            return d
        except (ValueError, OSError) as e:
            entry = os.path.lexists(p) or os.path.islink(d) and not os.path.exists(d)  # also a link to nothing
            if entry or not isinstance(e, (FileNotFoundError, NotADirectoryError)):
                if write:
                    die(f"{p} is not usable ({e}); fix it or name a ledger with -L, nothing written", 1)
                print(f"ledger: ignoring {p}: {e}", file=sys.stderr)
        if cur == os.path.dirname(cur) or (os.path.exists(home) and os.path.samefile(cur, home)):
            break
        cur = os.path.dirname(cur)
    return None

def find_ledger(explicit, write=False):
    """The ledger folder that applies, or None. One that is named but unusable is an error, never skipped."""
    env = os.environ.get("MEGAVIBE_LEDGER", "")
    named = explicit if explicit is not None else env if os.path.isabs(env) else None
    if named is None:
        return None if env == "0" else nearest_ledger(write)
    d = os.path.expanduser(named)
    try:
        read_meta(d)  # the path as written: realpath would tidy up one that does not exist
    except (ValueError, OSError) as e:
        die(f"{d} is not a usable ledger: {e}", 1)
    return os.path.realpath(d)

def need_ledger(a, write=True):
    return find_ledger(a.ledger, write) or die("no ledger here or above; `megavibe ledger init LEVEL` creates one, -L DIR names one", 1)

@contextlib.contextmanager
def locked(d, new=False, wait=None):
    """One writer at a time per ledger, across every tool that takes the flock on its .lock file.
    With WAIT (a reader): BlockingIOError after that many seconds, and the file is not created."""
    flags = os.O_RDWR | os.O_CREAT if wait is None else os.O_RDONLY
    fd = os.open(os.path.join(d, ".lock"), flags | os.O_NOFOLLOW, 0o666)
    try:
        end = time.monotonic() + (wait or 0)
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | (0 if wait is None else fcntl.LOCK_NB))
                break
            except BlockingIOError:
                if time.monotonic() > end:
                    raise
                time.sleep(0.02)
        try:
            meta = None if new else read_meta(d)  # it may have changed during the wait
        except (ValueError, OSError) as e:
            die(f"{d}/ledger.json is not usable any more ({e}); nothing written", 1)
        yield meta
    finally:
        os.close(fd)

def publish(path, text):
    """Atomic: a reader sees the old file or the complete new one. The caller holds the lock."""
    if os.path.islink(path):
        die(f"{path} is a symbolic link; not writing through or over it", 1)
    os.umask(umask := os.umask(0))
    mode = stat.S_IMODE(os.stat(path).st_mode) if os.path.exists(path) else 0o666 & ~umask
    import tempfile  # slow to load, and the hooks call the reading commands often
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".tmp-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        os.unlink(tmp)
        raise

def to_json(obj):
    return json.dumps(obj, indent=2, ensure_ascii=False, allow_nan=False)

# Items

def texts(v):
    return isinstance(v, list) and all(isinstance(x, str) for x in v)

def are_choices(v):
    return isinstance(v, list) and all(isinstance(c, dict) and texts([c.get("key"), c.get("text")]) for c in v)

def problem(item, iid):
    """Why this is not a usable item, or None. Checked after every read and before every write."""
    if not isinstance(item, dict):
        return "not a JSON object"
    get, answer = item.get, item.get("answer")
    checks = (
        (get("id") == iid, "its id does not match the file name"),
        (get("kind") in KINDS, "unknown kind"),
        (isinstance(get("state"), str) and STATE_RE.fullmatch(get("state")), "unknown state"),
        (texts([get("title"), get("owner"), get("detail")]) and get("title").strip(), "title, owner or detail is not text"),
        (texts(get("tags")) and texts(get("repos")), "tags or repos is not a list of text"),
        (are_choices(get("choices")), "choices is not a list of key/text pairs"),
        (get("suggestion") is None or texts([get("suggestion")]), "suggestion is not text"),
        (answer is None or isinstance(answer, dict) and texts([answer.get("text"), answer.get("by")]), "answer is not a text with an author"),
        (isinstance(get("log"), list) and isinstance(get("earlier_answers", []), list), "log or earlier_answers is not a list"))
    for ok, why in checks:
        if not ok:
            return why
    try:
        json.dumps(item, ensure_ascii=False, allow_nan=False).encode("utf-8")
    except (ValueError, RecursionError):  # a lone surrogate or an infinite number could not be written back
        return "holds a value that is not valid JSON text"

def item_files(d):
    """[(id, file name)] in id order. `1.JSON` counts too: on many volumes it is the same file as `1.json`."""
    files = [(n[:-5], n) for n in os.listdir(d) if n[-5:].lower() == ".json" and ID_RE.fullmatch(n[:-5])]
    return sorted(files, key=lambda f: (re.sub(r"[0-9.]", "", f[0]), [int(x) for x in re.findall(r"[0-9]+", f[0])], f[1]))

def read_item(d, name):
    if not name.endswith(".json"):
        raise ValueError("an item file ends in .json, in lower case")
    item = read_json(os.path.join(d, name))
    why = problem(item, name[:-5])
    if why:
        raise ValueError(why)
    return item

def load(d, iid):
    if not ID_RE.fullmatch(iid):
        die(f"bad id {iid!r} (use 17, 17.2 or D194)")
    names = [n for i, n in item_files(d) if i == iid]
    if not names:
        die(f"no item {iid} in {d}", 1)
    try:
        return read_item(d, names[-1])  # .json sorts last
    except (ValueError, OSError) as e:
        die(f"UNUSABLE ITEM FILE {names[-1]} in {d}: {e}", 1)

def load_all(d):
    """(usable items, one line per unusable item file). The latter are also printed on stderr."""
    items, broken = [], []
    for _, name in item_files(d):
        try:
            items.append(read_item(d, name))
        except (ValueError, OSError) as e:
            broken.append(f"{name}: {e}")
            print(f"ledger: UNUSABLE ITEM FILE {name} in {d}: {e}", file=sys.stderr)
    return items, broken

def save(d, item, by, what, at=None):
    item["updated"] = at = at or now()
    item["log"].append({"at": at, "by": by, "what": what})
    why = problem(item, item["id"])
    if why:
        die(f"not written: {why}")
    publish(os.path.join(d, item["id"] + ".json"), to_json(item) + "\n")

def check_kind(v):
    return v if v in KINDS else die(f"kind must be one of {', '.join(KINDS)}")

def check_state(v):
    return v if STATE_RE.fullmatch(v) else die("state must be open, in-work, deferred, done, dropped or waiting-<word>")

def check_choices(choices, suggestion):
    keys = [c["key"] for c in choices]
    if len(set(keys)) < len(keys) or not all(re.fullmatch(r"[A-Za-z0-9]{1,8}", k) for k in keys):
        die("a choice key is a short letter or number, used once")
    for c in choices:
        one_line("a choice text", c["text"])
    if suggestion is not None and suggestion not in keys:
        die("the suggestion must name one of the choices")

# Commands

def cmd_init(a):
    d = os.path.expanduser("ledger" if a.ledger is None else a.ledger)
    if not re.fullmatch(r"[a-z][a-z0-9-]{0,30}", a.level):
        die("LEVEL is a short lower-case name, for example the project's")
    title = a.level if a.title is None else one_line("--title", a.title)
    if a.ledger is None:
        nearest_ledger(write=True)  # refuses below an invalid one
        if start_folder() != os.getcwd():
            die(f"this linked worktree uses the ledger of its main checkout: run init in {start_folder()}, or name a folder with -L", 1)
    def refuse_used():
        if any(not n.startswith(".") for n in os.listdir(d)):
            die(f"{d} is already a ledger, or a folder with other files in it", 1)
    if not os.path.isdir(d):
        os.mkdir(d)  # only this one: a path through a missing folder is an error
    d = os.path.realpath(d)
    refuse_used()  # before the lock file is created in someone's folder, and again under the lock
    with locked(d, new=True):
        refuse_used()
        publish(os.path.join(d, "ledger.json"), to_json({"level": a.level, "title": title, "created": now()}) + "\n")
    print(d)
    env = os.environ.get("MEGAVIBE_LEDGER", "")
    if env == "0" or os.path.isabs(env) and os.path.realpath(env) != d:
        print(f"ledger: MEGAVIBE_LEDGER is {env}: commands without -L will not use this ledger", file=sys.stderr)

def cmd_add(a):
    d, by = need_ledger(a), author(a.by)
    if not all("=" in c for c in a.choice):
        die("--choice needs KEY=TEXT")
    choices = [dict(zip(("key", "text"), map(str.strip, c.split("=", 1)))) for c in a.choice]
    check_choices(choices, a.suggest)
    item = {"id": None, "kind": check_kind(a.kind), "title": one_line("--title", a.title), "state": check_state(a.state),
            "owner": one_line("--owner", a.owner, True), "parent": a.parent, "repos": [], "tags": words("--tag", ",".join(a.tag)),
            "detail": long_text("--detail", a.detail, True), "choices": choices, "suggestion": a.suggest, "answer": None,
            "earlier_answers": [], "links": [], "blocked_on": "", "created": None, "updated": None, "log": []}
    with locked(d):
        item["created"] = at = now()
        prefix = load(d, a.parent)["id"] + "." if a.parent is not None else ""
        used = [i[len(prefix):] for i, _ in item_files(d) if i.lower().startswith(prefix.lower())]
        item["id"] = prefix + str(max((int(n) for n in used if n.isdigit()), default=0) + 1)
        if not ID_RE.fullmatch(item["id"]):
            die(f"{item['id']} would be too long or too deep for an id", 1)
        if os.path.lexists(os.path.join(d, item["id"] + ".json")):
            die(f"{item['id']}.json exists in another spelling in {d}; nothing written", 1)
        save(d, item, by, f"state: None -> {a.state!r}; created", at)
    print(item["id"])

def parse_value(k, v):
    if k in ("title", "owner", "blocked_on"):
        return one_line(k, v, k != "title")
    if k in LISTS:
        return words(k, v, LISTS[k])
    if k == "choices":
        with contextlib.suppress(ValueError):
            if are_choices(parse_json(v)):
                return parse_json(v)
        die('choices must be JSON like [{"key": "a", "text": "..."}]')
    if k == "suggestion":
        return v or None
    return check_kind(v) if k == "kind" else check_state(v) if k == "state" else long_text(k, v, True)

def cmd_set(a):
    # Two sessions that set the same field both succeed: the later value stands, the log keeps the earlier one.
    d, by, new = need_ledger(a), author(a.by), {}
    for pair in a.pairs:
        k, sep, v = pair.partition("=")
        k = "suggestion" if k == "suggest" else k
        if not sep or k not in SET_KEYS:
            die(f"cannot set {pair!r} (KEY=VALUE with KEY one of {', '.join(SET_KEYS)})")
        new[k] = parse_value(k, v)
    with locked(d):
        item = load(d, a.id)
        if "choices" in new:  # members of a choice that this tool does not know stay
            old = {c["key"]: c for c in item["choices"]}
            new["choices"] = [{**old.get(c["key"], {}), **c} for c in new["choices"]]
        changes = [f"{k}: {item.get(k)!r} -> {v!r}" for k, v in new.items() if item.get(k) != v]
        item.update(new)
        if "choices" in new or "suggestion" in new:
            check_choices(item["choices"], item.get("suggestion"))
        if changes:
            save(d, item, by, "; ".join(changes))
    print(item["id"], item["state"] if changes else "no change")

def cmd_note(a):
    d, by, text = need_ledger(a), author(a.by), long_text("the note", a.text)
    with locked(d):
        save(d, load(d, a.id), by, "note: " + text)
    print(a.id)

def cmd_answer(a):
    d, by, text = need_ledger(a), author(a.by), long_text("the answer", a.text)
    with locked(d):
        item = load(d, a.id)
        old, state, at = item.get("answer"), item["state"], now()
        new_state = "done" if a.done else "open" if state == "deferred" or state.startswith("waiting-") else state
        same = bool(old) and (old["text"], old["by"]) == (text, by)
        if same and new_state == state:
            return print(a.id, "no change")
        if old and not same and not a.revise:
            die(f"{a.id} already has an answer ({shown(old['text'])[:200]!r} by {shown(old['by'])}); --revise replaces it", 1)
        if state in CLOSED and not a.revise:
            die(f"{a.id} is {state}; reopen it with `set {a.id} state=open`, or use --revise", 1)
        changes = [f"state: {state!r} -> {new_state!r}"] if new_state != state else []
        if same:
            changes.append(f"answer repeated by {by}")
        else:
            if old:
                item.setdefault("earlier_answers", []).append(old)
            item["answer"] = {"text": text, "by": by, "at": at}
            changes.append(f"{'revised answer' if old else 'answer'} by {by}: {text}")
        item["state"] = new_state
        save(d, item, author(), "; ".join(changes), at)
    print(a.id, new_state)

def cmd_show(a):
    d = need_ledger(a, write=False)
    i = load(d, a.id)
    if a.json:
        return print(to_json(i))
    print(f"{i['id']}  {shown(i['title'])}\n{i['kind']}, {i['state']}, owner {shown(i['owner']) or '-'}")
    fields = {k: i.get(k) for k in ("parent", *LISTS, "blocked_on", "created", "updated")}
    fields["sub-items"] = [c for c, _ in item_files(d) if c.rpartition(".")[0] == i["id"]]
    fields["other fields (see --json)"] = [k for k in i if k not in KNOWN]
    for k, v in fields.items():
        if v:
            print(f"{k}: {shown(', '.join(map(str, v)) if isinstance(v, list) else v)}")
    if i["detail"].strip():
        print("\n" + shown(i["detail"], "\n\t"))
    for c in i["choices"]:
        print(f"  {shown(c['key'])}) {shown(c['text'])}{'  (suggested)' if c['key'] == i.get('suggestion') else ''}")
    entries = [("earlier answer: ", e, "text") for e in i.get("earlier_answers", [])] + [("answer: ", i.get("answer"), "text")]
    for label, e, key in entries + [("log: ", e, "what") for e in i["log"]]:
        if e:
            e = e if isinstance(e, dict) else {key: e}
            print(f"{label}{shown(e.get('at', '?'))} {shown(e.get('by', '?'))}: " + shown(e.get(key, ""), "\n\t").replace("\n", "\n    "))

def cmd_list(a):
    if a.state is not None:
        check_state(a.state)
    every, broken = load_all(need_ledger(a, write=False))
    items = [i for i in every if (a.all or a.state or i["state"] not in CLOSED) and a.state in (None, i["state"])
             and a.owner in (None, i["owner"]) and (a.tag is None or a.tag in i["tags"])]
    if a.json:
        print(to_json(items))
    elif not items:
        print(f"no matching items ({len(every)} in the ledger; --all includes closed ones)" if every else
              "no usable items" if broken else "the ledger is empty")
    for i in [] if a.json else items:
        answered = "  (answered)" if i.get("answer") and i["state"] not in CLOSED else ""
        tags = "".join("  #" + shown(t) for t in i["tags"])
        print(f"{i['id']}  {i['kind']}  {i['state']}  {shown(i['owner']) or '-'}  {shown(i['title'])}{tags}{answered}")
    return bool(broken)

def md(s):
    """Item text is data: in the page it stays literal text on one line, whatever it contains."""
    s = re.sub(r"([\\`*_\[\]()<>|#~!@])", r"\\\1", " ".join(shown(s).split())).replace("&", "&amp;")
    s = re.sub(r"(?i)\b(www)\.", r"\1\\.", s).replace("://", ":\\/\\/")  # no automatic links
    return re.sub(r"^([-=+])|^(\d+)(?=\.)", lambda m: "\\" + m[1] if m[1] else m[2] + "\\", s)  # nor a list or a heading

def cmd_render(a):
    d = need_ledger(a)
    with locked(d) as meta:  # held from reading the items to publishing, so an older page never replaces a newer one
        items, broken = load_all(d)
        groups = {"Waiting": [], "Answered, not done yet": [], "Open or in work": [], "Deferred": []}
        for i in items:
            if i["state"] not in CLOSED:
                groups["Answered, not done yet" if i.get("answer") else "Deferred" if i["state"] == "deferred" else
                       "Waiting" if i["state"].startswith("waiting-") else "Open or in work"].append(i)
        out = [f"# Open items: {md(meta.get('title') or meta['level'])}", f"Generated {now()} by `megavibe ledger render`. Do not edit; change the items."]
        for head, group in groups.items():
            out += [f"## {head}"] if group else []
            if head == "Waiting":
                for i in group:
                    out += [f"**{i['id']} · {md(i['title'])}** ({i['state']})", md(i["detail"])]
                    out.append("\n".join(f"- {md(c['key'])}: {md(c['text'])}{' (suggested)' if c['key'] == i.get('suggestion') else ''}" for c in i["choices"]))
            elif group:
                rows = [(i["id"], md(i["title"]), i["kind"], i["state"], md(i["owner"]), md((i.get("answer") or {}).get("text", ""))) for i in group]
                out.append("\n".join("| " + " | ".join(r) + " |" for r in [("#", "Item", "Kind", "State", "Owner", "Answer"), ("---",) * 6, *rows]))
        if broken:
            out += ["## Unusable item files (not shown above)", "\n".join(f"- {md(b)}" for b in broken)]
        path = os.path.join(d, "OPEN.md")
        publish(path, "\n\n".join(filter(None, out if len(out) > 2 else out + ["Nothing open."])) + "\n")
    print(path)
    return bool(broken)

def cmd_where(a):
    d = find_ledger(a.ledger)
    return print(d) if d else 1

def cmd_counts(a):
    d = find_ledger(a.ledger)
    if not d:
        return 1
    try:
        # Under the lock, else an item that moves meanwhile counts twice or not at all. No lock file: no writer yet;
        # if the first one came meanwhile, count again.
        has_lock = lambda: os.path.lexists(os.path.join(d, ".lock"))
        locking = has_lock()
        with locked(d, wait=2) if locking else contextlib.nullcontext():
            items, broken = load_all(d)
        if not locking and has_lock():
            with locked(d, wait=2):
                items, broken = load_all(d)
    except OSError as e:
        print(f"ledger: no count, {d}: {e}", file=sys.stderr)
        return 1
    if broken:
        return 1
    states = ["waiting" if i["state"].startswith("waiting-") else i["state"] for i in items]
    print(*map(states.count, ("open", "in-work", "waiting", "deferred")))

def main():
    p = argparse.ArgumentParser(prog="megavibe ledger", description=__doc__, usage="megavibe ledger [-L DIR] COMMAND ...",
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("-L", dest="ledger", metavar="DIR", help="ledger folder")
    sub = p.add_subparsers(dest="cmd", required=True, metavar="COMMAND")
    options = {"--done": {"action": "store_true"}, "--revise": {"action": "store_true"}, "--json": {"action": "store_true"},
               "--all": {"action": "store_true"}, "pairs": {"nargs": "+", "metavar": "KEY=VALUE"}}
    many = {"action": "append", "default": []}
    for f, args, extra in ((cmd_init, "level --title", {}),
                           (cmd_add, "--title --kind --detail --parent --state --owner --tag --choice --suggest --by",
                            {"--title": {"required": True}, "--kind": {"default": "task"}, "--state": {"default": "open"},
                             "--detail": {"default": ""}, "--owner": {"default": ""}, "--tag": many, "--choice": many}),
                           (cmd_set, "id pairs --by", {}), (cmd_note, "id text --by", {}),
                           (cmd_answer, "id text --by --done --revise", {"--by": {"required": True}}),
                           (cmd_show, "id --json", {}), (cmd_list, "--all --state --owner --tag --json", {}),
                           (cmd_render, "", {}), (cmd_where, "", {}), (cmd_counts, "", {})):
        command = sub.add_parser(f.__name__[4:], allow_abbrev=False)
        command.set_defaults(f=f)
        for arg in args.split():
            command.add_argument(arg, **{**options, **extra}.get(arg, {}))
    a = p.parse_args()
    if a.ledger == "":
        die("-L names no folder", 1)
    for stream in (sys.stdout, sys.stderr):
        stream.reconfigure(encoding="utf-8", errors="backslashreplace")
    try:
        code = int(a.f(a) or 0)
        sys.stdout.flush()
    except BrokenPipeError:  # `list | head`
        os.dup2(os.open(os.devnull, os.O_WRONLY), 1)
        code = 0
    except OSError as e:
        die(f"{e.strerror or e}: {e.filename or ''}".rstrip(": "), 1)
    except KeyboardInterrupt:
        code = 130
    sys.exit(code)

if __name__ == "__main__":
    main()
