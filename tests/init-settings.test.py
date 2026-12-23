#!/usr/bin/env python3
"""Project settings preserve custom registrations and treat paths literally."""
import json
import os
from pathlib import Path
import shutil
import shlex
import subprocess
import sys
import tempfile
import time
import unittest

REPO = Path(__file__).resolve().parents[1]


class InitSettings(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="init-settings-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.home = self.root / "home with spaces"
        self.home.mkdir()
        self.source = self.root / "source"
        self.source.mkdir()
        shutil.copy2(REPO / "init.sh", self.source)
        shutil.copytree(REPO / "template", self.source / "template")
        shutil.copytree(REPO / "scripts", self.source / "scripts")
        self.env = dict(os.environ, HOME=str(self.home),
                        MEGAVIBE_HOME=str(self.home / ".megavibe"),
                        CLAUDE_CONFIG_DIR=str(self.home / ".claude"),
                        MEGAVIBE_INIT_SKIP_HEAL="1")

    def init(self, project):
        result = subprocess.run(["bash", str(self.source / "init.sh"), str(project)],
                                cwd=self.root, env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads((project / ".claude/settings.json").read_text())

    def test_literal_paths(self):
        for name in ('project $(touch HOOK_EXECUTED)', 'project `touch HOOK_EXECUTED`',
                     'project \'single\' "double" $HOME', 'ordinary project'):
            with self.subTest(name=name):
                project = self.root / name
                project.mkdir()
                settings = self.init(project)
                commands = [hook["command"] for groups in settings["hooks"].values()
                            for group in groups for hook in group["hooks"]]
                # Replace the installed hooks with inert probes, then execute the
                # actual registered shell commands, including guard dispatch.
                for hook in (project / ".claude/hooks").glob("*.sh"):
                    hook.write_text('#!/bin/sh\nprintf "hook called\\n"\n')
                for command in commands:
                    run = subprocess.run(["/bin/sh", "-c", command], cwd=project,
                                         env=self.env, input='{"tool_input":{"command":"true"}}',
                                         capture_output=True, text=True)
                    self.assertFalse((project / "HOOK_EXECUTED").exists(), command)
                    self.assertEqual(run.returncode, 0, run.stderr)
                    self.assertEqual(run.stdout, "hook called\n")

    def test_preserve_every_event_and_backup(self):
        project = self.root / "project"
        (project / ".claude").mkdir(parents=True)
        template = json.loads((self.source / "template/.claude/settings.json").read_text())
        groups = {event: [{"matcher": "Edit", "custom": True, "hooks": [
            {"type": "command", "command": "./my-check.sh", "timeout": 17},
            {"type": "prompt", "prompt": "Keep this check"},
        ]}] for event in list(template["hooks"]) + ["Notification"]}
        groups["PreToolUse"][0]["hooks"].extend([
            {"type": "command", "command": ".claude/hooks/block-dangerous-bash.sh"},
            {"type": "command", "command": ".claude/hooks/custom-missing.sh"},
            {"type": "command", "command": "echo .claude/hooks/block-dangerous-bash.sh"},
        ])
        original = {"hooks": groups, "permissions": {"allow": ["Read"]},
                    "plansDirectory": "my-plans", "env": {"CUSTOM": "keep"},
                    "statusLine": {"command": ".claude/hooks/custom-status.sh"}}
        settings = project / ".claude/settings.json"
        before = json.dumps(original).encode()
        settings.write_bytes(before)
        settings.chmod(0o600)
        updated = self.init(project)
        for event in groups:
            expected = [h for h in groups[event][0]["hooks"]
                        if h.get("command") != ".claude/hooks/block-dangerous-bash.sh"]
            self.assertEqual(updated["hooks"][event][0],
                             dict(groups[event][0], hooks=expected))
        for key in ("permissions", "plansDirectory", "env", "statusLine"):
            self.assertEqual(updated[key], original[key])
        self.assertEqual(settings.stat().st_mode & 0o777, 0o600)
        backups = list((project / ".claude").glob("settings.json.megavibe-backup*"))
        self.assertTrue(backups, "settings migration needs a backup")
        self.assertEqual(backups[0].read_bytes(), before)
        once = settings.read_bytes()
        self.init(project)
        self.assertEqual(settings.read_bytes(), once)
        self.assertEqual(backups[0].read_bytes(), before)

    def test_existing_generated_settings_migrate_once(self):
        project = self.root / "project"
        project.mkdir()
        initial = self.init(project)
        # Older releases emitted double-quoted paths and relative paths.
        for groups in initial["hooks"].values():
            for group in groups:
                for hook in group["hooks"]:
                    command = hook["command"]
                    path = shlex.split(command)[-1]
                    hook["command"] = '"' + path + '"'
        (project / ".claude/settings.json").write_text(json.dumps(initial))
        updated = self.init(project)
        template = json.loads((self.source / "template/.claude/settings.json").read_text())
        for event in template["hooks"]:
            self.assertEqual(sum(len(g["hooks"]) for g in updated["hooks"][event]),
                             sum(len(g["hooks"]) for g in template["hooks"][event]))

    def test_own_hooks_under_shared_events_survive_repeated_init(self):
        project = self.root / "project"
        (project / ".claude").mkdir(parents=True)
        own = {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "./my-check.sh"}]},
                              {"matcher": "Unrelated", "hooks": [{"type": "command", "command": "./other.sh"}]}],
               "SessionStart": [{"matcher": "custom-source", "hooks": [{"type": "command", "command": "./start.sh"}]}]}
        (project / ".claude/settings.json").write_text(json.dumps({"hooks": own, "permissions": {"allow": ["Read"]}}))
        self.init(project)
        updated = self.init(project)
        self.assertEqual(updated["permissions"], {"allow": ["Read"]})
        for event, groups in own.items():
            for group in groups:
                self.assertEqual(updated["hooks"][event].count(group), 1)

    def test_retired_hooks_are_removed_without_removing_custom_commands(self):
        project = self.root / "project"
        (project / ".claude").mkdir(parents=True)
        legacy = json.loads((self.source / "template/.claude/settings.json").read_text())
        retired = ("codex-approval-never.sh", "block-plan-mode.sh", "kube-token.sh",
                   "session-start.sh", "snapshot.sh", "block-disk-growth.sh")
        hooks = [{"type": "command", "command": ".claude/hooks/" + name} for name in retired]
        hooks.append({"type": "command", "command": "./custom-hook.sh"})
        legacy["hooks"]["PreToolUse"].append({"matcher": "Bash", "hooks": hooks})
        (project / ".claude/settings.json").write_text(json.dumps(legacy))
        (project / ".claude/megavibe-files.json").write_text(json.dumps({
            "version": 1, "files": {}, "commands": [
                ".claude/hooks/session-start.sh", ".claude/hooks/snapshot.sh"]}))
        updated = self.init(project)
        commands = [h["command"] for g in updated["hooks"]["PreToolUse"] for h in g["hooks"]]
        self.assertTrue(all(not any(name in command for command in commands) for name in retired))
        self.assertIn("./custom-hook.sh", commands)

    def test_generic_custom_hook_names_survive_repeated_init(self):
        for name in ("session-start.sh", "snapshot.sh"):
            for absolute in (False, True):
                with self.subTest(name=name, absolute=absolute):
                    project = self.root / (name + ("-absolute" if absolute else "-relative"))
                    hook = project / ".claude/hooks" / name
                    hook.parent.mkdir(parents=True)
                    content = "#!/bin/sh\nprintf 'custom startup check\\n'\n"
                    hook.write_text(content)
                    command = shlex.quote(str(hook)) if absolute else ".claude/hooks/" + name
                    group = {"matcher": "startup", "hooks": [
                        {"type": "command", "command": command, "timeout": 17}]}
                    (project / ".claude/settings.json").write_text(json.dumps({
                        "hooks": {"SessionStart": [group]}}))
                    updated = self.init(project)
                    self.assertIn(group, updated["hooks"]["SessionStart"])
                    manifest = json.loads((project / ".claude/megavibe-files.json").read_text())
                    self.assertNotIn(command, manifest["commands"])
                    self.assertNotIn(".claude/hooks/" + name, manifest["files"])
                    self.assertEqual(self.init(project), updated)
                    self.assertEqual(hook.read_text(), content)

    def test_legacy_bundle_preserves_unowned_generic_hooks(self):
        for absolute in (False, True):
            with self.subTest(absolute=absolute):
                project = self.root / ("absolute" if absolute else "relative")
                hooks = project / ".claude/hooks"
                hooks.mkdir(parents=True)
                settings = json.loads((self.source / "template/.claude/settings.json").read_text())
                custom = []
                content = "#!/bin/sh\nprintf 'custom startup check\\n'\n"
                for name in ("session-start.sh", "snapshot.sh"):
                    hook = hooks / name
                    hook.write_text(content)
                    command = shlex.quote(str(hook)) if absolute else ".claude/hooks/" + name
                    custom.append({"matcher": "startup", "hooks": [
                        {"type": "command", "command": command, "timeout": 17}]})
                settings["hooks"]["SessionStart"].extend(custom)
                target = project / ".claude/settings.json"
                target.write_text(json.dumps(settings))
                before = target.read_bytes()
                self.assertFalse((project / ".claude/megavibe-files.json").exists())
                updated = self.init(project)
                manifest = json.loads((project / ".claude/megavibe-files.json").read_text())
                for group in custom:
                    self.assertIn(group, updated["hooks"]["SessionStart"])
                    self.assertNotIn(group["hooks"][0]["command"], manifest["commands"])
                for name in ("session-start.sh", "snapshot.sh"):
                    self.assertEqual((hooks / name).read_text(), content)
                    self.assertNotIn(".claude/hooks/" + name, manifest["files"])
                self.assertTrue(any(p.read_bytes() == before for p in
                                    target.parent.glob("settings.json.megavibe-backup*")))
                self.assertEqual(self.init(project), updated)

    def ownership_probe(self, point, mode):
        probe = self.root / "ownership-probe"
        probe.mkdir(exist_ok=True)
        ready = probe / "ready"
        (probe / "sitecustomize.py").write_text('''
import os, pathlib, sys
def stop(point):
    if point != os.environ["OWNERSHIP_POINT"]:
        return
    pathlib.Path(os.environ["OWNERSHIP_READY"]).write_text("ready")
    mode = os.environ["OWNERSHIP_MODE"]
    if mode == "fail":
        raise OSError("fixture: manifest publication failed")
    if mode == "interrupt":
        os._exit(23)
    sys.stdin.read()
if sys.argv[1:2] == ["record"]:
    stop("record")
replace = os.replace
def publish(source, destination):
    name = pathlib.Path(destination).name
    stop("before:" + name)
    result = replace(source, destination)
    stop("after:" + name)
    return result
os.replace = publish
''')
        return dict(self.env, PYTHONPATH=str(probe), OWNERSHIP_POINT=point,
                    OWNERSHIP_MODE=mode, OWNERSHIP_READY=str(ready)), ready

    def custom_startup_project(self):
        project = self.root / "project"
        hook = project / ".claude/hooks/snapshot.sh"
        hook.parent.mkdir(parents=True)
        hook.write_text("#!/bin/sh\nprintf 'custom startup check\\n'\n")
        group = {"matcher": "startup", "hooks": [
            {"type": "command", "command": ".claude/hooks/snapshot.sh"}]}
        (project / ".claude/settings.json").write_text(json.dumps({
            "hooks": {"SessionStart": [group]}}))
        return project, group

    def test_overlapping_init_preserves_custom_hook_before_file_recording(self):
        project, group = self.custom_startup_project()
        env, ready = self.ownership_probe("record", "pause")
        child = subprocess.Popen(["bash", str(self.source / "init.sh"), str(project)],
                                 cwd=self.root, env=env, stdin=subprocess.PIPE,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            deadline = time.monotonic() + 15
            while not ready.exists() and child.poll() is None and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertTrue(ready.exists(), "initialization did not reach file recording")
            updated = self.init(project)
        finally:
            output, error = child.communicate(timeout=15)
        self.assertEqual(child.returncode, 0, output + error)
        self.assertIn(group, updated["hooks"]["SessionStart"])
        self.assertEqual(self.init(project), updated)
        self.assertEqual((project / ".claude/hooks/snapshot.sh").read_text(),
                         "#!/bin/sh\nprintf 'custom startup check\\n'\n")

    def test_retry_after_settings_publication_preserves_custom_hook(self):
        project, group = self.custom_startup_project()
        env, ready = self.ownership_probe("after:settings.json", "interrupt")
        result = subprocess.run(["bash", str(self.source / "init.sh"), str(project)],
                                cwd=self.root, env=env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 23, result.stderr)
        self.assertTrue(ready.exists())
        updated = self.init(project)
        self.assertIn(group, updated["hooks"]["SessionStart"])
        self.assertEqual(self.init(project), updated)

    def test_manifest_failure_keeps_original_settings(self):
        project, _ = self.custom_startup_project()
        settings = project / ".claude/settings.json"
        before = settings.read_bytes()
        env, ready = self.ownership_probe("before:megavibe-files.json", "fail")
        result = subprocess.run(["bash", str(self.source / "init.sh"), str(project)],
                                cwd=self.root, env=env, capture_output=True, text=True, timeout=30)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(ready.exists())
        self.assertIn("manifest publication failed", result.stderr)
        self.assertEqual(settings.read_bytes(), before)

    def test_retry_after_ownership_record_still_removes_retired_hooks(self):
        project, group = self.custom_startup_project()
        group["hooks"][0]["command"] = ".claude/hooks/block-plan-mode.sh"
        settings = project / ".claude/settings.json"
        legacy = json.loads((self.source / "template/.claude/settings.json").read_text())
        legacy["hooks"]["SessionStart"].append(group)
        settings.write_text(json.dumps(legacy))
        before = settings.read_bytes()
        env, ready = self.ownership_probe("after:megavibe-files.json", "interrupt")
        result = subprocess.run(["bash", str(self.source / "init.sh"), str(project)],
                                cwd=self.root, env=env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 23, result.stderr)
        self.assertTrue(ready.exists())
        self.assertEqual(settings.read_bytes(), before)
        updated = self.init(project)
        self.assertNotIn(group, updated["hooks"]["SessionStart"])
        self.assertEqual(self.init(project), updated)

    def settings_writer_probe(self, settings, phase):
        """Edit settings after the read, using filesystem calls as barriers."""
        probe = self.root / "probe"
        probe.mkdir(exist_ok=True)
        self.env.update(SETTINGS_PROBE=str(settings), PROBE_PHASE=phase,
                        PROBE_MARK=str(probe / "edited"), PYTHONPATH=str(probe),
                        PATH=str(probe) + os.pathsep + os.environ["PATH"])
        (probe / "sitecustomize.py").write_text('''
import fcntl, json, os, pathlib, tempfile
target = pathlib.Path(os.environ["SETTINGS_PROBE"])
marker = pathlib.Path(os.environ["PROBE_MARK"])
def probe(name, phase):
    name = pathlib.Path(name)
    if (phase != os.environ["PROBE_PHASE"] or marker.exists()
            or name.parent != target.parent or "settings.json" not in name.name):
        return
    with (target.parent / ".settings.json.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            marker.write_text("locked")
        else:
            marker.write_text("unlocked")
    value = json.loads(target.read_text())
    value["permissions"]["deny"].append("Bash(curl *)")
    target.write_text(json.dumps(value))
original_temp = tempfile.mkstemp
def mkstemp(*args, **kwargs):
    result = original_temp(*args, **kwargs)
    if ".megavibe-backup" in result[1]: probe(result[1], "backup")
    return result
tempfile.mkstemp = mkstemp
original_chmod = os.chmod
def chmod(path, *args, **kwargs):
    result = original_chmod(path, *args, **kwargs)
    probe(path, "publication")
    return result
os.chmod = chmod
''')
        # Shell and Python publishers use the same barriers. The competing
        # write deliberately ignores the lock, like a text editor would.
        for tool in ("mktemp", "chmod"):
            real = shutil.which(tool)
            script = probe / tool
            if tool == "mktemp":
                body = f'out=$({shlex.quote(real)} "$@") || exit $?\n'
                body += 'case "$out" in *settings.json.megavibe-backup*) python3 -c \'import sitecustomize, sys; sitecustomize.probe(sys.argv[1], "backup")\' "$out";; esac\n'
                body += 'printf "%s\\n" "$out"\n'
            else:
                body = f'{shlex.quote(real)} "$@" || exit $?\n'
                body += 'for arg; do :; done\npython3 -c \'import sitecustomize, sys; sitecustomize.probe(sys.argv[1], "publication")\' "$arg"\n'
            script.write_text("#!/bin/sh\n" + body)
            script.chmod(0o755)
        return probe / "edited"

    def test_concurrent_edit_is_never_overwritten(self):
        for phase in ("backup", "publication"):
            with self.subTest(phase=phase):
                project = self.root / phase
                (project / ".claude").mkdir(parents=True)
                settings = project / ".claude/settings.json"
                settings.write_text(json.dumps({"permissions": {"deny": ["Bash(sudo *)"]}}))
                marker = self.settings_writer_probe(settings, phase)
                marker.unlink(missing_ok=True)
                result = subprocess.run(["bash", str(self.source / "init.sh"), str(project)],
                                        cwd=self.root, env=self.env, capture_output=True, text=True)
                self.assertTrue(marker.exists(), result.stderr)
                self.assertEqual(json.loads(settings.read_text())["permissions"]["deny"],
                                 ["Bash(sudo *)", "Bash(curl *)"])
                self.assertEqual(marker.read_text(), "locked", "hold coordination through publication")
                self.assertNotEqual(result.returncode, 0, "a stale merge must request a retry")
                self.assertIn("changed", result.stderr.lower())
                self.assertEqual((settings.parent / ".settings.json.lock").read_bytes(), b"")
                self.env.pop("PYTHONPATH")
                self.env["PATH"] = os.environ["PATH"]
                self.init(project)

    def test_active_settings_lock_prevents_a_merge(self):
        project = self.root / "project"
        (project / ".claude/.settings.json.lock").mkdir(parents=True)
        settings = project / ".claude/settings.json"
        original = '{"permissions":{"deny":["Bash(sudo *)"]}}'
        settings.write_text(original)
        result = subprocess.run(["bash", str(self.source / "init.sh"), str(project)],
                                cwd=self.root, env=self.env, capture_output=True, text=True, timeout=20)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("lock", result.stderr.lower())
        self.assertEqual(settings.read_text(), original)
        self.assertTrue((settings.parent / ".settings.json.lock").is_dir())

    def test_legacy_directory_lock_has_safe_recovery(self):
        installed = self.home / ".megavibe"
        shutil.copytree(self.source / "scripts", installed / "scripts")
        shutil.copy2(REPO / "megavibe", installed / "megavibe")
        for writer in ("init", "launcher"):
            with self.subTest(writer=writer):
                project = self.root / "project with 'quotes'"
                settings = ((project if writer == "init" else self.home)
                            / ".claude/settings.json")
                settings.parent.mkdir(parents=True, exist_ok=True)
                original = '{"permissions":{"allow":["Read"]}}'
                settings.write_text(original)
                lock = settings.parent / ".settings.json.lock"
                lock.mkdir()
                os.utime(lock, (time.time() - 3600, time.time() - 3600))
                command = (["bash", str(self.source / "init.sh"), str(project)]
                           if writer == "init" else
                           ["bash", str(installed / "megavibe"), "memory", "set", "server", "shared"])
                result = subprocess.run(command, cwd=self.root, env=self.env,
                                        capture_output=True, text=True, timeout=20)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(settings.read_text(), original)
                self.assertTrue(lock.is_dir(), "age alone does not prove a writer has stopped")
                self.assertIn("legacy", result.stderr.lower())
                self.assertIn("stopped", result.stderr.lower())
                recovery = next((line for line in result.stderr.splitlines()
                                 if line.startswith("rmdir ")), "")
                self.assertEqual(shlex.split(recovery), ["rmdir", str(lock)])
                # This fixture has no older writer. Follow the recovery command
                # and confirm that the same operation can now finish.
                subprocess.run(shlex.split(recovery), cwd=self.root, env=self.env, check=True)
                result = subprocess.run(command, cwd=self.root, env=self.env,
                                        capture_output=True, text=True, timeout=20)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                updated = json.loads(settings.read_text())
                self.assertEqual(updated["permissions"], {"allow": ["Read"]})
                self.assertTrue(lock.is_file())
                if writer == "init":
                    self.assertEqual(self.init(project), updated)
                else:
                    self.assertEqual(updated["env"]["MEGAVIBE_MEMORY_SERVER"], "shared")

    def test_renamed_legacy_project_replaces_old_commands(self):
        before = self.root / "before move"
        (before / ".claude").mkdir(parents=True)
        legacy = json.loads((self.source / "template/.claude/settings.json").read_text())
        for event, groups in legacy["hooks"].items():
            for group in groups:
                for hook in group["hooks"]:
                    path = before / hook["command"]
                    runner = '"$HOME/.megavibe/scripts/guard-run.sh" ' if event == "PreToolUse" and path.name.startswith("block-") else ""
                    hook["command"] = runner + '"' + str(path) + '"'
        custom = ["./my-security-check.sh", 'echo "' + str(before / ".claude/hooks/log-tool-event.sh") + '"',
                  '"' + str(before / ".claude/hooks/log-tool-event.sh") + '" --custom',
                  '"' + str(self.root / "other/.claude/hooks/log-tool-event.sh") + '"']
        legacy["hooks"]["Notification"] = [{"hooks": [{"type": "command", "command": c} for c in custom]}]
        (before / ".claude/settings.json").write_text(json.dumps(legacy))
        project = self.root / "after move"
        before.rename(project)
        updated = self.init(project)
        template = json.loads((self.source / "template/.claude/settings.json").read_text())
        for event in template["hooks"]:
            self.assertEqual(sum(len(g["hooks"]) for g in updated["hooks"][event]),
                             sum(len(g["hooks"]) for g in template["hooks"][event]))
            for group in updated["hooks"][event]:
                for hook in group["hooks"]:
                    self.assertTrue(Path(shlex.split(hook["command"])[-1]).is_file())
        self.assertEqual(updated["hooks"]["Notification"], legacy["hooks"]["Notification"])
        self.assertEqual(self.init(project), updated)

    def test_shared_manifest_is_ignored_in_owning_checkout_before_publication(self):
        owner = self.root / "owner"
        owner.mkdir()

        def git(*args):
            return subprocess.run(["git", "-C", str(owner), *args], cwd=self.root,
                                  env=self.env, capture_output=True, text=True, check=True)

        git("init", "-q")
        # Existing installations have the hook ignores but no manifest ignore.
        (owner / ".gitignore").write_text(".claude/hooks/\n.claude/settings.json\n")
        git("add", ".gitignore")
        git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
            "commit", "-qm", "fixture")
        worktree = self.root / "worktree"
        git("worktree", "add", "--detach", str(worktree), "HEAD")
        (owner / ".claude").mkdir()
        ignore = owner / ".claude/.gitignore"
        ignore.write_text("/custom-local\n")
        (worktree / ".claude").symlink_to(owner / ".claude", target_is_directory=True)
        # Check the ignore rule at the actual rename, not only after init exits.
        probe = self.root / "probe"
        probe.mkdir()
        (probe / "sitecustomize.py").write_text('''
import os, pathlib, subprocess
replace = os.replace
def publish(source, destination):
    destination = pathlib.Path(destination)
    if destination.name == "megavibe-files.json":
        owner = destination.parent.resolve().parent
        result = subprocess.run(["git", "-C", str(owner), "check-ignore", "-q",
                                 ".claude/megavibe-files.json"])
        pathlib.Path(os.environ["IGNORE_PROBE"]).write_text(str(result.returncode))
    return replace(source, destination)
os.replace = publish
''')
        marker = self.root / "ignored-before-publication"
        self.env.update(PYTHONPATH=str(probe), IGNORE_PROBE=str(marker))
        self.init(worktree)
        self.assertEqual(marker.read_text(), "0", "protect the owner before publishing paths")
        git("check-ignore", "-q", ".claude/megavibe-files.json")
        git("add", ".")
        self.assertNotIn(".claude/megavibe-files.json", git("diff", "--cached", "--name-only").stdout)
        self.assertIn("/custom-local\n", ignore.read_text())
        once = ignore.read_bytes()
        self.init(worktree)
        self.assertEqual(ignore.read_bytes(), once)

    def hold_settings_lock(self, directory):
        ready = self.root / "writer-ready"
        ready.unlink(missing_ok=True)
        program = '''
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("project_files", sys.argv[1])
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)
with helper.settings_lock(pathlib.Path(sys.argv[2])):
    pathlib.Path(sys.argv[3]).write_text("ready")
    sys.stdin.read()
'''
        child = subprocess.Popen([sys.executable, "-c", program,
                                  str(self.source / "scripts/project-files.py"),
                                  str(directory), str(ready)], cwd=self.root, env=self.env,
                                 stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

        def reap():
            if child.poll() is None:
                child.kill()
            child.communicate(timeout=5)

        self.addCleanup(reap)
        deadline = time.monotonic() + 5
        while not ready.exists() and child.poll() is None and time.monotonic() < deadline:
            time.sleep(0.02)
        self.assertTrue(ready.exists(), "writer did not acquire its lock")
        return child

    def test_init_recovers_after_interrupted_settings_writer(self):
        project = self.root / "project"
        (project / ".claude").mkdir(parents=True)
        settings = project / ".claude/settings.json"
        settings.write_text('{"permissions":{"allow":["Read"]}}')
        child = self.hold_settings_lock(settings.parent)
        child.kill()
        child.communicate(timeout=5)
        updated = self.init(project)
        self.assertEqual(updated["permissions"], {"allow": ["Read"]})
        self.assertEqual(self.init(project), updated)

    def test_launcher_recovers_after_interrupted_settings_writer(self):
        installed = self.home / ".megavibe"
        shutil.copytree(self.source / "scripts", installed / "scripts")
        shutil.copy2(REPO / "megavibe", installed / "megavibe")
        settings = self.home / ".claude/settings.json"
        settings.parent.mkdir()
        settings.write_text('{"permissions":{"allow":["Read"]}}')
        child = self.hold_settings_lock(settings.parent)
        child.kill()
        child.communicate(timeout=5)
        result = subprocess.run(["bash", str(installed / "megavibe"), "memory", "set", "server", "shared"],
                                cwd=self.root, env=self.env, capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        updated = json.loads(settings.read_text())
        self.assertEqual(updated["env"]["MEGAVIBE_MEMORY_SERVER"], "shared")
        self.assertEqual(updated["permissions"], {"allow": ["Read"]})

    def test_live_writer_keeps_settings_locked(self):
        project = self.root / "project"
        (project / ".claude").mkdir(parents=True)
        settings = project / ".claude/settings.json"
        original = '{"permissions":{"deny":["Bash(sudo *)"]}}'
        settings.write_text(original)
        child = self.hold_settings_lock(settings.parent)
        lock = settings.parent / ".settings.json.lock"
        os.utime(lock, (time.time() - 3600, time.time() - 3600))
        result = subprocess.run(["bash", str(self.source / "init.sh"), str(project)],
                                cwd=self.root, env=self.env, capture_output=True, text=True, timeout=20)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("lock", result.stderr.lower())
        self.assertEqual(settings.read_text(), original)
        child.communicate(timeout=5)
        self.assertEqual(self.init(project)["permissions"], {"deny": ["Bash(sudo *)"]})


if __name__ == "__main__":
    unittest.main()
