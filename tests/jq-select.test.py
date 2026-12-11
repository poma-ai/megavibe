#!/usr/bin/env python3
"""Setup must skip a jq without decimal literals (Apple's /usr/bin/jq) earlier on PATH."""
import importlib.util
import json
import os
from pathlib import Path
import shutil
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("project_files", REPO / "scripts" / "project-files.py")
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)

def good_jq():
    try:
        return helper.find_jq()
    except ValueError:
        return None


OLD_JQ = """#!/bin/sh
echo 'jq: error: have_decnum/0 is not defined' >&2
exit 3
"""


@unittest.skipUnless(good_jq(), "no jq with decimal support installed")
class FindJq(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        old = self.tmp / "old"
        old.mkdir()
        (old / "jq").write_text(OLD_JQ)
        (old / "jq").chmod(0o755)
        self.old = old
        self.env = dict(os.environ)
        self.addCleanup(lambda: (os.environ.clear(), os.environ.update(self.env)))
        good = good_jq()
        os.environ["PATH"] = f"{old}{os.pathsep}{Path(good).parent}"
        os.environ.pop("MEGAVIBE_JQ", None)

    def test_skips_jq_without_decnum(self):
        self.assertNotEqual(helper.find_jq(), str(self.old / "jq"))

    def test_override_without_decnum_is_skipped(self):
        os.environ["MEGAVIBE_JQ"] = str(self.old / "jq")
        self.assertNotEqual(helper.find_jq(), str(self.old / "jq"))

    def test_merge_works_with_old_jq_first(self):
        target = self.tmp / "settings.json"
        target.write_text('{"keep": 1}\n')
        helper.merge_user_settings(target, json.dumps({"added": True}), ". * $mv")
        self.assertEqual(json.loads(target.read_text()), {"keep": 1, "added": True})


if __name__ == "__main__":
    unittest.main()
