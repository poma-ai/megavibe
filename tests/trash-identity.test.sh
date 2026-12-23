#!/bin/bash
# /bin/bash tests/trash-identity.test.sh
# Where a recorded Trash item is now (scripts/trash-review.py, locate()): an item renamed or moved
# inside the Trash still counts; anything that cannot be verified counts at its recorded size and is
# never acted on; only a complete scan that finds no entry with the identity closes a record.
# Uses a fake Trash and a scratch HOME only: nothing here touches ~/.Trash, and the emptier is never run.
set -eu
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/trash-identity-test.XXXXXX")
T=$(cd "$T" && pwd -P)
trap 'chmod -R u+rwx "$T" 2>/dev/null; /bin/rm -rf "$T"' EXIT
export HOME="$T/home" MEGAVIBE_HOME="$T/home/.megavibe" CLAUDE_CONFIG_DIR="$T/home/.claude"
mkdir -p "$T/no-volumes"; export MEGAVIBE_VOLUMES_DIR="$T/no-volumes"   # status never looks at this machine's volumes
export MEGAVIBE_TRASH_DIR="$HOME/.Trash" MEGAVIBE_TRASH_LEDGER_DIR="$HOME/.megavibe/trash" MEGAVIBE_TRASH_BACKUP_DIR="$HOME/backup"
export MEGAVIBE_TRASH_MODEL=0 MEGAVIBE_TRASH_WORKER=0
mkdir -p "$HOME"
python3 -B - "$REPO/scripts/trash-review.py" "$T" <<'EOF'
import contextlib, importlib.util, io, json, os, stat, sys, unicodedata, unittest
from pathlib import Path

SRC, T = sys.argv[1], Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("tr", SRC)
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
UID = str(os.getuid())


def emptier():
    text = (Path(SRC).parent / ("trash-" + "empty.sh")).read_text()
    program = text.split("#--- TE_PY BEGIN\n", 1)[1].split("#--- TE_PY END", 1)[0]
    ns = {"__name__": "emptier_policy"}
    exec(compile(program, "emptier", "exec"), ns)
    return ns


