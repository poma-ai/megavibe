#!/usr/bin/env python3
"""Settings and ownership metadata must stay out of Git during atomic writes."""
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

REPO = Path(__file__).resolve().parents[1]

# Pause publication to stage and commit from the owning checkout. An abrupt
# exit also leaves the temporary file behind, without running its cleanup.
PROBE = r'''
import importlib.util, json, os, pathlib, subprocess, sys
helper_path, owner, target, receipt, secret, interrupt, *arguments = sys.argv[1:]
owner, target = pathlib.Path(owner), pathlib.Path(target)
spec = importlib.util.spec_from_file_location("project_files", helper_path)
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)

def git(*args):
    return subprocess.run(["git", "-C", str(owner), *args], check=True,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE).stdout

created = {}
mkstemp = helper.tempfile.mkstemp
def stage(*args, **kwargs):
    fd, name = mkstemp(*args, **kwargs)
    path = pathlib.Path(name).resolve()
    if path.parent == target.parent:
        result = subprocess.run(["git", "-C", str(owner), "check-ignore", "-q", "--",
                                 str(path.relative_to(owner))])
        created[str(path)] = result.returncode == 0
    return fd, name
helper.tempfile.mkstemp = stage

replace = helper.os.replace
def publish(source, destination):
    if pathlib.Path(destination).resolve() == target:
        source = pathlib.Path(source).resolve()
        git("add", ".")
        staged = git("diff", "--cached", "--name-only", "-z").decode().split("\0")
        git("commit", "--allow-empty", "-qm", "fixture")
        leaked = [name for name in git("ls-tree", "-r", "--name-only", "-z", "HEAD").decode().split("\0")
                  if name and secret.encode() in git("show", "HEAD:" + name)]
        pathlib.Path(receipt).write_text(json.dumps({
            "source": str(source), "ignored_before_write": created[str(source)],
            "staged": staged, "leaked": leaked}))
        if interrupt == "yes":
            os._exit(23)
    return replace(source, destination)
helper.os.replace = publish
sys.argv = [helper_path, *arguments]
helper.main()
'''


# Exercise init's shell staging as well as the helper's atomic publication.
# The wrapper stages while jq's output file is still open in the parent shell.
INIT_PROBE = r'''
import json, os, pathlib, subprocess, sys
arguments = sys.argv[1:]
real_jq = os.environ["STAGING_REAL_JQ"]
if arguments[:2] not in (["--arg", "root"], ["--arg", "ref"]):
    os.execv(real_jq, [real_jq, *arguments])
owner = pathlib.Path(os.environ["STAGING_OWNER"])
directory = owner / ".claude"
output = os.fstat(sys.stdout.fileno())
source = next(path for path in directory.iterdir()
              if path.is_file() and (path.stat().st_dev, path.stat().st_ino)
              == (output.st_dev, output.st_ino))
relative = source.relative_to(owner).as_posix()
ignored = subprocess.run(["git", "-C", str(owner), "check-ignore", "-q", "--", relative]).returncode == 0
subprocess.run([real_jq, *arguments], check=True)

def git(*args):
    return subprocess.run(["git", "-C", str(owner), *args], check=True,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE).stdout

git("add", ".")
staged = git("diff", "--cached", "--name-only", "-z").decode().split("\0")
git("commit", "--allow-empty", "-qm", "fixture")
private_path = os.environ["STAGING_PROJECT"].encode()
leaked = [name for name in git("ls-tree", "-r", "--name-only", "-z", "HEAD").decode().split("\0")
          if name and private_path in git("show", "HEAD:" + name)]
with open(os.environ["STAGING_RECEIPT"], "a") as stream:
    stream.write(json.dumps({"source": relative, "ignored_before_write": ignored,
                             "staged": staged, "leaked": leaked}) + "\n")
'''


# Stage immediately after the final settings rename, before init can continue.
PUBLICATION_PROBE = r'''
import json, os, pathlib, subprocess
replace = os.replace
def publish(source, destination):
    result = replace(source, destination)
    target = pathlib.Path(os.environ["STAGING_OWNER"]) / ".claude/settings.json"
    if pathlib.Path(destination).resolve() != target:
        return result
    def git(*args):
        return subprocess.run(["git", "-C", str(target.parent.parent), *args], check=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE).stdout
    git("add", ".")
    staged = git("diff", "--cached", "--name-only", "-z").decode().split("\0")
    git("commit", "--allow-empty", "-qm", "fixture")
    private = [os.environ[key].encode() for key in ("STAGING_SECRET", "STAGING_PROJECT")]
    leaked = [name for name in git("ls-tree", "-r", "--name-only", "-z", "HEAD").decode().split("\0")
              if name and any(value in git("show", "HEAD:" + name) for value in private)]
    pathlib.Path(os.environ["STAGING_RECEIPT"]).write_text(json.dumps({
        "staged": staged, "leaked": leaked}))
    if os.environ["STAGING_INTERRUPT"] == "yes":
        os._exit(23)
    return result
os.replace = publish
'''


