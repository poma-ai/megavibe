#!/usr/bin/env python3
"""Offline permission-mode regressions using scratch homes and recorded argv."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import unittest


REPO = Path(__file__).resolve().parents[1]
MODES = ("bypassPermissions", "acceptEdits", "auto", "manual", "dontAsk", "plan")


class PermissionModeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="megavibe-permission-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.home = self.root / "home"
        self.install = self.home / ".megavibe"
        self.project = self.root / "project"
        self.bin = self.root / "bin"
        for folder in (self.home / ".claude", self.install / "scripts", self.project, self.bin):
            folder.mkdir(parents=True)
        (self.home / ".claude/CLAUDE.md").write_text("megavibe-v3\n")
        shutil.copyfile(REPO / "megavibe", self.install / "megavibe")
        (self.install / "megavibe").chmod(0o755)
        (self.install / "init.sh").write_text("mkdir -p .agent\n")
        (self.install / ".last-update-check").write_text(str(int(time.time())))
        self.env = {
            "HOME": str(self.home), "PATH": f"{self.bin}:{os.environ['PATH']}",
            "MEGAVIBE_HOME": str(self.install), "CLAUDE_CONFIG_DIR": str(self.home / ".claude"),
            "MEGAVIBE_ROUTER": "0", "MEGAVIBE_STYLE": "0",
            "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
            "FIXTURE": str(self.root),
        }
        self.stub("claude", '''#!/usr/bin/env python3
import json, os, pathlib, sys
root = pathlib.Path(os.environ["FIXTURE"])
args = sys.argv[1:]
with (root / "calls").open("a") as f:
    f.write(json.dumps(args) + "\\n")
if args == ["auth", "status"]:
    print('{"loggedIn":true}')
    sys.exit(0)
with (root / "argv").open("ab") as f:
    for arg in args:
        f.write(os.fsencode(arg) + b"\\0")
trace = root / "launches"
with trace.open("a") as f:
    f.write(json.dumps(args) + "\\n")
''')
        self.env["FIXTURE_GIT"] = shutil.which("git")
        self.stub("git", '''#!/bin/bash
for arg in "$@"; do
  case "$arg" in clone|fetch|pull|push|ls-remote) exit 1 ;; esac
done
exec "$FIXTURE_GIT" "$@"
''')
        for name in ("curl", "npm", "codex", "gemini", "poma-memory", "tmux"):
            self.stub(name, '#!/bin/bash\nprintf "%s\\n" "${0##*/}" >> "$FIXTURE/probes"\nexit 1\n')

    def stub(self, name, body):
        path = self.bin / name
        path.write_text(body)
        path.chmod(0o755)

    def settings(self, mode, scope="user"):
        path = {
            "user": self.home / ".claude/settings.json",
            "project": self.project / ".claude/settings.json",
            "local": self.project / ".claude/settings.local.json",
        }[scope]
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps({"env": {"MEGAVIBE_PERMISSION_MODE": mode}}))

    def launch(self, *args, extra_env=None, cwd=None):
        return subprocess.run(
            ["/bin/bash", str(self.install / "megavibe"), *args],
            cwd=cwd or self.project, env={**self.env, **(extra_env or {})},
            stdin=subprocess.DEVNULL, capture_output=True, timeout=30,
        )

    def launches(self):
        return [json.loads(line) for line in (self.root / "launches").read_text().splitlines()]

    def assert_launch(self, mode, *args, extra_env=None):
        result = self.launch(*args, extra_env=extra_env)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        expected = ["--dangerously-skip-permissions"] if mode == "bypassPermissions" else ["--permission-mode", mode]
        self.assertEqual(self.launches()[-1][:len(expected) + 1], expected + ["--remote-control"])
        if mode != "bypassPermissions":
            self.assertNotIn("--dangerously-skip-permissions", self.launches()[-1])
        return self.launches()[-1]

    def test_default_argv_bytes(self):
        args = ["--model", "sonnet", "a prompt with spaces\nand a newline"]
        expected = ["--dangerously-skip-permissions", "--remote-control", *args]
        for env in ({}, {"MEGAVIBE_PERMISSION_MODE": "bypassPermissions"}):
            with self.subTest(env=env):
                (self.root / "argv").write_bytes(b"")
                self.assert_launch("bypassPermissions", *args, extra_env=env)
                self.assertEqual((self.root / "argv").read_bytes(),
                                 b"".join(os.fsencode(a) + b"\0" for a in expected))
        self.assertEqual((self.root / "probes").read_text().splitlines(),
                         ["poma-memory", "poma-memory"])

    def test_environment_and_all_modes(self):
        for mode in MODES:
            with self.subTest(mode=mode):
                self.assert_launch(mode, extra_env={"MEGAVIBE_PERMISSION_MODE": mode})

    def test_settings_files_do_not_select_mode(self):
        for scope in ("user", "project", "local"):
            self.settings("auto", scope)
        self.assert_launch("bypassPermissions")
        self.assert_launch("plan", extra_env={"MEGAVIBE_PERMISSION_MODE": "plan"})
        for scope in ("user", "project", "local"):
            self.settings("invalid", scope)
        self.assert_launch("bypassPermissions")

    def test_arguments_pass_through_without_permission_parsing(self):
        cases = [
            ["--permission-mode", "auto"],
            ["--permission-mode=manual"],
            ["--dangerously-skip-permissions"],
            ["--allow-dangerously-skip-permissions"],
            ["--permission-mode", "unknown"],
            ["--permission-mode"],
            ["--permission-mode", "plan", "--dangerously-skip-permissions"],
            ["--system-prompt", "--permission-mode"],
            ["--append-system-prompt", "explain --dangerously-skip-permissions"],
            ["--", "--permission-mode", "plan"],
        ]
        for args in cases:
            for mode in (None, "auto"):
                with self.subTest(args=args, mode=mode):
                    env = {} if mode is None else {"MEGAVIBE_PERMISSION_MODE": mode}
                    result = self.launch(*args, extra_env=env)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    prefix = (["--dangerously-skip-permissions"] if mode is None
                              else ["--permission-mode", mode])
                    self.assertEqual(self.launches()[-1], [*prefix, "--remote-control", *args])

    def test_invalid_refused_before_session_launch(self):
        for value in ("unknown", "", "AUTO", " auto", "auto\nsecond line"):
            for args in ([], ["--permission-mode", "plan"]):
                with self.subTest(value=value, args=args):
                    result = self.launch(*args, extra_env={"MEGAVIBE_PERMISSION_MODE": value})
                    self.assertNotEqual(result.returncode, 0)
                    self.assertEqual(len(result.stderr.splitlines()), 1, result.stderr)
                    self.assertIn(b"invalid MEGAVIBE_PERMISSION_MODE", result.stderr)
                    self.assertFalse((self.root / "launches").exists())

    def test_dedicated_resume_path_keeps_bypass(self):
        args = ["--resume", "example"]
        for mode in ("auto", "invalid"):
            with self.subTest(mode=mode):
                result = self.launch(*args, extra_env={"MEGAVIBE_PERMISSION_MODE": mode})
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(self.launches()[-1],
                                 ["--dangerously-skip-permissions", "--remote-control", *args])

    def test_pa_and_node_directories_keep_bypass(self):
        for name in ("personal", "node"):
            folder = self.install / name
            folder.mkdir()
            alias = self.root / (name + "-alias")
            alias.symlink_to(folder, target_is_directory=True)
            for cwd in (folder, alias):
                for mode in ("auto", "invalid"):
                    with self.subTest(cwd=cwd, mode=mode):
                        result = self.launch("--no-normalize",
                                             extra_env={"MEGAVIBE_PERMISSION_MODE": mode}, cwd=cwd)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertEqual(self.launches()[-1],
                                         ["--dangerously-skip-permissions", "--remote-control"])

    def test_guards_remain_installed_for_all_modes(self):
        shutil.copyfile(REPO / "init.sh", self.install / "init.sh")
        shutil.copytree(REPO / "template", self.install / "template")
        shutil.copyfile(REPO / "scripts/project-files.py", self.install / "scripts/project-files.py")
        for mode in MODES:
            with self.subTest(mode=mode):
                self.assert_launch(mode, "hello world", extra_env={"MEGAVIBE_PERMISSION_MODE": mode})
                settings = json.loads((self.project / ".claude/settings.json").read_text())
                self.assertIn("block-dangerous-bash", json.dumps(settings["hooks"]["PreToolUse"]))
                hook = self.project / ".claude/hooks/block-dangerous-bash.sh"
                result = subprocess.run(
                    ["bash", str(hook)], input=json.dumps({
                        "tool_name": "Bash", "tool_input": {"command": "git reset --hard"},
                        "permission_mode": mode,
                    }), cwd=self.project, env=self.env, text=True, capture_output=True, timeout=30)
                self.assertTrue(result.returncode == 2 or '"deny"' in result.stdout,
                                result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