class Identity(unittest.TestCase):
    def setUp(self):
        for d in (Path(m.TRASH), Path(m.DIR), T / "work", T / "outside"):
            if d.exists():
                os.system("chmod -R u+rwx '%s'; /bin/rm -rf '%s'" % (d, d))
            d.mkdir(parents=True)
        m._SCANS.clear()
        m.CHEAP = False
        m._LAST_DROPPED = None
        m.SCAN_ENTRIES = 200000

    def tearDown(self):
        os.system("chmod -R u+rwx '%s' 2>/dev/null" % T)

    def trash(self, name, directory=False, size=1):
        p = T / "work" / name
        if directory:
            p.mkdir()
            (p / "f").write_bytes(b"x" * size)
        else:
            p.write_bytes(b"x" * size)
        self.assertEqual(m.cmd_trash(["-rf", str(p)]), 0)
        r = m.ledger()[-1]
        self.assertTrue(Path(r["trash_path"]).exists())
        return r

    def state(self, rid):
        return next(r for r in m.open_records() if r["id"] == rid)

    def counted(self):
        return [r for r in m.pending() if r["in_trash"]]

    def apply(self, rid, action):
        g, a = T / "g.json", T / "a.json"
        g.write_text(json.dumps({"groups": [{"label": "t", "ids": [rid]}]}))
        with contextlib.redirect_stdout(io.StringIO()) as out:
            m.cmd_group(str(g))
        code = out.getvalue().split("]")[0].lstrip("[")
        a.write_text(json.dumps({"decisions": [{"group": code, "action": action}]}))
        with contextlib.redirect_stdout(io.StringIO()) as out:
            rc = m.cmd_apply(str(a))
        return rc, out.getvalue()

    def reviewed(self):
        return m.read(m.REVIEWED)

    def assert_unverified_refused(self, r, where):
        for action in ("restore", "backup", "droppable"):
            rc, out = self.apply(r["id"], action)
            self.assertNotEqual(rc, 0, action)
            self.assertIn("unverified", out)
            self.assertTrue(os.path.lexists(where), action)
        self.assertFalse(Path(r["path"]).exists())
        self.assertEqual(m.droppable(), [])
        self.assertFalse(any(x.get("ok") for x in self.reviewed()))

    # -- renamed or moved inside the Trash ------------------------------------------------
    def test_rename_in_place(self):
        r = self.trash("opaque")
        new = Path(m.TRASH) / "renamed by Finder"
        Path(r["trash_path"]).rename(new)
        s = self.state(r["id"])
        self.assertTrue(s["in_trash"] and s["verified"])
        self.assertEqual(s["trash_path"], str(new))
        self.assertEqual(m.reconcile_missing(), 0)
        self.assertEqual(m.ledger()[0]["trash_path"], str(new))
        self.assertEqual(self.reviewed(), [])
        rc, _ = self.apply(r["id"], "restore")          # a verified rename may be acted on
        self.assertEqual(rc, 0)
        self.assertTrue(Path(r["path"]).exists())

    def test_case_only_rename(self):
        r = self.trash("Opaque")
        tp = Path(r["trash_path"])
        tmp = tp.with_name("tmp-case")
        tp.rename(tmp)
        tmp.rename(tp.with_name(tp.name.upper()))
        self.assertEqual(len(self.counted()), 1)
        self.assertTrue(self.state(r["id"])["verified"])
        m.reconcile_missing()
        self.assertEqual(self.reviewed(), [])

    def test_unicode_normalization_rename(self):
        nfc = unicodedata.normalize("NFC", "café")
        r = self.trash(nfc)
        tp = Path(r["trash_path"])
        nfd = unicodedata.normalize("NFD", "résumé " + nfc)
        tp.rename(tp.with_name(nfd))
        self.assertEqual(len(self.counted()), 1)
        m.reconcile_missing()
        self.assertEqual(self.reviewed(), [])
        self.assertTrue(self.state(r["id"])["verified"])

    def test_moved_into_subfolder_counts_but_is_never_acted_on(self):
        r = self.trash("tree", directory=True, size=3 * 1024 * 1024)
        folder = Path(m.TRASH) / "folder" / "deeper"
        folder.mkdir(parents=True)
        dest = folder / "tree moved"
        Path(r["trash_path"]).rename(dest)
        s = self.state(r["id"])
        self.assertTrue(s["in_trash"])
        self.assertFalse(s["verified"])
        self.assertEqual(s["found_path"], str(dest))
        n, mb = m.totals(m.pending())
        self.assertEqual((n, mb), (1, r["kb"] // 1024))
        self.assertGreaterEqual(mb, 3)
        self.assertEqual(m.reconcile_missing(), 0)
        self.assertEqual(self.reviewed(), [])
        self.assert_unverified_refused(r, dest)
        rc, out = self.apply(r["id"], "keep")
        self.assertEqual(rc, 0)
        self.assertTrue(dest.exists())
        self.assertEqual(self.counted(), [])

    def test_hint_finds_moved_item_without_rescanning(self):
        r = self.trash("opaque")
        sub = Path(m.TRASH) / "sub"
        sub.mkdir()
        Path(r["trash_path"]).rename(sub / "x")
        self.assertTrue(self.state(r["id"])["in_trash"])
        m._SCANS.clear()
        m.CHEAP = True                    # the hook: a hint shows presence without a rescan
        calls = []
        real = m.scan_root
        m.scan_root = lambda root: calls.append(root) or real(root)
        try:
            self.assertTrue(self.state(r["id"])["in_trash"])
        finally:
            m.scan_root = real
        self.assertEqual(calls, [])

    def test_type_mismatch_is_unverified(self):
        r = self.trash("opaque")
        m.append(m.LEDGER, [dict(id=r["id"], kind="dir")])
        Path(r["trash_path"]).rename(Path(m.TRASH) / "other name")
        s = self.state(r["id"])
        self.assertTrue(s["in_trash"])
        self.assertFalse(s["verified"])

    # -- one object, one count ---------------------------------------------------------------
    def test_restored_then_retrashed_counts_once_and_closes_nothing(self):
        r = self.trash("again", size=2 * 1024 * 1024)
        Path(r["trash_path"]).rename(r["path"])          # Put Back, no review ran
        m.cmd_trash([r["path"]])
        new = m.ledger()[-1]
        self.assertNotEqual(new["id"], r["id"])
        self.assertEqual(m.totals(m.pending()), (1, new["kb"] // 1024))
        old = self.state(r["id"])
        self.assertTrue(old["in_trash"])
        self.assertEqual(old["duplicate_of"], new["id"])
        self.assertIn(r["id"], [x["id"] for x in self.counted()])   # still listed and reviewable
        m.reconcile_missing()
        self.assertEqual(self.reviewed(), [])                       # nothing closed for being recorded twice
        rc, _ = self.apply(new["id"], "droppable")
        self.assertEqual(rc, 0)
        ns = emptier()
        latest = ns["latest_decisions"](self.reviewed())
        self.assertIsNotNone(ns["conflict"](m.ledger()[-1], m.ledger(), latest))   # skipped until the older is decided
        rc, _ = self.apply(r["id"], "keep")
        self.assertEqual(rc, 0)
        self.assertEqual(m.totals(m.pending())[0], 0)

    def test_undecided_rename_blocks_a_droppable_hard_link_even_with_a_cached_scan(self):
        a = T / "work" / "shared.bin"
        a.write_bytes(b"x" * 4096)
        cache = T / "work" / ".cache"
        cache.mkdir()
        os.link(a, cache / "shared.bin")
        self.assertEqual(m.cmd_trash([str(a)]), 0)
        A = m.ledger()[-1]
        Path(A["trash_path"]).rename(Path(m.TRASH) / "renamed A")
        m.open_records()                                  # a scan that saw A alone (one link in the Trash)
        self.assertIn(m.TRASH, m._SCANS)
        self.assertEqual(m.cmd_trash([str(cache / "shared.bin")]), 0)
        B = m.ledger()[-1]
        self.assertEqual([x["action"] for x in self.reviewed() if x["id"] == B["id"]], ["droppable"])
        m.reconcile_missing()                             # reuses the cached scan
        with contextlib.redirect_stdout(io.StringIO()):
            m.cmd_status()
        self.assertEqual([x for x in self.reviewed() if x["id"] == A["id"]], [])
        ns = emptier()
        latest = ns["latest_decisions"](self.reviewed())
        b = next(x for x in m.ledger() if x["id"] == B["id"])
        self.assertEqual((ns["conflict"](b, m.ledger(), latest) or {}).get("id"), A["id"])

    # -- what cannot be verified counts at its recorded size --------------------------------
    def test_partially_unreadable_trash(self):
        here = self.trash("stays", size=1024)
        r = self.trash("moved", size=2 * 1024 * 1024)
        locked = Path(m.TRASH) / "locked"
        locked.mkdir()
        (locked / "inner").write_text("x")
        Path(r["trash_path"]).rename(T / "outside" / "moved")
        locked.chmod(0)
        s = self.state(r["id"])
        self.assertTrue(s["in_trash"])
        self.assertFalse(s["verified"])
        self.assertIn("cannot be read", s["note"])
        self.assertTrue(self.state(here["id"])["verified"])
        n, mb = m.totals(m.pending())
        self.assertEqual(n, 2)
        self.assertEqual(mb, (here["kb"] + r["kb"]) // 1024)
        self.assertGreater(r["kb"], 0)
        self.assertEqual(m.reconcile_missing(), 0)
        self.assertEqual(self.reviewed(), [])
        for action in ("restore", "backup", "droppable"):
            rc, out = self.apply(r["id"], action)
            self.assertNotEqual(rc, 0)
        self.assertFalse(Path(r["path"]).exists())
        locked.chmod(0o755)
        m._SCANS.clear()
        self.assertEqual(m.reconcile_missing(), 1)       # readable again: the absence is confirmed

    def test_whole_root_unreadable(self):
        r = self.trash("opaque", size=4096)
        Path(m.TRASH).chmod(0)
        try:
            s = self.state(r["id"])
            self.assertTrue(s["in_trash"])
            self.assertFalse(s["verified"])
            self.assertEqual(m.totals(m.pending())[0], 1)
            self.assertEqual(m.reconcile_missing(), 0)
            self.assertEqual(self.reviewed(), [])
            rc, out = self.apply(r["id"], "restore")
            self.assertNotEqual(rc, 0)
        finally:
            Path(m.TRASH).chmod(0o755)
        self.assertTrue(Path(r["trash_path"]).exists())

    def test_scan_budget_is_incomplete(self):
        r = self.trash("opaque")
        for i in range(5):
            (Path(m.TRASH) / ("filler%d" % i)).write_text("x")
        Path(r["trash_path"]).rename(T / "outside" / "gone")
        m.SCAN_ENTRIES = 2
        s = self.state(r["id"])
        self.assertTrue(s["in_trash"])
        self.assertIn("budget", s["note"])
        self.assertEqual(m.reconcile_missing(), 0)

    def test_other_volume_root_unavailable(self):
        root = "/nonexistent-volume/.Trashes/" + UID
        m.append(m.LEDGER, [dict(id="vol1", path="/x/data.bin", kind="file", trash_root=root, trash_path=root + "/data.bin",
                                 dev=1, ino=2, kb=5 * 1024, classification="unsure")])
        s = self.state("vol1")
        self.assertTrue(s["in_trash"])
        self.assertFalse(s["verified"])
        self.assertEqual(m.totals(m.pending()), (1, 5))
        self.assertEqual(m.reconcile_missing(), 0)
        self.assertEqual(self.reviewed(), [])
        with contextlib.redirect_stdout(io.StringIO()) as out:
            m.cmd_status()
        self.assertIn("not mounted", out.getvalue())
        self.assertIn("1 unreviewed item(s) in the Trash, 5 MB", out.getvalue())

    def test_record_without_identity(self):
        m.append(m.LEDGER, [dict(id="noid", path="/x/old.bin", kind="file", trash_path=None, kb=3 * 1024, classification="unsure")])
        s = self.state("noid")
        self.assertTrue(s["in_trash"])
        self.assertFalse(s["verified"])
        self.assertEqual(m.totals(m.pending()), (1, 3))
        self.assertEqual(m.reconcile_missing(), 0)
        rc, out = self.apply("noid", "restore")
        self.assertNotEqual(rc, 0)
        rc, out = self.apply("noid", "keep")
        self.assertEqual(rc, 0)
        self.assertEqual(self.counted(), [])

    # -- only confirmed absence closes ----------------------------------------------------
    def test_confirmed_absence_dropped_and_reported(self):
        r = self.trash("opaque")
        keep = self.trash("other")
        Path(r["trash_path"]).rename(T / "outside" / "put back")
        self.assertEqual([x["id"] for x in self.counted()], [keep["id"]])
        with contextlib.redirect_stdout(io.StringIO()) as out:
            m.cmd_status()
        self.assertIn("1 record(s) closed now", out.getvalue())
        self.assertEqual([(x["id"], x["action"]) for x in self.reviewed()], [(r["id"], "emptied")])

    def test_symlink_in_trash_not_followed(self):
        r = self.trash("tree", directory=True)
        Path(r["trash_path"]).rename(T / "outside" / "tree")
        (Path(m.TRASH) / "link").symlink_to(T / "outside", target_is_directory=True)
        s = self.state(r["id"])
        self.assertEqual(s["location"], "gone")
        self.assertNotIn("found_path", s)
        self.assertEqual(m.reconcile_missing(), 1)
        self.assertTrue((T / "outside" / "tree" / "f").exists())

    # -- only a complete, stable, unambiguous scan verifies a relocated path ---------------
    def test_hint_never_establishes_uniqueness(self):
        r = self.trash("linked")
        tp = Path(r["trash_path"])
        tp.rename(Path(m.TRASH) / "one")
        os.link(Path(m.TRASH) / "one", Path(m.TRASH) / "two")
        for cheap in (False, False, True):
            m._SCANS.clear()
            m.CHEAP = cheap
            s = self.state(r["id"])
            self.assertTrue(s["in_trash"])
            self.assertFalse(s["verified"], "cheap=%s" % cheap)

    def test_match_from_an_incomplete_scan_is_not_verified(self):
        r = self.trash("opaque")
        Path(r["trash_path"]).rename(Path(m.TRASH) / "aaa renamed")
        locked = Path(m.TRASH) / "zzz locked"
        locked.mkdir()
        locked.chmod(0)
        s = self.state(r["id"])
        self.assertTrue(s["in_trash"])
        self.assertFalse(s["verified"])
        rc, _ = self.apply(r["id"], "restore")
        self.assertNotEqual(rc, 0)

    def test_renamed_item_found_by_hint_in_the_hook_without_rescanning(self):
        r = self.trash("opaque")
        Path(r["trash_path"]).rename(Path(m.TRASH) / "renamed")
        self.assertTrue(self.state(r["id"])["verified"])
        m._SCANS.clear()
        m.CHEAP = True
        calls = []
        real = m.scan_root
        m.scan_root = lambda root: calls.append(root) or real(root)
        try:
            self.assertTrue(self.state(r["id"])["in_trash"])
        finally:
            m.scan_root = real
        self.assertEqual(calls, [])

    # -- off the boot volume, records stay independent ------------------------------------
    def test_volume_records_are_never_merged_by_inode(self):
        live = Path(m.TRASH) / "live"
        live.write_text("x")
        st = live.stat()
        m.append(m.LEDGER, [dict(id="L", path=str(T / "work" / "live"), kind="file", trash_root=m.TRASH, trash_path=str(live),
                                 dev=st.st_dev, ino=st.st_ino, kb=1024 * 1024, classification="unsure"),
                            dict(id="C", path="/v/other", kind="file", trash_root=m.TRASH,
                                 trash_path=str(Path(m.TRASH) / "other"), dev=st.st_dev + 1, ino=st.st_ino, kb=1024,
                                 classification="unsure")])
        L = self.state("L")
        self.assertTrue(L["in_trash"] and L["verified"])
        self.assertFalse(self.state("C")["verified"])
        self.assertIn("L", [x["id"] for x in self.counted()])
        self.assertGreaterEqual(m.totals(m.pending())[1], 1024)
        m.reconcile_missing()
        self.assertEqual(self.reviewed(), [])
        rc, _ = self.apply("L", "restore")
        self.assertEqual(rc, 0)
        self.assertTrue((T / "work" / "live").exists())

    # -- a Trash changing under the scan is not a complete scan ----------------------------
    def test_concurrent_rename_never_closes_a_live_item(self):
        r = self.trash("mover")
        zz = Path(m.TRASH) / "zz"
        zz.mkdir()
        root = Path(m.TRASH)
        Path(r["trash_path"]).rename(root / "mover-loose")
        rino, zino = root.stat().st_ino, zz.stat().st_ino
        real = os.scandir

        def moving(arg):
            if isinstance(arg, int):
                ino = os.fstat(arg).st_ino
                if ino == rino and (root / "mover-loose").exists():
                    (root / "mover-loose").rename(zz / "mover-loose")
                elif ino == zino and (zz / "mover-loose").exists():
                    (zz / "mover-loose").rename(root / "mover-loose")
            return real(arg)
        m.os.scandir = moving
        try:
            m.reconcile_missing()
            s = next((x for x in m.open_records() if x["id"] == r["id"]), None)
        finally:
            m.os.scandir = real
        self.assertNotIn("emptied", [x["action"] for x in self.reviewed()])
        self.assertIsNotNone(s)
        self.assertTrue(s["in_trash"])

    def test_nudge_counts_moved_item_and_closes_nothing(self):
        r = self.trash("big", size=2 * 1024 * 1024)
        os.environ["MEGAVIBE_TRASH_REVIEW_MB"] = "1"
        m.MB_MAX = 1
        try:
            sub = Path(m.TRASH) / "sub"
            sub.mkdir()
            Path(r["trash_path"]).rename(sub / "big")
            with contextlib.redirect_stdout(io.StringIO()) as out:
                m.main(["nudge"])
            self.assertIn("1 unreviewed item(s)", out.getvalue())
            self.assertEqual(self.reviewed(), [])
        finally:
            m.MB_MAX = 1024
            del os.environ["MEGAVIBE_TRASH_REVIEW_MB"]


result = unittest.main(argv=["trash-identity"], exit=False, verbosity=1).result
print("PASS=%d FAIL=%d" % (result.testsRun - len(result.failures) - len(result.errors), len(result.failures) + len(result.errors)))
sys.exit(0 if result.wasSuccessful() else 1)
EOF