class SettingsStaging(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="settings-staging-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        home = self.root / "home"
        home.mkdir()
        self.env = dict(os.environ, HOME=str(home), MEGAVIBE_HOME=str(home / ".megavibe"),
                        CLAUDE_CONFIG_DIR=str(home / ".claude"), TMPDIR=str(self.root),
                        GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull,
                        GIT_AUTHOR_NAME="Fixture", GIT_COMMITTER_NAME="Fixture",
                        GIT_AUTHOR_EMAIL="fixture@example.invalid",
                        GIT_COMMITTER_EMAIL="fixture@example.invalid",
                        PYTHONDONTWRITEBYTECODE="1")

    def git(self, project, *args):
        return subprocess.run(["git", "-C", str(project), *args], cwd=self.root,
                              env=self.env, check=True, capture_output=True, text=True)

    def test_init_preserves_and_ignores_legacy_settings_temporaries(self):
        source = self.root / "source"
        source.mkdir()
        shutil.copy2(REPO / "init.sh", source)
        for name in ("scripts", "template"):
            shutil.copytree(REPO / name, source / name)
        secret = "fixture-only-" + "private-value-" * 3
        content = json.dumps({"env": {"AUDIT_API_KEY": secret}}).encode()
        for layout in ("ordinary", "shared"):
            with self.subTest(layout=layout):
                owner = self.root / layout
                directory = owner / ".claude"
                directory.mkdir(parents=True)
                self.git(owner, "init", "-q")
                self.git(owner, "config", "commit.gpgsign", "false")
                self.git(owner, "config", "core.hooksPath", os.devnull)
                self.git(owner, "commit", "--allow-empty", "-qm", "fixture")
                project = owner
                if layout == "shared":
                    project = self.root / "linked"
                    self.git(owner, "worktree", "add", "--detach", str(project), "HEAD")
                    (project / ".claude").symlink_to(directory, target_is_directory=True)
                temporaries = {}
                for scope in ("settings.json", "settings.local.json"):
                    for name, age in ((scope + ".tmp", 3600), (scope + ".tmp.1234", 3600),
                                      (scope + ".tmp.5678", 0), ("." + scope + ".ABC123", 3600),
                                      ("." + scope + ".def456", 0)):
                        path = directory / name
                        path.write_bytes(content)
                        timestamp = time.time() - age
                        os.utime(path, (timestamp, timestamp))
                        temporaries[path] = path.stat().st_mtime_ns
                (directory / "custom.tmp").write_text("custom content\n")
                command = ["bash", str(source / "init.sh"), str(project)]
                env = dict(self.env, MEGAVIBE_INIT_SKIP_HEAL="1")
                result = subprocess.run(command, cwd=self.root, env=env,
                                        capture_output=True, text=True, timeout=30)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.git(owner, "add", ".")
                self.git(owner, "commit", "-qm", "fixture")
                committed = self.git(owner, "ls-tree", "-r", "--name-only", "HEAD").stdout.splitlines()
                leaked = [name for name in committed
                          if secret in self.git(owner, "show", "HEAD:" + name).stdout]
                self.assertEqual(leaked, [], "legacy settings contents reached a commit")
                self.assertIn(".claude/custom.tmp", committed)
                ignore = directory / ".gitignore"
                once = ignore.read_bytes()
                result = subprocess.run(command, cwd=self.root, env=env,
                                        capture_output=True, text=True, timeout=30)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(ignore.read_bytes(), once)
                for path, modified in temporaries.items():
                    self.assertEqual(path.read_bytes(), content)
                    self.assertEqual(path.stat().st_mtime_ns, modified)
                    self.git(owner, "check-ignore", "-q", "--", str(path.relative_to(owner)))

    def test_final_settings_are_protected_before_init_continues(self):
        source = self.root / "source"
        source.mkdir()
        shutil.copy2(REPO / "init.sh", source)
        for name in ("scripts", "template"):
            shutil.copytree(REPO / name, source / name)
        probe = self.root / "probe"
        probe.mkdir()
        (probe / "sitecustomize.py").write_text(PUBLICATION_PROBE)
        secret = "fixture-secret-not-a-real-key-0123456789"
        for layout in ("empty", "existing", "shared"):
            for interrupt in (False, True):
                with self.subTest(layout=layout, interrupt=interrupt):
                    owner = Path(tempfile.mkdtemp(dir=self.root, prefix=layout + "-"))
                    self.git(owner, "init", "-q")
                    self.git(owner, "config", "commit.gpgsign", "false")
                    self.git(owner, "config", "core.hooksPath", os.devnull)
                    self.git(owner, "commit", "--allow-empty", "-qm", "fixture")
                    directory = owner / ".claude"
                    directory.mkdir()
                    settings = directory / "settings.json"
                    if layout != "empty":
                        settings.write_text(json.dumps({"env": {"AUDIT_API_KEY": secret}}))
                    project = owner
                    if layout == "shared":
                        project = owner.with_name(owner.name + "-linked")
                        self.git(owner, "worktree", "add", "--detach", str(project), "HEAD")
                        (project / ".claude").symlink_to(directory, target_is_directory=True)
                    receipt = owner.with_suffix(".json")
                    env = dict(self.env, PYTHONPATH=str(probe), MEGAVIBE_INIT_SKIP_HEAL="1",
                               STAGING_OWNER=str(owner), STAGING_PROJECT=str(project),
                               STAGING_SECRET=secret, STAGING_RECEIPT=str(receipt),
                               STAGING_INTERRUPT="yes" if interrupt else "no")
                    command = ["bash", str(source / "init.sh"), str(project)]
                    result = subprocess.run(command, cwd=self.root, env=env,
                                            capture_output=True, text=True, timeout=30)
                    self.assertEqual(result.returncode, 23 if interrupt else 0, result.stderr)
                    observed = json.loads(receipt.read_text())
                    self.assertEqual(observed["leaked"], [], "private settings reached a commit")
                    self.assertNotIn(".claude/settings.json", observed["staged"])
                    self.git(owner, "check-ignore", "-q", "--", ".claude/settings.json")
                    updated = json.loads(settings.read_text())
                    self.assertTrue(updated["hooks"])
                    if layout != "empty":
                        self.assertEqual(updated["env"]["AUDIT_API_KEY"], secret)
                    ignore = directory / ".gitignore"
                    once = ignore.read_bytes()
                    result = subprocess.run(command, cwd=self.root,
                                            env=dict(self.env, MEGAVIBE_INIT_SKIP_HEAL="1"),
                                            capture_output=True, text=True, timeout=30)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(ignore.read_bytes(), once)
                    self.assertEqual(json.loads(settings.read_text()), updated)

    def test_init_template_staging_is_protected(self):
        source = self.root / "source"
        source.mkdir()
        shutil.copy2(REPO / "init.sh", source)
        for name in ("scripts", "template"):
            shutil.copytree(REPO / name, source / name)
        self.env["MEGAVIBE_INIT_SKIP_HEAL"] = "1"
        probe = self.root / "bin"
        probe.mkdir()
        (probe / "jq").write_text("#!" + sys.executable + "\n" + INIT_PROBE)
        (probe / "jq").chmod(0o755)

        def init(project, env):
            result = subprocess.run(["bash", str(source / "init.sh"), str(project)],
                                    cwd=self.root, env=env, capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stderr)

        # A stale template also exercises the filtered copy of the rendered JSON.
        settings = source / "template/.claude/settings.json"
        value = json.loads(settings.read_text())
        value["hooks"]["Stop"].append({"hooks": [{"type": "command", "command":
                                               ".claude/hooks/missing-fixture.sh"}]})
        settings.write_text(json.dumps(value))
        for layout in ("fresh", "initialized", "shared"):
            with self.subTest(layout=layout):
                owner = self.root / layout
                (owner / ".claude").mkdir(parents=True)
                (owner / ".claude/.gitignore").write_text("/custom-local\n")
                self.git(owner, "init", "-q")
                self.git(owner, "config", "commit.gpgsign", "false")
                self.git(owner, "config", "core.hooksPath", os.devnull)
                if layout != "fresh":
                    init(owner, self.env)
                self.git(owner, "add", ".")
                self.git(owner, "commit", "-qm", "fixture")
                project = owner
                if layout == "shared":
                    project = self.root / "linked"
                    self.git(owner, "worktree", "add", "--detach", str(project), "HEAD")
                    # The local ignore file belongs to the shared directory.
                    (project / ".claude").rename(project / "saved-config")
                    (project / ".claude").symlink_to(owner / ".claude", target_is_directory=True)
                receipt = self.root / (layout + "-receipt.jsonl")
                env = dict(self.env, STAGING_OWNER=str(owner), STAGING_PROJECT=str(project),
                           STAGING_RECEIPT=str(receipt), STAGING_REAL_JQ=shutil.which("jq"),
                           PATH=str(probe) + os.pathsep + self.env["PATH"])
                init(project, env)
                observations = [json.loads(line) for line in receipt.read_text().splitlines()]
                self.assertEqual(len(observations), 2, "observe both rendering and filtering")
                for observed in observations:
                    self.assertEqual(observed["leaked"], [], "private project paths reached a commit")
                    self.assertTrue(observed["ignored_before_write"], "protect before rendering paths")
                    self.assertNotIn(observed["source"], observed["staged"])
                    self.assertFalse((owner / observed["source"]).exists())
                ignore = owner / ".claude/.gitignore"
                self.assertIn("/custom-local\n", ignore.read_text())
                once = ignore.read_bytes()
                init(project, self.env)
                self.assertEqual(ignore.read_bytes(), once)

    def check_staging(self, action, interrupt, *, shared=False, local=False, linked=False):
        owner = Path(tempfile.mkdtemp(dir=self.root, prefix="project-")).resolve()
        directory = owner / ".claude"
        directory.mkdir()
        (owner / ".gitignore").write_text(
            ".claude/settings.json\n.claude/settings.local.json\n.claude/shared-config\n")
        (directory / ".gitignore").write_text("/custom-local\n")
        self.git(owner, "init", "-q")
        self.git(owner, "config", "commit.gpgsign", "false")
        self.git(owner, "config", "core.hooksPath", os.devnull)
        self.git(owner, "add", ".")
        self.git(owner, "commit", "-qm", "fixture")

        secret = "fixture-only-" + "private-value-" * 3
        settings = directory / ("settings.local.json" if local else "settings.json")
        settings.write_text(json.dumps({"env": {"AUDIT_API_KEY": secret}, "hooks": {
            "PostToolUse": [{"matcher": ".*", "hooks": [{"type": "command", "command":
                shlex.quote(str(owner / ".claude/hooks/log-tool-event.sh"))}]}]}}))
        if linked:
            settings.rename(directory / "shared-config")
            settings.symlink_to("shared-config")
        project = owner
        if shared:
            project = owner.parent / (owner.name + "-linked")
            project.mkdir()
            (project / ".claude").symlink_to(directory, target_is_directory=True)
            if action == "record":
                value = json.loads(settings.read_text())
                value["hooks"]["PostToolUse"][0]["hooks"][0]["command"] = shlex.quote(
                    str(project / ".claude/hooks/log-tool-event.sh"))
                settings.write_text(json.dumps(value))

        target = settings.resolve()
        arguments = [action, str(project)]
        payload = ""
        if action == "sync-settings":
            payload = (REPO / "template/.claude/settings.json").read_text()
        elif action == "set-env":
            arguments = [action, str(settings), "--key", "CUSTOM", "--value", "enabled"]
        elif action == "uninstall":
            arguments.append("--apply")
        elif action == "record":
            target = directory / "megavibe-files.json"
            secret = str(project)

        receipt = owner.parent / (owner.name + "-receipt.json")
        result = subprocess.run([sys.executable, "-c", PROBE,
                                 str(REPO / "scripts/project-files.py"), str(owner), str(target),
                                 str(receipt), secret, "yes" if interrupt else "no", *arguments],
                                input=payload, cwd=self.root, env=self.env,
                                capture_output=True, text=True, timeout=15)
        self.assertEqual(result.returncode, 23 if interrupt else 0, result.stderr)
        observed = json.loads(receipt.read_text())
        self.assertEqual(observed["leaked"], [], "private contents reached a commit")
        source = Path(observed["source"])
        self.assertNotIn(source.relative_to(owner).as_posix(), observed["staged"])
        self.assertTrue(observed["ignored_before_write"], "protect staging before writing contents")
        self.assertEqual(source.exists(), interrupt)
        self.assertIn("/custom-local\n", (directory / ".gitignore").read_text())
        if interrupt:
            self.git(owner, "add", ".")
            self.assertEqual(self.git(owner, "diff", "--cached", "--name-only").stdout, "")
            self.git(owner, "check-ignore", "-q", "--", str(source.relative_to(owner)))
        elif action != "record":
            self.assertEqual(json.loads(settings.read_text())["env"]["AUDIT_API_KEY"], secret)

    def test_settings_writers_do_not_expose_staging(self):
        for action in ("sync-settings", "set-env", "uninstall"):
            for interrupt in (False, True):
                with self.subTest(action=action, interrupt=interrupt):
                    self.check_staging(action, interrupt)

    def test_local_settings_staging_is_protected(self):
        for interrupt in (False, True):
            with self.subTest(interrupt=interrupt):
                self.check_staging("uninstall", interrupt, local=True)

    def test_shared_settings_and_manifest_staging_are_protected_in_owner(self):
        for action in ("sync-settings", "record"):
            for interrupt in (False, True):
                with self.subTest(action=action, interrupt=interrupt):
                    self.check_staging(action, interrupt, shared=True)

    def test_linked_settings_staging_is_protected_at_target(self):
        for interrupt in (False, True):
            with self.subTest(interrupt=interrupt):
                self.check_staging("set-env", interrupt, linked=True)


if __name__ == "__main__":
    unittest.main()
