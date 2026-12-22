#!/usr/bin/env python3
"""Project hook opt-outs survive initialization and launcher healing."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]
GUARD = "block-dangerous-bash.sh"


class HookOptout(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="hook-optout-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.home = self.root / "home"
        self.install = self.home / ".megavibe"
        self.install.mkdir(parents=True)
        for name in ("template", "scripts"):
            shutil.copytree(REPO / name, self.install / name)
        for name in ("init.sh", "megavibe"):
            shutil.copy2(REPO / name, self.install / name)
        self.project = self.install / "personal"
        self.project.mkdir()
        self.env = dict(os.environ, HOME=str(self.home), MEGAVIBE_HOME=str(self.install),
                        CLAUDE_CONFIG_DIR=str(self.home / ".claude"), MEGAVIBE_INIT_SKIP_HEAL="1")
        self.launcher = (REPO / "megavibe").read_text()

    def run_script(self, script, *args):
        run = subprocess.run(["bash", str(script), *map(str, args)], cwd=self.project,
                             env=self.env, capture_output=True, text=True, timeout=40)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        return run

    def init(self):
        return self.run_script(self.install / "init.sh", self.project)

    def off(self, content):
        path = self.project / ".claude/megavibe-hooks.off"
        path.parent.mkdir(exist_ok=True)
        path.write_text(content)

    def settings(self):
        return json.loads((self.project / ".claude/settings.json").read_text())

    def commands(self):
        return [h["command"] for groups in self.settings()["hooks"].values()
                for g in groups for h in g["hooks"] if h.get("type") == "command"]

    def sync(self):
        start = self.launcher.index('if [ -d "$MEGAVIBE_HOME/personal/.agent" ]')
        end = self.launcher.index('\nfi\n', start) + len('\nfi\n')
        script = self.root / "sync.sh"
        script.write_text("set -euo pipefail\n" + self.launcher[start:end])
        return self.run_script(script)

    def test_absent_matches_main_bytes(self):
        baseline = self.root / "main"
        baseline.mkdir()
        archive = subprocess.run(["git", "archive", "origin/main", "init.sh", "scripts", "template"],
                                 cwd=REPO, check=True, capture_output=True)
        subprocess.run(["tar", "-x", "-C", str(baseline)], input=archive.stdout, check=True)
        self.run_script(baseline / "init.sh", self.project)
        before = (self.project / ".claude/settings.json").read_bytes()
        (self.project / ".claude/settings.json").unlink()
        (self.project / ".claude/megavibe-files.json").unlink()
        self.init()
        self.assertEqual((self.project / ".claude/settings.json").read_bytes(), before)
        self.assertFalse((self.project / ".claude/megavibe-hooks.off").exists())

    def test_init_removes_existing_and_preserves_every_other_hook(self):
        self.init()
        before = self.commands()
        self.off(f"\n# coordinator commands are known\n  {GUARD} # intentional\n{GUARD}\n\n")
        self.init()
        self.assertEqual(self.commands(), [c for c in before if GUARD not in c])
        once = (self.project / ".claude/settings.json").read_bytes()
        self.init()
        self.assertEqual((self.project / ".claude/settings.json").read_bytes(), once)
        self.assertTrue((self.project / ".claude/hooks" / GUARD).exists())
        self.off("")
        self.init()
        self.assertEqual(self.commands(), before)

    def test_fresh_init_and_unknown_once(self):
        self.off(f"{GUARD}\nunknown-hook.sh\nunknown-hook.sh\n# comment\n\n")
        run = self.init()
        self.assertEqual(run.stderr.count("unknown hook unknown-hook.sh"), 1)
        self.assertFalse(any(GUARD in c for c in self.commands()))
        self.assertTrue(any("env-dump-guard.sh" in c for c in self.commands()))

    def test_unknown_does_not_change_settings(self):
        self.init()
        before = self.settings()
        self.off("unknown-hook.sh\n../block-dangerous-bash.sh\n")
        self.init()
        self.assertEqual(self.settings(), before)

    def test_launcher_sync_removes_existing_and_stays_healed(self):
        self.init()
        self.sync()
        before = self.commands()
        self.off(GUARD + "\n")
        self.sync()
        self.assertEqual(self.commands(), [c for c in before if GUARD not in c])
        self.assertEqual(self.sync().stdout + self.sync().stderr, "")
        self.off("")
        self.sync()
        self.assertEqual(self.commands(), before)

    def test_launcher_sync_fresh_off(self):
        self.off(GUARD + "\n")
        self.init()
        self.sync()
        self.assertFalse(any(GUARD in c for c in self.commands()))
        self.assertEqual(self.sync().stderr, "")

    def test_mixed_groups_and_shipped_unregistered_script(self):
        self.init()
        settings = self.settings()
        groups = settings["hooks"].setdefault("Notification", [])
        groups.append({"matcher": "custom", "hooks": [
            {"type": "command", "command": ".claude/hooks/agent-log.sh"},
            {"type": "command", "command": "echo .claude/hooks/agent-log.sh"},
            {"type": "prompt", "prompt": "Retain custom check"},
        ]})
        path = self.project / ".claude/settings.json"
        path.write_text(json.dumps(settings))
        self.off("agent-log.sh\n")
        self.init()
        self.assertEqual(self.settings()["hooks"]["Notification"][0]["hooks"],
                         groups[0]["hooks"][1:])

    def test_start_line_and_doctor(self):
        self.off(GUARD + "\n")
        start = self.launcher.index('bash "$INIT_SCRIPT" .\n')
        end = self.launcher.index('\nfi\n', start) + len('\nfi\n')
        script = self.root / "start.sh"
        script.write_text('set -euo pipefail\nINIT_SCRIPT="$MEGAVIBE_HOME/init.sh"\n'
                          + self.launcher[start:end])
        run = self.run_script(script)
        line = f"megavibe: project hooks switched off: {GUARD}"
        self.assertEqual(run.stdout.count(line), 1)
        run = self.run_script(self.install / "megavibe", "doctor")
        self.assertIn(line, run.stdout)

    def test_other_project_unaffected(self):
        self.off(GUARD + "\n")
        self.init()
        other = self.root / "ordinary project"
        other.mkdir()
        self.run_script(self.install / "init.sh", other)
        self.assertIn(GUARD, (other / ".claude/settings.json").read_text())
        self.assertFalse((other / ".claude/megavibe-hooks.off").exists())


if __name__ == "__main__":
    unittest.main()
