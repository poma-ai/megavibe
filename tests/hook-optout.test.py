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
        # The same comparison with existing custom settings and permissions.
        path = self.project / ".claude/settings.json"
        custom = json.dumps({"permissions": {"allow": ["Read"]}, "hooks": {
            "Notification": [{"hooks": [{"type": "command", "command": "echo custom"}]}]}}).encode()
        path.write_bytes(custom)
        self.run_script(baseline / "init.sh", self.project)
        before = path.read_bytes()
        path.write_bytes(custom)
        self.init()
        self.assertEqual(path.read_bytes(), before)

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

    def test_start_announcement_uses_final_launch_directory(self):
        self.off("env-dump-guard.sh\n")
        worktree = self.root / "parallel"
        (worktree / ".claude").mkdir(parents=True)
        (worktree / ".claude/megavibe-hooks.off").write_text(GUARD + "\n")
        start = self.launcher.index("launch_claude() {")
        end = self.launcher.index("\n}\n", start) + 3
        # Execute the common launch boundary with an inert Claude executable.
        binary = self.root / "bin"
        binary.mkdir()
        claude = binary / "claude"
        claude.write_text('#!/bin/sh\nprintf "launched:%s\\n" "$PWD"\n')
        claude.chmod(0o755)
        self.env["PATH"] = str(binary) + os.pathsep + self.env["PATH"]
        self.env["CLAUDE_CODE_TMPDIR"] = str(self.root)
        script = self.root / "launch.sh"
        script.write_text('set -euo pipefail\nINIT_SCRIPT="$MEGAVIBE_HOME/init.sh"\n' + self.launcher[start:end]
                          + '\ncd "$1"\nlaunch_claude "${@:2}"\n')
        for directory, args, expected in ((self.project, (), "env-dump-guard.sh"),
                                          (self.project, ("--resume", "fixture"), "env-dump-guard.sh"),
                                          (worktree, (), GUARD)):
            with self.subTest(directory=directory, args=args):
                run = self.run_script(script, directory, *args)
                self.assertEqual(run.stdout.count("project hooks switched off:"), 1)
                self.assertIn("project hooks switched off: " + expected, run.stdout)
                self.assertIn("launched:" + str(directory), run.stdout)
        early = self.launcher[self.launcher.index('bash "$INIT_SCRIPT" .\n'):start]
        self.assertNotIn("hook-status", early)

    def test_doctor_from_project_subdirectory(self):
        subprocess.run(["git", "init", "-q", str(self.project)], check=True)
        self.off(GUARD + "\n")
        nested = self.project / "src/nested"
        nested.mkdir(parents=True)
        for directory in (self.project, nested):
            run = subprocess.run(["bash", str(self.install / "megavibe"), "doctor"],
                                 cwd=directory, env=self.env, capture_output=True, text=True, timeout=40)
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertIn("project hooks switched off: " + GUARD, run.stdout)

    def test_control_characters_never_disable_hooks(self):
        self.init()
        before = self.commands()
        for separator in ("\x0b", "\x0c", "\x00", "\x85", "\u2028", "\u2029"):
            for content in ("# example" + separator + GUARD, GUARD + separator + "extra"):
                with self.subTest(content=repr(content)):
                    self.off(content + "\n")
                    run = self.init()
                    self.assertEqual(self.commands(), before)
                    self.assertEqual(run.stderr.count("control character"), 1)

    def test_universal_newlines_still_disable_hooks(self):
        for newline in (b"\n", b"\r\n", b"\r"):
            self.off("")
            (self.project / ".claude/megavibe-hooks.off").write_bytes(
                b"# example" + newline + GUARD.encode() + newline)
            self.init()
            self.assertFalse(any(GUARD in c for c in self.commands()))

    def test_external_settings_links_refused_without_changes(self):
        self.init()
        original = (self.project / ".claude/settings.json").read_bytes()
        for scope in ("user", "other project"):
            for directory_link in (False, True):
                with self.subTest(scope=scope, directory_link=directory_link):
                    target = (self.home if scope == "user" else self.root / "other project") / ".claude"
                    target.mkdir(parents=True, exist_ok=True)
                    (target / "settings.json").write_bytes(original)
                    if (self.project / ".claude").is_symlink():
                        (self.project / ".claude").unlink()
                    else:
                        shutil.rmtree(self.project / ".claude")
                    if directory_link:
                        (self.project / ".claude").symlink_to(target, target_is_directory=True)
                    else:
                        (self.project / ".claude").mkdir()
                        (self.project / ".claude/settings.json").symlink_to(target / "settings.json")
                    self.off(GUARD + "\n")
                    def snapshot(root):
                        return {str(p.relative_to(root)): (p.read_bytes() if p.is_file() else None)
                                for p in root.rglob("*")}
                    before = snapshot(target)
                    project_before = snapshot(self.project)
                    run = subprocess.run(["bash", str(self.install / "init.sh"), str(self.project)],
                                         env=self.env, capture_output=True, text=True, timeout=40)
                    self.assertNotEqual(run.returncode, 0, run.stdout + run.stderr)
                    self.assertIn(str(self.project / ".claude/settings.json"), run.stderr)
                    self.assertIn("outside", run.stderr)
                    self.assertEqual(snapshot(target), before)
                    self.assertEqual(snapshot(self.project), project_before)
                    run = subprocess.run(["python3", str(self.install / "scripts/project-files.py"),
                                          "sync-settings", str(self.project)], input=original.decode(),
                                         env=self.env, capture_output=True, text=True, timeout=40)
                    self.assertNotEqual(run.returncode, 0, run.stderr)
                    self.assertIn("outside", run.stderr)
                    self.assertEqual(snapshot(target), before)
                    self.assertEqual(snapshot(self.project), project_before)
                    if directory_link:
                        (self.project / ".claude").unlink()
                        (self.project / ".claude").mkdir()

    def test_shared_main_checkout_worktree_optout(self):
        subprocess.run(["git", "init", "-q", str(self.project)], check=True)
        subprocess.run(["git", "-C", str(self.project), "-c", "user.name=Test",
                        "-c", "user.email=test@example.com", "commit", "-qm", "fixture", "--allow-empty"],
                       check=True)
        worktree = self.root / "linked worktree"
        subprocess.run(["git", "-C", str(self.project), "worktree", "add", "-qb", "parallel", str(worktree)],
                       check=True, capture_output=True)
        self.init()
        (worktree / ".claude").symlink_to(self.project / ".claude", target_is_directory=True)
        (worktree / ".agent").symlink_to(self.project / ".agent", target_is_directory=True)
        self.off(GUARD + "\n")
        self.run_script(self.install / "init.sh", worktree)
        self.assertFalse(any(GUARD in c for c in self.commands()))
        self.off("")
        self.run_script(self.install / "init.sh", worktree)
        self.assertTrue(any(GUARD in c for c in self.commands()))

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
