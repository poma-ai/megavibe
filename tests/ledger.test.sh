#!/bin/bash
# /bin/bash tests/ledger.test.sh
# scripts/ledger.py and its `megavibe ledger` dispatch. PYTHON=/usr/bin/python3 picks another interpreter.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktemp -d "${TMPDIR:-/tmp}/megavibe-ledger.XXXXXX")
trap 'chmod -R u+w "$T" 2>/dev/null; rm -rf "$T"' EXIT
REPO="$REPO" T="$T" "${PYTHON:-python3}" - <<'PY'
import fcntl, json, os, shutil, subprocess, sys, threading, time, unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

REPO, T = Path(os.environ["REPO"]), Path(os.environ["T"]).resolve()
TOOL = REPO / "scripts/ledger.py"


class Ledger(unittest.TestCase):
    def setUp(self):
        self.home = T / self._testMethodName
        self.project = self.home / "work/project"
        self.project.mkdir(parents=True)
        self.d = self.project / "ledger"
        self.env = {"PATH": os.environ["PATH"], "HOME": str(self.home), "USER": "tester"}

    def run_tool(self, *args, code=0, cwd=None, stdin=None, **env):
        p = subprocess.run([sys.executable, "-I", str(TOOL), *map(str, args)], cwd=str(cwd or self.project),
                           env={**self.env, **env}, input=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.out, self.err = p.stdout.decode("utf-8"), p.stderr.decode("utf-8")
        self.assertEqual(p.returncode, code, (args, self.out[:500], self.err[:2000]))
        self.assertNotIn("Traceback", self.err)
        return self.out

    def init(self):
        self.run_tool("init", "core")

    def add(self, title="Item", *args, **kw):
        return self.run_tool("add", "--title", title, *args, **kw).strip()

    def read(self, iid):
        return json.loads((self.d / f"{iid}.json").read_text(encoding="utf-8"))

    def put(self, iid, **fields):
        item = dict(id=iid, kind="task", title="Item " + iid, state="open", owner="", detail="", choices=[], suggestion=None,
                    answer=None, earlier_answers=[], links=[], tags=[], repos=[], parent=None, created="x", updated="x",
                    blocked_on="", log=[])
        item.update(fields)
        (self.d / f"{iid}.json").write_text(json.dumps(item), encoding="utf-8")
        return item

    def files(self):
        return {p.name: p.read_bytes() for p in self.d.iterdir() if p.is_file() and p.name != ".lock"}

    def test_init(self):
        self.assertEqual(self.run_tool("init", "core", "--title", "The core"), f"{self.d}\n")
        meta = json.loads((self.d / "ledger.json").read_text())
        self.assertEqual((meta["level"], meta["title"]), ("core", "The core"))
        before = self.files()
        self.run_tool("init", "other", code=1)
        self.assertIn("already a ledger", self.err)
        self.assertEqual(self.files(), before)
        self.run_tool("init", "Bad Name", code=2)

    def test_add_and_show(self):
        self.init()
        self.assertEqual(self.add("First"), "1")
        self.assertEqual(self.add("Pick one", "--kind", "decision", "--state", "waiting-lead", "--owner", "lead", "--detail", "-",
                                  "--tag", "db", "--tag", "x,y", "--choice", "a=Post=gres", "--choice", "b=SQLite", "--suggest", "b",
                                  "--parent", "1", stdin="two\nlines\n".encode()), "1.1")
        item = self.read("1.1")
        self.assertEqual((item["kind"], item["state"], item["owner"], item["detail"], item["tags"], item["suggestion"], item["parent"]),
                         ("decision", "waiting-lead", "lead", "two\nlines", ["db", "x", "y"], "b", "1"))
        self.assertEqual(item["choices"][0], {"key": "a", "text": "Post=gres"})
        self.assertEqual(self.read("1")["kind"], "task")
        self.assertEqual([(e["by"], e["what"]) for e in item["log"]], [("tester", "state: None -> 'waiting-lead'; created")])
        self.assertEqual(json.loads(self.run_tool("show", "1.1", "--json")), item)
        for text in ("Pick one", "two\nlines", "b) SQLite  (suggested)", "parent: 1"):
            self.assertIn(text, self.run_tool("show", "1.1"))
        self.assertIn("sub-items: 1.1", self.run_tool("show", "1"))
        self.assertEqual(self.add("Second"), "2")
        self.assertEqual(self.add("Child", "--parent", "1"), "1.2")
        before = self.files()
        for bad in (["--title", " "], ["--title", "a\nb"], ["--title", "a\x1b[31m"], ["--title", "a\u2028b"],
                    ["--title", "x", "--kind", "wish"], ["--title", "x", "--choice", "a"], ["--title", "x", "--choice", "a="],
                    ["--title", "x", "--choice", "a=1", "--choice", "a=2"], ["--title", "x", "--choice", "a=1", "--suggest", "b"],
                    ["--title", "x", "--by", "someone@example.com"], ["--title", "x", "--owner", "a\tb"]):
            self.run_tool("add", *bad, code=2)
        self.run_tool("add", "--title", "x", "--parent", "9", code=1)
        self.assertEqual(self.files(), before)

    def test_numbers_continue_after_existing_files(self):
        self.init()
        self.put("7")
        self.put("D194")
        self.put("7.3")
        (self.d / "12.json").write_text("{broken")
        self.assertEqual(self.add(), "13")
        self.assertEqual(self.add("c", "--parent", "7"), "7.4")
        self.assertEqual(self.add("c", "--parent", "D194"), "D194.1")
        self.put("999999")
        self.run_tool("add", "--title", "x", code=1)
        self.assertIn("for an id", self.err)

    def test_states(self):
        self.init()
        self.add()
        for state in ("open", "in-work", "deferred", "waiting-lead", "waiting-team-2", "dropped", "done"):
            self.assertEqual(self.run_tool("set", "1", "state=" + state), f"1 {state}\n" if state != "open" else "1 no change\n")
        for state in ("waiting", "waiting-", "waiting-Lead", "waiting-2", "Open", "closed", "", "open\n"):
            self.run_tool("set", "1", "state=" + state, code=2)
            self.run_tool("add", "--title", "x", "--state", state, code=2)
        self.run_tool("list", "--state", "opne", code=2)
        self.assertEqual(self.read("1")["state"], "done")

    def test_set(self):
        self.init()
        self.add("Old")
        self.run_tool("set", "1", "title=New = better", "owner=me", "tags=a, b", "repos=r1", "links=https://x.test/a,b https://x.test/c",
                      'choices=[{"key":"a","text":"Yes"}]', "suggest=a", "blocked_on=2", "detail=-", "kind=question", "--by", "bot", stdin=b"long\n\ttext")
        item = self.read("1")
        self.assertEqual([item[k] for k in ("title", "owner", "tags", "repos", "links", "suggestion", "blocked_on", "detail", "kind")],
                         ["New = better", "me", ["a", "b"], ["r1"], ["https://x.test/a,b", "https://x.test/c"], "a", "2", "long\n\ttext", "question"])
        self.assertEqual(item["log"][-1]["by"], "bot")
        self.assertIn("title: 'Old' -> 'New = better'", item["log"][-1]["what"])
        before = self.files()
        self.run_tool("set", "1", "owner=me")
        for bad in ("id=2", "log=x", "answer=x", "parent=2", "nonsense", "title=", "kind=wish", "suggestion=z", "choices=[]", "choices=[1]", "choices={"):
            self.run_tool("set", "1", bad, code=2)
        self.assertEqual(self.files(), before)
        self.run_tool("set", "1", "owner=", "suggestion=", "tags=")
        self.assertEqual([self.read("1")[k] for k in ("owner", "suggestion", "tags")], ["", None, []])

    def test_note(self):
        self.init()
        self.add()
        self.run_tool("note", "1", "one")
        self.run_tool("note", "1", "-", "--by", "bot", stdin="zw\u00f6lf\nlines".encode())
        self.assertEqual([(e["by"], e["what"]) for e in self.read("1")["log"][1:]], [("tester", "note: one"), ("bot", "note: zw\u00f6lf\nlines")])
        self.run_tool("note", "1", " ", code=2)
        self.run_tool("note", "1", "-", code=2, stdin=b"\xff\xfe")
        self.run_tool("note", "5", "x", code=1)

    def test_answer(self):
        self.init()
        self.add("Q", "--state", "waiting-lead")
        self.run_tool("answer", "1", "a", code=2)
        self.assertEqual(self.run_tool("answer", "1", "a", "--by", "lead"), "1 open\n")
        item = self.read("1")
        self.assertEqual((item["answer"]["text"], item["answer"]["by"], item["answer"]["at"]), ("a", "lead", item["updated"]))
        self.assertEqual((item["log"][-1]["by"], item["log"][-1]["what"]), ("tester", "state: 'waiting-lead' -> 'open'; answer by lead: a"))
        self.assertIn("(answered)", self.run_tool("list"))
        self.assertEqual(self.run_tool("answer", "1", "a", "--by", "lead"), "1 no change\n")
        self.run_tool("answer", "1", "b", "--by", "lead", code=1)
        self.assertIn("--revise", self.err)
        self.assertEqual(self.read("1"), item)
        self.assertEqual(self.run_tool("answer", "1", "b", "--by", "boss", "--revise", "--done"), "1 done\n")
        new = self.read("1")
        self.assertEqual((new["answer"]["text"], new["earlier_answers"], new["log"][:-1]), ("b", [item["answer"]], item["log"]))
        self.assertIn("revised answer by boss: b", new["log"][-1]["what"])
        self.assertIn("earlier answer: ", self.run_tool("show", "1"))
        self.add("closed", "--state", "dropped")
        self.run_tool("answer", "2", "x", "--by", "lead", code=1)
        self.assertIn("reopen", self.err)
        self.add("two steps")
        self.run_tool("answer", "3", "x", "--by", "lead")
        self.assertEqual(self.run_tool("answer", "3", "x", "--by", "lead", "--done"), "3 done\n")
        self.assertEqual(self.read("3")["earlier_answers"], [])
        self.run_tool("set", "3", "state=waiting-lead")
        self.assertEqual(self.run_tool("answer", "3", "x", "--by", "lead"), "3 open\n")
        self.assertEqual(self.read("3")["log"][-1]["what"], "state: 'waiting-lead' -> 'open'; answer repeated by lead")

    def test_list(self):
        self.init()
        self.assertEqual(self.run_tool("list"), "the ledger is empty\n")
        self.assertEqual(json.loads(self.run_tool("list", "--json")), [])
        self.add("Alpha", "--owner", "me", "--tag", "x")
        self.add("Beta", "--state", "done")
        for _ in range(8):
            self.add()
        self.assertEqual([i["id"] for i in json.loads(self.run_tool("list", "--json", "--all"))], [str(n) for n in range(1, 11)])
        self.assertNotIn("Beta", self.run_tool("list"))
        self.assertEqual(self.run_tool("list", "--state", "done"), "2  task  done  -  Beta\n")
        self.assertEqual(self.run_tool("list", "--tag", "x", "--owner", "me"), "1  task  open  me  Alpha  #x\n")
        self.assertIn("no matching items (10 in the ledger", self.run_tool("list", "--owner", "nobody"))

    def test_render(self):
        self.run_tool("init", "core", "--title", "The core")
        self.run_tool("render")
        self.assertIn("Nothing open.", (self.d / "OPEN.md").read_text())
        self.add("Ask | <b>", "--state", "waiting-lead", "--detail", "# head\n- x", "--choice", "a=Yes", "--suggest", "a")
        self.add("Working", "--state", "in-work")
        self.add("Later", "--state", "deferred")
        self.add("Closed one", "--state", "done")
        self.add("Settled")
        self.run_tool("answer", "5", "use [this](http://x.test)", "--by", "lead")
        self.assertEqual(self.run_tool("render"), f"{self.d / 'OPEN.md'}\n")
        page = (self.d / "OPEN.md").read_text(encoding="utf-8")
        for text in ("# Open items: The core\n", "## Waiting", "**1 \u00b7 Ask \\| \\<b\\>** (waiting-lead)", "\\# head - x", "- a: Yes (suggested)", "## Answered, not done yet",
                     "| 2 | Working | task | in-work |  |  |", "## Deferred", "use \\[this\\]\\(http:\\/\\/x.test\\)"):
            self.assertIn(text, page)
        self.assertNotIn("Closed one", page)

    def test_where_and_detection(self):
        self.assertEqual(self.run_tool("where", code=1), "")
        self.run_tool("list", code=1)
        self.assertIn("no ledger", self.err)
        self.init()
        deep = self.project / "a/b/c/d/e/f/g"
        (deep / "h").mkdir(parents=True)
        self.assertEqual(self.run_tool("where", cwd=deep), f"{self.d}\n")
        self.run_tool("where", cwd=deep / "h", code=1)       # nine folders, only eight are looked at
        self.run_tool("where", code=1, MEGAVIBE_LEDGER="0")
        self.assertEqual(self.run_tool("-L", self.d, "where", MEGAVIBE_LEDGER="0"), f"{self.d}\n")
        self.assertEqual(self.run_tool("where", MEGAVIBE_LEDGER="ledger/none"), f"{self.d}\n")
        other = self.home / "elsewhere"
        self.run_tool("-L", other, "init", "other")
        self.assertEqual(self.run_tool("where", MEGAVIBE_LEDGER=str(other)), f"{other}\n")
        self.run_tool("where", MEGAVIBE_LEDGER=str(self.home / "none"), code=1)
        self.assertIn("not a usable ledger", self.err)
        near = self.project / "a/ledger"
        near.mkdir()
        for text in ("{", "[]", '{"level": ""}', '{"level": 1}', json.dumps({"level": "x", "pad": "y" * 70000})):
            (near / "ledger.json").write_text(text)
            self.assertEqual(self.run_tool("where", cwd=deep), f"{self.d}\n")
            self.assertIn("ignoring", self.err)
        # The home folder is the last one looked at.
        above = T / "ledger"
        self.run_tool("-L", above, "init", "above")
        self.addCleanup(shutil.rmtree, str(above))
        empty = self.home / "empty"
        empty.mkdir()
        self.run_tool("where", cwd=empty, code=1)

    def test_linked_worktrees_share_the_main_ledger(self):
        def git(*args, cwd):
            subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.com", *args], cwd=str(cwd), check=True, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, env={**self.env, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"})
        main, linked = self.project, self.home / "elsewhere/linked"
        self.init()
        git("init", "-q", cwd=main)
        git("add", "ledger/ledger.json", cwd=main)
        git("commit", "-qm", "x", cwd=main)
        git("worktree", "add", "-q", str(linked), cwd=main)
        self.assertTrue((linked / "ledger/ledger.json").is_file())
        (linked / "sub").mkdir()
        self.assertEqual(self.run_tool("where", cwd=linked / "sub"), f"{self.d}\n")
        self.assertEqual(self.add("From the worktree", cwd=linked), "1")
        self.assertEqual(self.read("1")["title"], "From the worktree")
        own = f"{linked / 'ledger'}\n"
        self.assertEqual(self.run_tool("-L", "ledger", "where", cwd=linked), own)
        self.assertEqual(self.run_tool("where", cwd=linked, MEGAVIBE_LEDGER=str(linked / "ledger")), own)
        # The same relative folder in the main checkout counts, past submodules and nested repositories.
        (main / "area/deep").mkdir(parents=True)
        (linked / "area/deep/only-here").mkdir(parents=True)
        self.run_tool("-L", main / "area/ledger", "init", "area")
        area = f"{main / 'area/ledger'}\n"
        for sub in ("area", "area/deep", "area/deep/only-here"):
            self.assertEqual(self.run_tool("where", cwd=linked / sub), area)
        (linked / "area/.git").write_text(f"gitdir: {main}/.git/worktrees/linked/modules/area\n")
        (linked / "area/deep/.git").mkdir()
        self.assertEqual(self.run_tool("where", cwd=linked / "area/deep/only-here"), area)
        self.assertEqual(self.run_tool("where", cwd=linked), f"{self.d}\n")
        self.run_tool("init", "again", cwd=linked / "area/deep", code=1)
        self.assertIn(str(main / "area/deep"), self.err)
        # A folder here, a link there: the search goes on from where the link leads.
        (main / "real/sub").mkdir(parents=True)
        (main / "alias").symlink_to("real/sub")
        (linked / "alias").mkdir()
        self.run_tool("-L", main / "real/ledger", "init", "real")
        for folder in (main, linked):
            self.assertEqual(self.run_tool("where", cwd=folder / "alias"), f"{main / 'real/ledger'}\n")
        self.assertEqual(self.add("Through the link", cwd=linked / "alias"), "1")
        self.assertTrue((main / "real/ledger/1.json").is_file())
        self.run_tool("init", "again", cwd=linked / "sub", code=1)
        self.assertIn(str(main), self.err)
        self.assertEqual(os.listdir(linked / "sub"), [])
        # The relative form, then everything that is not a linked worktree of an existing checkout.
        (linked / ".git").write_text(f"gitdir: {os.path.relpath(main / '.git/worktrees/linked', linked)}\n")
        self.assertEqual(self.run_tool("where", cwd=linked), f"{self.d}\n")
        (main / ".git/modules/sub").mkdir(parents=True)
        (self.home / "bare.git/worktrees/w").mkdir(parents=True)
        for text in (f"gitdir: {main}/.git/modules/sub", f"gitdir: {main}/.git/worktrees/gone", f"gitdir: {self.home}/bare.git/worktrees/w", "junk", ""):
            (linked / ".git").write_text(text)
            self.assertEqual(self.run_tool("where", cwd=linked), own)
        (linked / ".git").write_bytes(b"gitdir: /\xff\x00/.git/worktrees/x")
        self.assertEqual(self.run_tool("where", cwd=linked), own)

    def test_writes_refuse_below_an_invalid_nearer_ledger(self):
        self.init()
        self.add()
        before = self.files()
        for n, text in enumerate(("{", '{"level": "x", "n": NaN}', '{"level": "x", "level": "y"}', None, "folder")):
            near = self.project / f"sub{n}/ledger"
            (near.parent / "below").mkdir(parents=True)
            if text == "folder":
                near.symlink_to("nowhere")
            else:
                near.mkdir()
                (near / "ledger.json").symlink_to("nowhere") if text is None else (near / "ledger.json").write_text(text)
            self.run_tool("init", "x", cwd=near.parent / "below", code=1)
            self.assertIn(str(near / "ledger.json"), self.err)
            self.assertEqual(os.listdir(near.parent / "below"), [])
            self.run_tool("-L", "ledger", "init", "x", cwd=near.parent / "below")
            for args in (("add", "--title", "x"), ("note", "1", "x"), ("set", "1", "state=done"), ("answer", "1", "x", "--by", "b"), ("render",)):
                self.run_tool(*args, cwd=near.parent, code=1)
                self.assertIn(str(near / "ledger.json"), self.err)
            for args in (("where",), ("list",), ("show", "1")):
                self.run_tool(*args, cwd=near.parent)
                self.assertIn("ignoring", self.err)
        self.assertEqual(self.files(), before)

    def test_explicit_paths_must_exist_as_written(self):
        self.init()
        self.add()
        (self.project / "plain").write_text("")
        (self.project / "loop").symlink_to("loop")
        before = self.files()
        for through in ("plain", "missing", "loop"):
            for args, env in ((("-L", f"{through}/../ledger"), {}), ((), {"MEGAVIBE_LEDGER": f"{self.project}/{through}/../ledger"})):
                self.run_tool(*args, "note", "1", "x", code=1, **env)
                self.assertEqual(self.run_tool(*args, "where", code=1, **env), "")
            self.run_tool("-L", f"{through}/../unintended", "init", "x", code=1)
        self.run_tool("-L", "missing/ledger", "init", "x", code=1)
        for command in (("where",), ("note", "1", "x"), ("init", "x")):  # as from an empty variable, inside a ledger
            self.run_tool("-L", "", *command, cwd=self.d, code=1)
        self.assertEqual(sorted(os.listdir(self.project)), ["ledger", "loop", "plain"])
        self.assertEqual(self.files(), before)

    def test_ledger_is_checked_again_under_the_lock(self):
        import fcntl
        self.init()
        with open(self.d / ".lock", "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            p = subprocess.Popen([sys.executable, "-I", str(TOOL), "add", "--title", "late"], cwd=str(self.project), env=self.env,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            with self.assertRaises(subprocess.TimeoutExpired):
                p.wait(2)
            (self.d / "ledger.json").write_text("{")
        out, err = p.communicate()
        self.assertEqual((p.returncode, out), (1, b""))
        self.assertIn(b"ledger.json", err)
        self.assertEqual(list(self.files()), ["ledger.json"])

    def test_where_and_counts_for_hooks(self):
        self.run_tool("counts", code=1)
        self.init()
        self.assertEqual(self.run_tool("counts"), "0 0 0 0\n")
        for n, state in enumerate(["open"] * 4 + ["in-work"] * 3 + ["waiting-a", "waiting-b", "deferred", "done", "dropped"], 1):
            self.put(str(n), state=state)
        self.assertEqual(self.run_tool("counts"), "4 3 2 1\n")
        self.assertEqual(self.run_tool("-L", self.d, "counts", cwd=self.home), "4 3 2 1\n")
        (self.d / "99.json").write_text("{")
        self.assertEqual(self.run_tool("counts", code=1), "")
        self.assertIn("99.json", self.err)
        self.assertEqual((self.run_tool("where"), self.err), (f"{self.d}\n", ""))    # does not look at items

    def test_counts_take_the_writers_lock(self):
        """An open item that moves is counted once, never twice or not at all."""
        self.init()
        for n in range(1, 301):
            self.put(str(n), state="done")
        self.put("1", state="open")
        with open(self.d / ".lock", "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            start = time.monotonic()
            self.assertEqual(self.run_tool("counts", code=1), "")   # a writer that does not finish
            self.assertLess(time.monotonic() - start, 20)
        os.chmod(self.d / ".lock", 0o444)
        self.assertEqual(self.run_tool("counts"), "1 0 0 0\n")
        os.chmod(self.d / ".lock", 0o644)
        (self.d / ".lock").rename(self.d / "../no-lock")           # a fresh clone: counting leaves no file behind
        self.assertEqual(self.run_tool("counts"), "1 0 0 0\n")
        self.assertFalse((self.d / ".lock").exists())
        # The first writer of a fresh clone appears while it counts: it counts again, under the lock.
        code = """if 1:
            import importlib.util, os, sys
            spec = importlib.util.spec_from_file_location("ledger", sys.argv[1])
            tool = importlib.util.module_from_spec(spec); spec.loader.exec_module(tool)
            real, calls = tool.load_all, []
            def load_all(d):
                calls.append(os.path.exists(d + "/.lock"))
                if len(calls) > 1: return real(d)
                open(d + "/.lock", "a").close()
                return [], []
            tool.load_all = load_all
            sys.argv = ["ledger", "counts"]
            try: tool.main()
            finally: print(calls)"""
        done = subprocess.run([sys.executable, "-c", code, str(TOOL)], cwd=str(self.project), env=self.env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True)
        self.assertEqual(done.stdout, "1 0 0 0\n[False, True]\n", done.stderr)
        stop = threading.Event()

        def move():
            now, then = "1", "300"
            while not stop.is_set():
                with open(self.d / ".lock", "a") as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX)
                    for iid, state in ((now, "done"), (then, "open")):
                        text = json.dumps({**self.read(iid), "state": state})
                        (self.d / ".tmp-move").write_text(text, encoding="utf-8")
                        os.replace(self.d / ".tmp-move", self.d / f"{iid}.json")
                now, then = then, now
                time.sleep(0.05)     # an ordinary writer pauses; the counter tries every 0.02 s
        writer = threading.Thread(target=move)
        writer.start()
        try:
            seen = {self.run_tool("counts") for _ in range(25)}
        finally:
            stop.set()
            writer.join()
        self.assertEqual(seen, {"1 0 0 0\n"})

    def test_paths_are_resolved_like_the_file_system_does(self):
        self.init()
        other = self.home / "other/ledger"
        other.parent.mkdir()
        self.run_tool("-L", other, "init", "other")
        (self.home / "other/sub").mkdir()
        (self.project / "alias").symlink_to(self.home / "other/sub")
        self.assertEqual(self.run_tool("-L", "alias/../ledger", "where"), f"{other}\n")
        self.assertEqual(self.run_tool("where", MEGAVIBE_LEDGER=f"{self.project}/alias/../ledger"), f"{other}\n")
        self.assertEqual(self.run_tool("where", cwd=self.project / "alias", PWD=str(self.project / "alias")), f"{other}\n")
        # The home folder in another spelling still ends the walk.
        above = T / "ledger"
        self.run_tool("-L", above, "init", "above")
        self.addCleanup(shutil.move, str(above), str(self.home / "moved"))
        alias = T / self.home.name.upper()
        if not alias.exists():
            alias.symlink_to(self.home)
        (self.home / "none").mkdir()
        self.run_tool("where", cwd=self.home / "none", HOME=str(alias), code=1)

    def test_add_never_overwrites_another_spelling(self):
        self.init()
        (self.d / "1.JSON").write_text("{broken")
        self.assertEqual([self.add("First"), self.add("Second")], ["2", "3"])
        self.assertIn("First", self.run_tool("list", code=1))
        self.assertIn("UNUSABLE ITEM FILE 1.JSON", self.err)
        self.run_tool("note", "1", "x", code=1)
        self.assertIn("UNUSABLE ITEM FILE 1.JSON", self.err)
        self.assertEqual((self.d / "1.JSON").read_text(), "{broken")
        self.put("D7")
        self.put("d7.1")
        self.assertEqual(self.add("c", "--parent", "D7"), "D7.2")

    def test_choices_keep_unknown_members(self):
        self.init()
        self.put("1", choices=[{"key": "a", "cost": 2, "text": "A"}, {"key": "b", "text": "B"}])
        self.run_tool("set", "1", 'choices=[{"key":"c","text":"C"},{"key":"a","text":"New"}]')
        self.assertEqual(self.read("1")["choices"], [{"key": "c", "text": "C"}, {"key": "a", "cost": 2, "text": "New"}])

    def test_init_warnings_and_early_refusal(self):
        self.run_tool("init", "core", MEGAVIBE_LEDGER=str(self.home / "other"))
        self.assertIn("MEGAVIBE_LEDGER", self.err)
        self.run_tool("-L", self.home / "two", "init", "core", MEGAVIBE_LEDGER=str(self.home / "two"))
        self.assertEqual(self.err, "")
        source = self.home / "source"
        source.mkdir()
        (source / "main.py").write_text("x")
        self.run_tool("-L", source, "init", "core", code=1)
        self.assertEqual(os.listdir(source), ["main.py"])

    def test_byte_order_mark_and_indentation(self):
        self.init()
        self.put("1")
        for name in ("ledger.json", "1.json"):
            (self.d / name).write_bytes(b"\xef\xbb\xbf" + (self.d / name).read_bytes())
        self.run_tool("note", "1", "-", stdin=b"\xef\xbb\xbf\r\n \n    indented\n  less\n\n")
        self.assertEqual(self.read("1")["log"][-1]["what"], "note:     indented\n  less")
        self.run_tool("note", "1", "  one line ")
        self.assertEqual(self.read("1")["log"][-1]["what"], "note: one line")

    def test_one_timestamp_per_change(self):
        self.init()
        code = ("import importlib.util, itertools, sys\nspec = importlib.util.spec_from_file_location('tool', sys.argv.pop(1))\n"
                "m = importlib.util.module_from_spec(spec)\nspec.loader.exec_module(m)\nm.now = lambda c=itertools.count(): f't{next(c)}'\nm.main()")
        for args in (("add", "--title", "x"), ("answer", "1", "yes", "--by", "b")):
            subprocess.run([sys.executable, "-B", "-c", code, str(TOOL), *args], cwd=str(self.project), env=self.env, check=True, stdout=subprocess.DEVNULL)
            item = self.read("1")
            self.assertEqual(item["updated"], item["log"][-1]["at"])
            self.assertEqual(item["updated"], item["answer"]["at"] if item["answer"] else item["created"])

    def test_parallel_adds(self):
        self.init()
        with ThreadPoolExecutor(20) as pool:
            ids = list(pool.map(lambda n: subprocess.run([sys.executable, "-I", str(TOOL), "add", "--title", f"T{n}"], cwd=str(self.project),
                                                         env=self.env, stdout=subprocess.PIPE, check=True).stdout.decode().strip(), range(20)))
        self.assertEqual(sorted(map(int, ids)), list(range(1, 21)))
        self.assertEqual({self.read(i)["title"] for i in ids}, {f"T{n}" for n in range(20)})
        self.assertEqual([p for p in os.listdir(self.d) if p.startswith(".tmp-")], [])

    def test_parallel_notes(self):
        self.init()
        self.add()
        with ThreadPoolExecutor(20) as pool:
            list(pool.map(lambda n: subprocess.run([sys.executable, "-I", str(TOOL), "note", "1", f"n{n}"], cwd=str(self.project),
                                                   env=self.env, stdout=subprocess.PIPE, check=True), range(20)))
        self.assertEqual(sorted(e["what"] for e in self.read("1")["log"][1:]), sorted(f"note: n{n}" for n in range(20)))

    def test_waits_for_the_lock_of_another_tool(self):
        import fcntl
        self.init()
        self.add()
        with open(self.d / ".lock", "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            p = subprocess.Popen([sys.executable, "-I", str(TOOL), "note", "1", "late"], cwd=str(self.project), env=self.env, stdout=subprocess.PIPE)
            with self.assertRaises(subprocess.TimeoutExpired):
                p.wait(1)
            self.assertEqual(len(self.read("1")["log"]), 1)
        p.communicate()
        self.assertEqual((p.returncode, len(self.read("1")["log"])), (0, 2))

    def test_unknown_fields_and_files_survive(self):
        self.init()
        extra = {"queue": {"rank": 12345678901234567890, "f": 1.5, "n": None, "deep": [{"\u00fc": "\U0001f600"}]}, "alias": "zz", "flag": True}
        old = self.put("3", **extra, log=[{"at": "x", "by": "y", "what": "z", "more": [1]}],
                       answer={"text": "t", "by": "b", "at": "x", "recorded_by": "r"}, choices=[{"key": "a", "text": "A", "cost": 2}])
        (self.d / ".other-history.json").write_text("[1]")
        (self.d / "notes.json").write_text("not an item")
        self.run_tool("note", "3", "hello")
        self.run_tool("set", "3", "state=in-work", "title=T")
        self.run_tool("answer", "3", "new", "--by", "b", "--revise")
        new = self.read("3")
        for k in (*extra, "choices", "created", "links"):
            self.assertEqual(new[k], old[k])
        self.assertEqual(new["log"][0], old["log"][0])
        self.assertEqual(new["earlier_answers"], [old["answer"]])
        self.assertEqual(list(new), list(old))
        self.assertIn("other fields (see --json): queue, alias, flag", self.run_tool("show", "3"))
        self.run_tool("render")
        self.run_tool("list")
        self.assertEqual(((self.d / ".other-history.json").read_text(), (self.d / "notes.json").read_text()), ("[1]", "not an item"))

    def test_broken_items_are_reported_and_kept(self):
        self.init()
        self.add("Good")
        (self.d / "2.json").write_text("{oops")
        (self.d / "3.json").write_text('{"id": "3"}')
        self.put("4", id="5")
        self.put("6", state="waiting")
        self.put("7", title="\ud800")
        (self.d / "8.json").mkdir()
        os.mkfifo(self.d / "9.json")
        self.put("10", weight=0)
        (self.d / "10.json").write_text((self.d / "10.json").read_text().replace('"weight": 0', '"weight": 1e999'))
        (self.d / "11.json").write_text("[" * 200000)
        (self.d / "12.json").write_bytes(b"\xff")
        for n, extra in ((13, '"answer": {"text": "yes", "by": "a"}, '), (14, '"x": NaN, '), (15, '"x": [-Infinity], '), (16, '"x": {"a": 1, "a": 2}, ')):
            self.put(str(n))
            (self.d / f"{n}.json").write_text("{" + extra + (self.d / f"{n}.json").read_text()[1:])
        before = self.files()
        broken = [str(n) for n in range(2, 17) if n != 5]
        self.assertIn("Good", self.run_tool("list", code=1))
        for iid in broken:
            self.assertIn(f"UNUSABLE ITEM FILE {iid}.json", self.err)
        self.assertEqual(len(json.loads(self.run_tool("list", "--json", code=1))), 1)
        for iid in broken:
            self.run_tool("note", iid, "x", code=1)
            self.run_tool("set", iid, "state=done", code=1)
            self.run_tool("answer", iid, "x", "--by", "b", code=1)
            self.run_tool("show", iid, code=1)
        self.assertEqual(self.files(), before)
        self.run_tool("render", code=1)
        self.assertIn("## Unusable item files", (self.d / "OPEN.md").read_text())

    def test_symlinks_are_not_written(self):
        self.init()
        self.add()
        target = self.home / "target.json"
        os.replace(self.d / "1.json", target)
        (self.d / "1.json").symlink_to(target)
        before = target.read_bytes()
        self.assertIn("Item", self.run_tool("show", "1"))
        for args in (("note", "1", "x"), ("set", "1", "state=done"), ("answer", "1", "x", "--by", "b")):
            self.run_tool(*args, code=1)
            self.assertIn("symbolic link", self.err)
        self.assertTrue((self.d / "1.json").is_symlink())
        (self.d / "OPEN.md").symlink_to(target)
        self.run_tool("render", code=1)
        self.assertEqual(target.read_bytes(), before)
        (self.d / "2.json").symlink_to(self.home / "nowhere")
        self.assertEqual(self.add(), "3")

    def test_ids_cannot_leave_the_folder(self):
        self.init()
        self.add()
        (self.project / "1.json").write_text("{}")
        for bad in ("../1", "/etc/1", "1/../1", "..", ".", "", "ledger", "1.json", "1\n", "\u0661", "1..2", "x"):
            for args in (("show", bad), ("note", bad, "x"), ("set", bad, "state=done"), ("answer", bad, "x", "--by", "b"), ("add", "--title", "x", "--parent", bad)):
                self.run_tool(*args, code=2)
                self.assertIn("bad id", self.err)
        self.assertEqual((self.project / "1.json").read_text(), "{}")

    def test_unicode_and_long_text(self):
        self.init()
        title = "\u00dcber \u65e5\u672c\u8a9e \U0001f469\u200d\U0001f4bb e\u0301"
        self.add(title, LC_ALL="C")
        self.assertIn(title, (self.d / "1.json").read_text(encoding="utf-8"))
        for locale in ("C", "en_US.ISO8859-1", "en_US.UTF-8"):
            self.assertIn(title, self.run_tool("list", LC_ALL=locale))
        long = "\u00e4 line\n" * 500000
        self.run_tool("note", "1", "-", stdin=long.encode())
        self.assertEqual(self.read("1")["log"][-1]["what"], "note: " + long.strip())
        self.run_tool("set", "1", "detail=-", stdin=long.encode())
        self.run_tool("show", "1")
        self.add("t" * 100000)
        self.run_tool("render")
        self.run_tool("add", "--title", b"\xff".decode("utf-8", "surrogateescape"), code=2)
        self.run_tool("note", "1", b"\xff".decode("utf-8", "surrogateescape"), code=2)

    def test_terminal_output_carries_no_escape_sequences(self):
        self.init()
        self.put("1", title="a\x1b[2Jb\nc\u202egnp\u2066", detail="d\x1b]0;x\x07", owner="\x9b31m", tags=["\x1b"], log=["odd", {"what": 3, "by": "\x1b"}])
        for args in (("list",), ("show", "1")):
            self.assertNotRegex(self.run_tool(*args), "[\x07\x1b\x9b\u202a-\u202e\u2066-\u2069]")
        self.run_tool("render")
        self.assertNotRegex((self.d / "OPEN.md").read_text(encoding="utf-8"), "[\x1b\u202e\u2066]")

    def test_read_only_folder(self):
        self.init()
        self.add()
        before = self.files()
        os.chmod(self.d / ".lock", 0o444)
        os.chmod(self.d, 0o555)
        if os.access(self.d, os.W_OK):
            self.skipTest("running as a user that ignores permissions")
        for args in (("list",), ("show", "1"), ("where",)):
            self.run_tool(*args)
        for args in (("add", "--title", "x"), ("note", "1", "x"), ("render",)):
            self.run_tool(*args, code=1)
            self.assertIn("ermission denied", self.err)
        os.chmod(self.d / ".lock", 0o644)     # the lock can be taken, the item file cannot be replaced
        self.run_tool("note", "1", "x", code=1)
        os.chmod(self.d, 0o755)
        self.assertEqual(self.files(), before)

    def test_author(self):
        self.init()
        for n, (env, want) in enumerate((({"USER": "a.b@example.com"}, "a.b"), ({"USER": "", "LOGNAME": "log"}, "log"), ({"USER": "", "LOGNAME": ""}, "unknown")), 1):
            self.add(**env)
            self.assertEqual(self.read(n)["log"][0]["by"], want)
        self.run_tool("answer", "1", "x", "--by", "a@example.com", code=2)

    def test_file_mode_is_kept(self):
        self.init()
        self.add()
        os.chmod(self.d / "1.json", 0o600)
        self.run_tool("note", "1", "x")
        self.assertEqual((self.d / "1.json").stat().st_mode & 0o777, 0o600)

    def test_closed_pipe_is_quiet(self):
        self.init()
        self.put("1", detail="line\n" * 200000)
        p = subprocess.Popen([sys.executable, "-I", str(TOOL), "show", "1"], cwd=str(self.project), env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        p.stdout.readline()
        p.stdout.close()
        self.assertEqual((p.stderr.read(), p.wait()), (b"", 0))
        p.stderr.close()

    def test_launcher_dispatch(self):
        install = self.home / ".megavibe"
        (install / "scripts").mkdir(parents=True)
        shutil.copy(str(REPO / "megavibe"), str(install / "megavibe"))
        run = lambda *args: subprocess.run(["/bin/bash", str(install / "megavibe"), "ledger", *args], cwd=str(self.project), stdin=subprocess.DEVNULL,
                                           env={**self.env, "MEGAVIBE_HOME": str(install)}, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        missing = run("where")
        self.assertEqual(missing.returncode, 1)
        self.assertIn(b"not installed", missing.stdout)
        shutil.copy(str(TOOL), str(install / "scripts/ledger.py"))
        self.assertEqual(run("init", "core").stdout.decode(), f"{self.d}\n")
        self.assertEqual(run("add", "--title", "two words").stdout, b"1\n")
        self.assertIn(b"two words", run("list").stdout)
        self.assertIn(b"waiting-<word>", run("--help").stdout)
        for name in ("setup.sh", "megavibe"):      # both install every scripts/*.py
            self.assertIn('/scripts/"*.py', (REPO / name).read_text(encoding="utf-8"))


unittest.main(argv=["ledger.test.sh"])
PY
