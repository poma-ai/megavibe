#!/usr/bin/env python3
"""Uninstall removes owned registrations before moving generated files to Trash."""
import importlib.util
import fcntl
import json
import os
from pathlib import Path
import shutil
import shlex
import subprocess
import tempfile
import unittest
from unittest import mock

REPO = Path(__file__).resolve().parents[1]


class UninstallProject(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="uninstall-project-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()      # the default macOS TMPDIR is reached through a link
        self.home = self.root / "home"
        self.home.mkdir()
        self.source = self.root / "installation"
        self.source.mkdir()
        shutil.copy2(REPO / "init.sh", self.source)
        shutil.copytree(REPO / "scripts", self.source / "scripts")
        shutil.copytree(REPO / "template", self.source / "template")
        self.project = self.root / "project"
        self.project.mkdir()
        self.env = dict(os.environ, HOME=str(self.home), TMPDIR=str(self.root),
                        MEGAVIBE_HOME=str(self.home / ".megavibe"),
                        CLAUDE_CONFIG_DIR=str(self.home / ".claude"),
                        MEGAVIBE_INIT_SKIP_HEAL="1")
        result = subprocess.run(["bash", str(self.source / "init.sh"), str(self.project)],
                                cwd=self.root, env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.settings = self.project / ".claude/settings.json"
        self.manifest = self.project / ".claude/megavibe-files.json"
        self.env["UNINSTALL_PROJECT"] = str(self.project)
        # This stand-in checks ordering and moves every selected file to a
        # scratch Trash. It never unlinks project contents.
        trash = self.source / "scripts/trash.sh"
        trash.write_text('''#!/bin/sh
exec python3 - "$@" <<'PY'
import json, os, pathlib, shutil, sys
project = pathlib.Path(os.environ["UNINSTALL_PROJECT"])
settings = json.loads((project / ".claude/settings.json").read_text())
commands = [h.get("command", "") for g in settings.get("hooks", {}).values() for x in g for h in x["hooks"]]
assert not any("guard-run.sh" in c for c in commands), "registrations must be removed first"
for arg in sys.argv[1:]:
    if arg == "--": continue
    path = pathlib.Path(arg)
    dest = pathlib.Path(os.environ["HOME"]) / ".Trash" / path.relative_to(project)
    dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.move(str(path), str(dest))
PY
''')

    def run_uninstall(self, apply=True):
        command = ["python3", str(self.source / "scripts/project-files.py"),
                   "uninstall", str(self.project)]
        if apply:
            command.append("--apply")
        return subprocess.run(command, cwd=self.root, env=self.env, capture_output=True, text=True)

    def test_preserves_user_data_and_customizations(self):
        self.assertTrue(self.manifest.exists())
        keep = (".agent/DECISIONS.md", "CLAUDE.local.md", "megavibe-deliverables/report.md",
                ".claude/hooks/custom.sh", ".claude/rules/custom.md",
                ".claude/skills/custom/SKILL.md", ".claude/hooks/log-tool-event.sh")
        for name in keep:
            path = self.project / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("user content\n")
        settings = json.loads(self.settings.read_text())
        settings["hooks"]["PreToolUse"][0]["hooks"].append({"type": "command", "command": "./my-security-check.sh"})
        settings["permissions"] = {"allow": ["Read"]}
        self.settings.write_text(json.dumps(settings))
        self.settings.chmod(0o600)
        before = self.settings.read_bytes()
        result = self.run_uninstall(False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(before, self.settings.read_bytes())
        result = self.run_uninstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        for name in keep:
            self.assertEqual((self.project / name).read_text(), "user content\n")
        self.assertTrue((self.project / ".claude/hooks/on-compact.sh").exists())
        self.assertTrue((self.project / ".claude/rules/shared-memory.md").exists())
        self.assertFalse((self.home / ".Trash").exists())
        remaining = json.loads(self.settings.read_text())
        self.assertEqual(remaining["hooks"], {"PreToolUse": [{"matcher": "Bash", "hooks": [
            {"type": "command", "command": "./my-security-check.sh"}]}]})
        self.assertEqual(remaining["permissions"], settings["permissions"])
        self.assertEqual(self.settings.stat().st_mode & 0o777, 0o600)
        backups = list(self.settings.parent.glob("settings.json.megavibe-backup*"))
        self.assertTrue(any(p.read_bytes() == before for p in backups))
        self.assertEqual(self.run_uninstall().returncode, 0)

    def test_remaining_custom_reference_keeps_file(self):
        settings = json.loads(self.settings.read_text())
        settings["hooks"]["Notification"] = [{"hooks": [{"type": "command", "command":
            "bash .claude/hooks/log-tool-event.sh --custom"}]}]
        self.settings.write_text(json.dumps(settings))
        result = self.run_uninstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.project / ".claude/hooks/log-tool-event.sh").exists())

    def test_retained_custom_hook_keeps_its_dependencies(self):
        command = 'printf "custom context\\n" | .claude/hooks/agent-log.sh append'
        settings = json.loads(self.settings.read_text())
        settings["hooks"]["Notification"] = [{"hooks": [{"type": "command", "command": command}]}]
        self.settings.write_text(json.dumps(settings))
        result = self.run_uninstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        result = subprocess.run(["bash", "-c", command], cwd=self.project,
                                env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("custom context", (self.project / ".agent/FULL_CONTEXT.md").read_text())

    def check_retained_instructions(self, name):
        instructions = self.project / name
        content = "After my build, run .claude/hooks/agent-log.sh append to save a checkpoint.\n"
        instructions.write_text(content)
        generated = {name: (self.project / name).read_bytes()
                     for name in json.loads(self.manifest.read_text())["files"]}
        before = self.settings.read_bytes()
        preview = self.run_uninstall(False)
        self.assertEqual(preview.returncode, 0, preview.stderr)
        self.assertEqual(self.settings.read_bytes(), before)
        for _ in range(2):
            result = self.run_uninstall()
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(instructions.read_text(), content)
            result = subprocess.run(["bash", ".claude/hooks/agent-log.sh", "append"],
                                    input="Build checkpoint\n", cwd=self.project,
                                    env=self.env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            for relative, original in generated.items():
                self.assertEqual((self.project / relative).read_bytes(), original, relative)
            self.assertEqual(json.loads(self.settings.read_text())["hooks"], {})
            self.assertFalse((self.home / ".Trash").exists())
        self.assertIn("unchanged generated files for Trash: 0", preview.stdout)
        self.assertEqual((self.project / ".agent/FULL_CONTEXT.md").read_text().count("Build checkpoint"), 2)

    def test_personal_instructions_keep_generated_dependencies(self):
        self.check_retained_instructions("CLAUDE.local.md")

    def test_project_instructions_keep_generated_dependencies(self):
        self.check_retained_instructions("CLAUDE.md")

    def test_claude_directory_instructions_keep_generated_dependencies(self):
        self.check_retained_instructions(".claude/CLAUDE.md")

    def test_custom_slash_command_keeps_its_dependencies(self):
        command = "printf 'Checkpoint\\n' | .claude/hooks/agent-log.sh append"
        slash = self.project / ".claude/commands/save.md"
        slash.parent.mkdir()
        content = "Save a checkpoint:\n\n```bash\n" + command + "\n```\n"
        slash.write_text(content)
        for installed in (True, False):
            if not installed:
                result = self.run_uninstall()
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(slash.read_text(), content)
            result = subprocess.run(["bash", "-c", command], cwd=self.project,
                                    env=self.env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.project / ".agent/FULL_CONTEXT.md").read_text().count("Checkpoint"), 2)

    def test_custom_command_keeps_generated_support_files(self):
        slash = self.project / ".claude/commands/team-review.md"
        slash.parent.mkdir()
        content = "Run the team review using @.claude/skills/delegation/SKILL.md\n"
        slash.write_text(content)
        generated = {name: (self.project / name).read_bytes()
                     for name in json.loads(self.manifest.read_text())["files"]}
        before = self.settings.read_bytes()
        preview = self.run_uninstall(False)
        self.assertEqual(preview.returncode, 0, preview.stderr)
        self.assertEqual(self.settings.read_bytes(), before)
        for _ in range(2):
            result = self.run_uninstall()
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(slash.read_text(), content)
            self.assertTrue((self.project / ".claude/skills/delegation/SKILL.md").is_file(),
                            "the retained command needs its generated skill")
            for name, original in generated.items():
                self.assertEqual((self.project / name).read_bytes(), original, name)
            self.assertEqual(json.loads(self.settings.read_text())["hooks"], {})
            self.assertFalse((self.home / ".Trash").exists())
        self.assertIn("unchanged generated files for Trash: 0", preview.stdout)

    def test_modified_rule_keeps_generated_agent(self):
        rule = self.project / ".claude/rules/shared-memory.md"
        content = "Review notes using @.claude/agents/summarizer.md\n"
        rule.write_text(content)
        agent = self.project / ".claude/agents/summarizer.md"
        original = agent.read_bytes()
        result = self.run_uninstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(rule.read_text(), content)
        self.assertTrue(agent.is_file(), "the customized rule needs its generated agent")
        self.assertEqual(agent.read_bytes(), original)
        self.assertEqual(json.loads(self.settings.read_text())["hooks"], {})

    def test_record_retains_only_the_checksum_that_matched(self):
        spec = importlib.util.spec_from_file_location("project_files", self.source / "scripts/project-files.py")
        helper = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(helper)
        relative = ".claude/rules/shared-memory.md"
        destination = self.project / relative
        matched = helper.digest(destination)
        customized = "user's customized rule\n"
        digest = helper.digest

        def edit_after_read(path):
            checksum = digest(path)
            if path == destination:
                destination.write_text(customized)
            return checksum

        with mock.patch.dict(os.environ, self.env, clear=True), \
             mock.patch.object(helper, "digest", side_effect=edit_after_read):
            helper.record(self.project)
        recorded = json.loads(self.manifest.read_text())["files"][relative]
        result = self.run_uninstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(destination.exists(), "a concurrent customization must be retained")
        self.assertEqual(destination.read_text(), customized)
        self.assertEqual(recorded, matched)
        self.assertFalse((self.home / ".Trash" / relative).exists())

    def test_legacy_settings_backups_are_ignored(self):
        self.manifest.unlink()
        (self.project / ".gitignore").write_text(".claude/settings.json\n.claude/hooks/\n")
        subprocess.run(["git", "init", "-q", str(self.project)], cwd=self.root, env=self.env, check=True)
        result = self.run_uninstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        backups = list(self.settings.parent.glob("settings.json.megavibe-backup*"))
        self.assertTrue(backups)
        for backup in backups:
            result = subprocess.run(["git", "check-ignore", "--quiet", str(backup)],
                                    cwd=self.project, env=self.env)
            self.assertEqual(result.returncode, 0)

    def test_local_settings_are_checked_before_files_move(self):
        local = self.project / ".claude/settings.local.json"
        local.write_text(json.dumps({"hooks": {"Notification": [{"hooks": [
            {"type": "command", "command": "bash .claude/hooks/log-tool-event.sh --custom"},
            {"type": "command", "command": ".claude/hooks/on-compact.sh"}]}]}}))
        result = self.run_uninstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.project / ".claude/hooks/log-tool-event.sh").exists())
        self.assertEqual(len(json.loads(local.read_text())["hooks"]["Notification"][0]["hooks"]), 1)

    def test_invalid_local_settings_preserve_everything(self):
        (self.project / ".claude/settings.local.json").write_text("broken json")
        before = self.settings.read_bytes()
        result = self.run_uninstall()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.settings.read_bytes(), before)
        self.assertFalse((self.home / ".Trash").exists())

    def test_legacy_uninstall_keeps_files_without_manifest(self):
        if self.manifest.exists():
            self.manifest.unlink()
        result = self.run_uninstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(self.settings.read_text())["hooks"], {})
        self.assertTrue((self.project / ".claude/hooks/on-compact.sh").exists())
        self.assertIn("manifest", result.stdout.lower())

    def test_generic_custom_hook_names_survive_uninstall(self):
        for installed in (False, True):
            for name in ("session-start.sh", "snapshot.sh"):
                with self.subTest(installed=installed, name=name):
                    self.project = self.root / (name + ("-installed" if installed else "-custom"))
                    hook = self.project / ".claude/hooks" / name
                    hook.parent.mkdir(parents=True)
                    if installed:
                        result = subprocess.run(["bash", str(self.source / "init.sh"), str(self.project)],
                                                cwd=self.root, env=self.env, capture_output=True, text=True)
                        self.assertEqual(result.returncode, 0, result.stderr)
                    hook.write_text("#!/bin/sh\nprintf 'custom startup check\\n'\n")
                    original_hook = hook.read_bytes()
                    self.settings = self.project / ".claude/settings.json"
                    self.env["UNINSTALL_PROJECT"] = str(self.project)
                    settings = json.loads(self.settings.read_text()) if installed else {}
                    group = {"matcher": "startup", "hooks": [
                        {"type": "command", "command": ".claude/hooks/" + name}]}
                    settings.setdefault("hooks", {}).setdefault("SessionStart", []).append(group)
                    self.settings.write_text(json.dumps(settings))
                    before = self.settings.read_bytes()
                    preview = self.run_uninstall(False)
                    self.assertEqual(preview.returncode, 0, preview.stderr)
                    self.assertEqual(self.settings.read_bytes(), before)
                    for _ in range(2):
                        result = self.run_uninstall()
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertEqual(json.loads(self.settings.read_text())["hooks"],
                                         {"SessionStart": [group]})
                        self.assertEqual(hook.read_bytes(), original_hook)

    def test_manifest_owned_generic_hook_names_are_unregistered(self):
        manifest = json.loads(self.manifest.read_text())
        settings = json.loads(self.settings.read_text())
        for name in ("session-start.sh", "snapshot.sh"):
            command = ".claude/hooks/" + name
            manifest["commands"].append(command)
            settings["hooks"]["SessionStart"].append({"matcher": "startup", "hooks": [
                {"type": "command", "command": command}]})
        self.manifest.write_text(json.dumps(manifest))
        self.settings.write_text(json.dumps(settings))
        result = self.run_uninstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(self.settings.read_text())["hooks"], {})

    def test_legacy_bundle_preserves_unowned_generic_hooks(self):
        self.manifest.unlink()
        expected = {}
        content = "#!/bin/sh\nprintf 'custom startup check\\n'\n"
        for scope in ("settings.json", "settings.local.json"):
            settings = json.loads((self.source / "template/.claude/settings.json").read_text())
            custom = []
            for name in ("session-start.sh", "snapshot.sh"):
                hook = self.project / ".claude/hooks" / name
                hook.write_text(content)
                command = (shlex.quote(str(hook)) if scope == "settings.local.json"
                           else ".claude/hooks/" + name)
                custom.append({"matcher": "startup", "hooks": [
                    {"type": "command", "command": command, "timeout": 17}]})
            settings["hooks"]["SessionStart"].extend(custom)
            target = self.project / ".claude" / scope
            target.write_text(json.dumps(settings))
            expected[target] = (target.read_bytes(), {"SessionStart": custom})
        preview = self.run_uninstall(False)
        self.assertEqual(preview.returncode, 0, preview.stderr)
        for target, (before, _) in expected.items():
            self.assertEqual(target.read_bytes(), before)
        for _ in range(2):
            result = self.run_uninstall()
            self.assertEqual(result.returncode, 0, result.stderr)
            for target, (before, hooks) in expected.items():
                self.assertEqual(json.loads(target.read_text())["hooks"], hooks)
                self.assertTrue(any(p.read_bytes() == before for p in
                                    target.parent.glob(target.name + ".megavibe-backup*")))
            for name in ("session-start.sh", "snapshot.sh"):
                self.assertEqual((self.project / ".claude/hooks" / name).read_text(), content)
        self.assertFalse((self.home / ".Trash").exists())

    def test_renamed_legacy_uninstall_recognizes_old_commands(self):
        settings = json.loads(self.settings.read_text())
        for name in ("session-start.sh", "snapshot.sh"):
            settings["hooks"]["SessionStart"].append({"matcher": "startup", "hooks": [
                {"type": "command", "command": str(self.project / ".claude/hooks" / name)}]})
        for groups in settings["hooks"].values():
            for group in groups:
                for hook in group["hooks"]:
                    words = shlex.split(hook["command"])
                    runner = '"$HOME/.megavibe/scripts/guard-run.sh" ' if len(words) == 2 else ""
                    hook["command"] = runner + '"' + words[-1] + '"'
        settings["hooks"]["Notification"] = [{"hooks": [{"type": "command", "command": "./custom.sh"}]}]
        self.settings.write_text(json.dumps(settings))
        self.manifest.unlink()
        renamed = self.root / "renamed project"
        self.project.rename(renamed)
        self.project = renamed
        self.settings = renamed / ".claude/settings.json"
        self.env["UNINSTALL_PROJECT"] = str(renamed)
        result = self.run_uninstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(self.settings.read_text())["hooks"],
                         {"SessionStart": settings["hooks"]["SessionStart"][-2:],
                          "Notification": settings["hooks"]["Notification"]})
        self.assertTrue((renamed / ".claude/hooks/on-compact.sh").exists())
        self.assertFalse((self.home / ".Trash").exists())

    def test_invalid_settings_and_manifest_fail_without_moves(self):
        for path in (self.settings, self.manifest):
            with self.subTest(path=path.name):
                original = path.read_bytes()
                path.write_text("broken json")
                result = self.run_uninstall()
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((self.home / ".Trash").exists())
                path.write_bytes(original)

    def test_shared_config_is_refused(self):
        shared = self.root / "shared-config"
        (self.project / ".claude").rename(shared)
        (self.project / ".claude").symlink_to(shared, target_is_directory=True)
        before = (shared / "settings.json").read_bytes()
        result = self.run_uninstall()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((shared / "settings.json").read_bytes(), before)

    def test_active_settings_lock_keeps_settings_and_files(self):
        lock = self.project / ".claude/.settings.json.lock"
        before = self.settings.read_bytes()
        with lock.open("a") as holder:
            fcntl.flock(holder, fcntl.LOCK_EX | fcntl.LOCK_NB)
            result = self.run_uninstall()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("lock", result.stderr.lower())
        self.assertEqual(self.settings.read_bytes(), before)
        self.assertTrue(lock.is_file())
        self.assertFalse((self.home / ".Trash").exists())

    def test_late_settings_edit_aborts_before_files_move(self):
        spec = importlib.util.spec_from_file_location("project_files", self.source / "scripts/project-files.py")
        helper = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(helper)
        chmod = os.chmod
        updated = json.loads(self.settings.read_text())
        updated["permissions"] = {"deny": ["Bash(curl *)"]}

        def concurrent_edit(path, mode):
            chmod(path, mode)
            if Path(path).parent == self.settings.parent:
                self.settings.write_text(json.dumps(updated))

        with mock.patch.dict(os.environ, self.env, clear=True), mock.patch.object(os, "chmod", concurrent_edit):
            with self.assertRaisesRegex(ValueError, "changed"):
                helper.uninstall(self.project, True)
        self.assertEqual(json.loads(self.settings.read_text()), updated)
        self.assertFalse((self.home / ".Trash").exists())

    def check_concurrent_scope_edit(self, name, *, present, after_publication=False):
        spec = importlib.util.spec_from_file_location("project_files", self.source / "scripts/project-files.py")
        helper = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(helper)
        target = self.settings.parent / name
        published = self.settings
        if target == self.settings and not after_publication:
            published = self.settings.parent / "settings.local.json"
            published.write_bytes(self.settings.read_bytes())
            self.settings.unlink()
        if present and not after_publication:
            target.write_text("{}\n")
        updated = {"hooks": {"Notification": [{"hooks": [{"type": "command", "command":
                    ".claude/hooks/agent-log.sh append"}]}]}}
        original_files = {path: path.read_bytes() for path in (self.project / ".claude").rglob("*")
                          if path.is_file() and path.suffix in (".sh", ".md")}
        chmod, replace = os.chmod, os.replace

        def concurrent_edit(path, mode):
            chmod(path, mode)
            if Path(path).parent == target.parent:
                target.write_text(json.dumps(updated))

        def edit_after_publication(source, destination):
            replace(source, destination)
            if Path(destination) == published:
                target.write_text(json.dumps(updated))

        patched = "replace" if after_publication else "chmod"
        action = edit_after_publication if after_publication else concurrent_edit
        with mock.patch.dict(os.environ, self.env, clear=True), mock.patch.object(os, patched, action):
            with self.assertRaisesRegex(ValueError, "changed"):
                helper.uninstall(self.project, True)
        self.assertEqual(json.loads(target.read_text()), updated)
        self.assertFalse((self.home / ".Trash").exists())
        for path, content in original_files.items():
            self.assertEqual(path.read_bytes(), content)

    def test_unchanged_local_scope_edit_keeps_dependencies(self):
        self.check_concurrent_scope_edit("settings.local.json", present=True)

    def test_new_local_scope_keeps_dependencies(self):
        self.check_concurrent_scope_edit("settings.local.json", present=False)

    def test_unchanged_primary_scope_edit_keeps_dependencies(self):
        self.check_concurrent_scope_edit("settings.json", present=True)

    def test_new_primary_scope_keeps_dependencies(self):
        self.check_concurrent_scope_edit("settings.json", present=False)

    def test_edit_after_settings_publication_keeps_dependencies(self):
        self.check_concurrent_scope_edit("settings.json", present=True, after_publication=True)

    def test_unchanged_local_scope_is_not_rewritten(self):
        local = self.settings.parent / "settings.local.json"
        content = b'{"permissions": {"allow": ["Read"]}}\n'
        local.write_bytes(content)
        local.chmod(0o600)
        modified = local.stat().st_mtime_ns
        result = self.run_uninstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(local.read_bytes(), content)
        self.assertEqual(local.stat().st_mtime_ns, modified)
        self.assertEqual(local.stat().st_mode & 0o777, 0o600)
        self.assertFalse(list(local.parent.glob(local.name + ".megavibe-backup*")))
        self.assertFalse((self.project / ".claude/hooks/agent-log.sh").exists())

    def test_trash_failure_leaves_files_after_unregistering(self):
        (self.source / "scripts/trash.sh").write_text("#!/bin/sh\nexit 1\n")
        result = self.run_uninstall()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(json.loads(self.settings.read_text())["hooks"], {})
        self.assertTrue((self.project / ".claude/hooks/on-compact.sh").exists())

    def test_plain_project_removes_generated_files(self):
        generated = {name: (self.project / name).read_bytes()
                     for name in json.loads(self.manifest.read_text())["files"]}
        result = self.run_uninstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(self.settings.read_text())["hooks"], {})
        for name, original in generated.items():
            self.assertFalse((self.project / name).exists(), name)
            self.assertEqual((self.home / ".Trash" / name).read_bytes(), original, name)
        self.assertTrue((self.project / ".agent/DECISIONS.md").exists())

    def test_real_trash_retains_generated_file_contents(self):
        shutil.copy2(REPO / "scripts/trash.sh", self.source / "scripts/trash.sh")
        (self.home / ".Trash").mkdir()
        self.env.update(MEGAVIBE_TRASH_WORKER="0", MEGAVIBE_TRASH_MODEL="0")
        # A minimal project has one owned rule and no retained custom config.
        # Exercise the real mover without classifying other files as unowned.
        manifest = json.loads(self.manifest.read_text())
        relative = ".claude/rules/shared-memory.md"
        original = (self.project / relative).read_bytes()
        manifest["files"] = {relative: manifest["files"][relative]}
        manifest["commands"] = []
        self.project = self.root / "minimal-project"
        rule = self.project / relative
        rule.parent.mkdir(parents=True)
        rule.write_bytes(original)
        self.settings = self.project / ".claude/settings.json"
        self.settings.write_text("{}\n")
        self.manifest = self.project / ".claude/megavibe-files.json"
        self.manifest.write_text(json.dumps(manifest))
        result = self.run_uninstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.project / relative).exists())
        items = list((self.home / ".Trash").glob("shared-memory.md*"))
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0].read_bytes(), original)


if __name__ == "__main__":
    unittest.main()
