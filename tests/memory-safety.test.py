#!/usr/bin/env python3
"""Redaction failures and watcher failures must not hide missing memory."""
import importlib.util
import errno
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
from unittest import mock

REPO = Path(__file__).resolve().parents[1]


class MemorySafety(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="memory-safety-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.project = self.root / "project"
        self.logs = self.project / ".agent/LOGS"
        self.logs.mkdir(parents=True)
        self.hooks = self.project / ".claude/hooks"
        shutil.copytree(REPO / "template/.claude/hooks", self.hooks)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.stub("tmux", "exit 0")
        self.env = dict(os.environ, HOME=str(self.home),
                        MEGAVIBE_HOME=str(self.home / ".megavibe"),
                        CLAUDE_CONFIG_DIR=str(self.home / ".claude"),
                        TMPDIR=str(self.root), MEGAVIBE_DISK_WATCH="0",
                        MEGAVIBE_DISK_CHECK_MINS="0",
                        PATH=str(self.bin) + os.pathsep + os.environ["PATH"])
        self.sid = "fixture-session"

    def stub(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/sh\n" + body + "\n")
        path.chmod(0o755)

    def hook(self, name, payload, *args):
        return subprocess.run(["bash", str(self.hooks / name), *args],
                              cwd=self.project, env=self.env, input=payload,
                              capture_output=True, text=True)

    def test_large_secret_replacement(self):
        secret = "sk-" + "A" * 96
        self.env["AUDIT_API_KEY"] = secret
        result = self.hook("agent-log.sh", "AUDIT_API_KEY=" + secret + "\n", "append")
        self.assertEqual(result.returncode, 0, result.stderr)
        events = list((self.project / ".agent/events").glob("*.md"))
        self.assertEqual(len(events), 1)
        self.assertNotIn(secret, events[0].read_text())
        self.assertIn("[REDACTED", events[0].read_text())

    def declared_secret(self):
        self.env["CUSTOM_ADMIN"] = "cabinetorchard"
        config = self.home / ".megavibe/redact-vars"
        config.parent.mkdir(parents=True, exist_ok=True)
        config.write_text("CUSTOM_ADMIN\n")
        return config, "CUSTOM_ADMIN=" + self.env["CUSTOM_ADMIN"] + "\n"

    def check_config_read_failure(self, payload):
        for name, argument in (("agent-log.sh", "append"),
                               ("redact-secrets.sh", "--strict")):
            with self.subTest(command=name):
                result = self.hook(name, payload, argument)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")
        self.assertEqual(list((self.project / ".agent/events").glob("*.md")), [])
        self.assertFalse((self.project / ".agent/FULL_CONTEXT.md").exists())
        self.assertEqual(list((self.project / ".agent").glob(".entry*")), [])
        subprocess.run(["git", "init", "-q"], cwd=self.project, env=self.env, check=True)
        subprocess.run(["git", "add", ".agent"], cwd=self.project, env=self.env, check=True)
        staged = subprocess.run(["git", "diff", "--cached"], cwd=self.project,
                                env=self.env, capture_output=True, text=True, check=True)
        self.assertNotIn(self.env["CUSTOM_ADMIN"], staged.stdout)

    def test_unreadable_redaction_config_refuses_publication(self):
        config, payload = self.declared_secret()
        self.addCleanup(config.chmod, 0o600)
        config.chmod(0o000)
        if os.access(config, os.R_OK):
            self.skipTest("requires file read permissions to be enforced")
        self.check_config_read_failure(payload)

    def test_redaction_config_read_error_refuses_publication(self):
        config, payload = self.declared_secret()
        config.unlink()
        config.mkdir()
        self.check_config_read_failure(payload)

    def test_readable_redaction_config_redacts_declared_secret(self):
        _, payload = self.declared_secret()
        result = self.hook("agent-log.sh", payload, "append")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.project / ".agent/FULL_CONTEXT.md").read_text(),
                         "CUSTOM_ADMIN=[REDACTED:CUSTOM_ADMIN]\n")

    def test_diagnostic_redaction_keeps_best_effort_config_behavior(self):
        config, payload = self.declared_secret()
        config.unlink()
        config.mkdir()
        result = self.hook("redact-secrets.sh", payload)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, payload)

    def test_redactor_failures_never_publish_input(self):
        for body in ("exit 1", "printf partial; exit 1", "exit 0", None):
            with self.subTest(body=body):
                redactor = self.hooks / "redact-secrets.sh"
                if body is None:
                    redactor.unlink()
                else:
                    redactor.write_text("#!/bin/sh\n" + body + "\n")
                result = self.hook("agent-log.sh", "private input\n", "append")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("redact", result.stderr.lower())
                self.assertEqual(list((self.project / ".agent/events").glob("*.md")), [])
                self.assertEqual(list((self.project / ".agent").glob(".entry*")), [])

    def test_missing_perl_refuses_append(self):
        self.stub("perl", "exit 127")
        result = self.hook("agent-log.sh", "private input\n", "append")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(list((self.project / ".agent/events").glob("*.md")), [])

    def test_empty_input_and_ordinary_text(self):
        self.assertEqual(self.hook("agent-log.sh", "\n", "append").returncode, 0)
        result = self.hook("agent-log.sh", "ordinary text\n", "append")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.project / ".agent/FULL_CONTEXT.md").read_text(), "ordinary text\n")

    def test_compaction_diagnostics(self):
        result = self.hook("on-compact.sh", json.dumps({
            "source": "compact", "session_id": self.sid, "agent_id": "fixture-helper"}))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        self.assertIn("subagent compaction", (self.logs / "on-compact-debug.log").read_text())

    def test_compaction_log_open_failure_is_nonblocking(self):
        (self.logs / "on-compact-debug.log").mkdir()
        result = self.hook("on-compact.sh", '{"source":"startup"}')
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertEqual(result.stderr, "")

    def nudge(self, health=None, tokens=0):
        health_path = self.logs / (".watcher-health." + self.sid)
        if health is not None:
            health_path.write_text(json.dumps(health))
        counter = self.logs / (".tool-call-counter." + self.sid[:12])
        counter.write_text("7")
        transcript = self.root / "transcript.jsonl"
        transcript.write_text(json.dumps({"message": {"usage": {"input_tokens": tokens}}}) + "\n")
        return self.hook("log-tool-event.sh", json.dumps({
            "session_id": self.sid, "tool_name": "Bash", "tool_input": {"command": "true"},
            "transcript_path": str(transcript)})).stdout

    def test_live_watcher_before_first_flush_keeps_reminders(self):
        self.assertIn("8 tool calls", self.nudge())

    def test_recent_success_suppresses_reminders(self):
        self.assertNotIn("8 tool calls", self.nudge({"last_success": int(time.time()), "failures": 0}))

    def test_repeated_failure_restores_reminders(self):
        self.assertIn("8 tool calls", self.nudge({"last_success": int(time.time()), "failures": 2}))

    def test_stale_success_and_invalid_health_keep_reminders(self):
        for health in ({"last_success": int(time.time()) - 901, "failures": 0},
                       {"last_success": "bad", "failures": 0}, {},
                       {"last_success": int(time.time()) + 3600, "failures": 0}):
            with self.subTest(health=health):
                self.assertIn("8 tool calls", self.nudge(health))

    def test_context_pressure_without_success(self):
        self.assertIn("Context", self.nudge(tokens=180000))

    def test_spawned_watcher_uses_the_reminder_health_key(self):
        installed = self.home / ".megavibe/scripts/context-watcher.py"
        installed.parent.mkdir(parents=True)
        shutil.copy2(REPO / "scripts/context-watcher.py", installed)
        installed.chmod(0o755)
        transcript = self.root / "turns.jsonl"
        transcript.write_text('{}\n')
        self.env["CAPTURE"] = str(self.root / "spawn-command")
        self.stub("tmux", '[ "$1" != has-session ] || exit 1\nfor arg; do printf "%s\\n" "$arg" > "$CAPTURE"; done')
        result = self.hook("start-context-watcher.sh", json.dumps({
            "session_id": self.sid, "transcript_path": str(transcript)}))
        self.assertEqual(result.returncode, 0)
        command = shlex.split((self.root / "spawn-command").read_text())
        key_arg = "--health-session-id" if "--health-session-id" in command else "--session-id"
        key = command[command.index(key_arg) + 1]
        (self.logs / (".watcher-health." + key)).write_text(json.dumps({
            "last_success": int(time.time()), "failures": 0}))
        self.stub("tmux", "exit 0")
        self.assertNotIn("8 tool calls", self.nudge())

    def test_watcher_cycle_health(self):
        spec = importlib.util.spec_from_file_location("watcher", REPO / "scripts/context-watcher.py")
        watcher = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(watcher)
        transcript = self.root / "turns.jsonl"
        turn = {"type": "user", "message": {"content": "Please save this useful project context."}}
        transcript.write_text(json.dumps(turn) + "\n")
        argv = ["watcher", "--session-id", self.sid, "--project-dir", str(self.project),
                "--transcript", str(transcript), "--min-new-turns", "1", "--once"]
        health = self.logs / (".watcher-health." + self.sid)
        def cycle(value=None, failed=False):
            with mock.patch.object(sys, "argv", argv), mock.patch.dict(os.environ, self.env, clear=True), \
                 mock.patch.object(watcher, "_call_codex", side_effect=RuntimeError("unavailable") if failed else None, return_value=value), \
                 mock.patch.object(watcher, "_call_gemini", side_effect=RuntimeError("unavailable")):
                return watcher.main()
        self.assertEqual(cycle(failed=True), 1)
        self.assertEqual(json.loads(health.read_text())["last_success"], 0)
        self.assertEqual(cycle("invalid envelope"), 1)
        self.assertGreaterEqual(json.loads(health.read_text())["failures"], 2)
        self.assertEqual(cycle(json.dumps({"narrative": "Useful project context."})), 0)
        self.assertGreater(json.loads(health.read_text())["last_success"], 0)
        self.assertEqual(json.loads(health.read_text())["failures"], 0)
        transcript.write_text(transcript.read_text() + json.dumps(turn) + "\n")
        self.assertEqual(cycle(failed=True), 1)
        self.assertEqual(cycle(failed=True), 1)
        self.assertEqual(json.loads(health.read_text())["failures"], 2)

    def test_watcher_redaction_failure(self):
        spec = importlib.util.spec_from_file_location("watcher", REPO / "scripts/context-watcher.py")
        watcher = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(watcher)
        (self.hooks / "redact-secrets.sh").unlink()
        with self.assertRaises(RuntimeError):
            watcher.append_event(self.project / ".agent", "private input\n")
        self.assertEqual(list((self.project / ".agent/events").glob("*.md")), [])

    def test_watcher_event_filenames_hide_hostnames(self):
        spec = importlib.util.spec_from_file_location("watcher", REPO / "scripts/context-watcher.py")
        watcher = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(watcher)
        hosts = ("example-workstation.local", "example-workstation.local", "example-notebook.local")
        events = []
        body = "Ordinary project recap.\n"
        with mock.patch.dict(os.environ, self.env, clear=True):
            for host in hosts:
                with mock.patch.object(watcher.socket, "gethostname", return_value=host):
                    events.append(watcher.append_event(self.project / ".agent", body))
        self.assertEqual(len(set(events)), len(events))
        for event in events:
            self.assertEqual(event.read_text(), body)
            self.assertRegex(event.name, r"^\d{8}T\d{6}Z-[0-9a-f]{8}-[0-9a-f]{6}\.md$")
        tokens = [event.name.split("-")[1] for event in events]
        self.assertEqual(tokens[0], tokens[1])
        self.assertNotEqual(tokens[0], tokens[2])
        self.assertEqual((self.project / ".agent/FULL_CONTEXT.md").read_text(), body * len(events))
        subprocess.run(["git", "init", "-q"], cwd=self.project, env=self.env, check=True)
        subprocess.run(["git", "add", ".agent/events"], cwd=self.project, env=self.env, check=True)
        staged = subprocess.run(["git", "diff", "--cached", "--name-only"], cwd=self.project,
                                env=self.env, capture_output=True, text=True, check=True)
        self.assertEqual(set(staged.stdout.splitlines()),
                         {event.relative_to(self.project).as_posix() for event in events})
        for host in hosts:
            self.assertNotIn(host, staged.stdout)
            self.assertNotIn("".join(ch for ch in host if ch.isalnum())[:12], staged.stdout)

    def pending_decision(self):
        return {"narrative": None, "lessons": [], "tasks_patch": {}, "decisions": [{
            "title": "Keep the existing storage format",
            "verbatim_evidence": "Keep the existing storage format for compatibility."}]}

    def test_pending_decisions_do_not_publish_memory_or_suppress_reminders(self):
        watcher = self.watcher_cycle(self.pending_decision())
        agent = self.project / ".agent"
        before = {}
        for name in ("FULL_CONTEXT.md", "DECISIONS.md", "LESSONS.md", "TASKS.md"):
            path = agent / name
            path.write_text("existing memory\n")
            os.utime(path, (time.time() - 3600, time.time() - 3600))
            before[path] = (path.read_bytes(), path.stat().st_mtime_ns)
        self.assertEqual(watcher.main(), 0)
        queue = self.logs / ("pending-decisions." + self.sid + ".jsonl")
        rows = [json.loads(line) for line in queue.read_text().splitlines()]
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["status"], "pending")
        self.assertEqual(watcher.read_cursor(agent, self.sid), 1)
        for path, original in before.items():
            self.assertEqual((path.read_bytes(), path.stat().st_mtime_ns), original)
        self.assertEqual(list((agent / "events").glob("*.md")), [])
        self.assertIn("8 tool calls", self.nudge())
        self.assertIn("Context", self.nudge(tokens=180000))
        health = json.loads((self.logs / (".watcher-health." + self.sid)).read_text())
        self.assertEqual(health, {"last_success": 0, "failures": 0})

    def test_pending_decisions_do_not_refresh_success_or_clear_failures(self):
        watcher = self.watcher_cycle(self.pending_decision())
        health = self.logs / (".watcher-health." + self.sid)
        for age, failures in ((60, 0), (60, 2), (901, 0)):
            with self.subTest(age=age, failures=failures):
                previous = {"last_success": int(time.time()) - age, "failures": failures}
                health.write_text(json.dumps(previous))
                watcher.write_cursor(self.project / ".agent", self.sid, 0)
                self.assertEqual(watcher.main(), 0)
                self.assertEqual(json.loads(health.read_text()), previous)
                self.assertEqual("8 tool calls" in self.nudge(), failures >= 2 or age > 900)

    def test_readable_memory_writes_restore_success(self):
        evidence = "Keep the existing storage format for compatibility."
        envelopes = (
            ({"narrative": evidence}, "FULL_CONTEXT.md"),
            ({"lessons": [{"pattern": "Storage compatibility", "context": evidence,
                           "verbatim_evidence": evidence}]}, "LESSONS.md"),
            ({"tasks_patch": {"add": [{"name": evidence, "files": "storage",
                                        "verify": "compatibility test",
                                        "verbatim_evidence": evidence}]}}, "TASKS.md"),
        )
        watcher = self.watcher_cycle({"narrative": evidence})
        health = self.logs / (".watcher-health." + self.sid)
        for envelope, filename in envelopes:
            with self.subTest(filename=filename):
                health.write_text(json.dumps({"last_success": 0, "failures": 2}))
                watcher.write_cursor(self.project / ".agent", self.sid, 0)
                with mock.patch.object(watcher, "_call_codex", return_value=json.dumps(envelope)):
                    self.assertEqual(watcher.main(), 0)
                self.assertIn(evidence, (self.project / ".agent" / filename).read_text())
                updated = json.loads(health.read_text())
                self.assertGreater(updated["last_success"], 0)
                self.assertEqual(updated["failures"], 0)
                self.assertNotIn("8 tool calls", self.nudge())

    def watcher_cycle(self, envelope):
        spec = importlib.util.spec_from_file_location("watcher", REPO / "scripts/context-watcher.py")
        watcher = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(watcher)
        transcript = self.root / "turns.jsonl"
        transcript.write_text(json.dumps({"type": "user", "message": {
            "content": json.dumps(envelope)}}) + "\n")
        argv = ["watcher", "--session-id", self.sid, "--project-dir", str(self.project),
                "--transcript", str(transcript), "--min-new-turns", "1", "--once"]
        self.addCleanup(mock.patch.stopall)
        mock.patch.object(sys, "argv", argv).start()
        mock.patch.dict(os.environ, self.env, clear=True).start()
        mock.patch.object(watcher, "_call_codex", return_value=json.dumps(envelope)).start()
        mock.patch.object(watcher, "_call_gemini", side_effect=RuntimeError("unavailable")).start()
        return watcher

    def test_watcher_redacts_lessons_and_all_task_fields(self):
        secret = "sk-" + "A" * 96
        password = "credential" + "Q" * 80
        self.env["AUDIT_API_KEY"] = secret
        self.env["AUDIT_PASSWORD"] = password
        evidence = "Do not store credentials in project memory. " + secret
        envelope = {"narrative": "Ordinary context. " + secret,
                    "lessons": [{"pattern": "Credential handling " + secret,
                                 "context": secret, "verbatim_evidence": evidence}],
                    "tasks_patch": {
                        "add": [{"name": secret, "files": secret, "verify": secret,
                                 "verbatim_evidence": evidence}],
                        "update_status": [{"match": password, "to": secret,
                                           "verbatim_evidence": evidence}],
                        "comments": [{"match": password, "comment": secret,
                                      "verbatim_evidence": evidence}]}}
        watcher = self.watcher_cycle(envelope)
        self.assertEqual(watcher.main(), 0)
        for name in ("FULL_CONTEXT.md", "LESSONS.md", "TASKS.md"):
            with self.subTest(file=name):
                text = (self.project / ".agent" / name).read_text()
                self.assertNotIn(secret, text)
                self.assertNotIn(secret[:60], text, "redact before shortening task matches")
                self.assertNotIn(password[:60], text, "redact named credentials before shortening")
                self.assertIn("[REDACTED", text)
        self.assertEqual(watcher.read_cursor(self.project / ".agent", self.sid), 1)

    def test_register_redaction_failure_preserves_memory_and_cursor(self):
        evidence = "Please save this useful project correction."
        watcher = self.watcher_cycle({
            "lessons": [{"pattern": "Useful rule", "context": "private input",
                         "verbatim_evidence": evidence}],
            "tasks_patch": {"add": [{"name": "Useful task", "verify": "private input",
                                      "verbatim_evidence": evidence}]}})
        original = "existing user content\n"
        paths = [self.project / ".agent" / name for name in ("LESSONS.md", "TASKS.md")]
        for path in paths:
            path.write_text(original)
        redactor = self.hooks / "redact-secrets.sh"
        for body in ("exit 1", "printf partial; exit 1", "exit 0", None):
            with self.subTest(body=body):
                if body is None:
                    redactor.unlink()
                else:
                    redactor.write_text("#!/bin/sh\n" + body + "\n")
                self.assertEqual(watcher.main(), 1)
                self.assertEqual(watcher.read_cursor(self.project / ".agent", self.sid), 0)
                for path in paths:
                    self.assertEqual(path.read_text(), original)
        shutil.copy2(REPO / "template/.claude/hooks/redact-secrets.sh", redactor)
        self.assertEqual(watcher.main(), 0)
        self.assertIn("Useful rule", paths[0].read_text())
        self.assertIn("Useful task", paths[1].read_text())

    def test_task_redaction_preserves_schema_keys(self):
        evidence = "The release packaging has been verified on both machines."
        envelope = {"tasks_patch": {"comments": [{
            "match": "Release packaging", "comment": evidence,
            "verbatim_evidence": evidence}]}}
        self.env["PASSWORD"] = "comments"
        watcher = self.watcher_cycle(envelope)
        target = self.project / ".agent/TASKS.md"
        original = "| Release packaging | pending |\n"
        target.write_text(original)
        self.assertEqual(watcher.main(), 0)
        self.assertIn(original, target.read_text())
        self.assertIn("Release packaging", target.read_text()[len(original):])
        self.assertIn(evidence, target.read_text())
        self.assertEqual(watcher.read_cursor(self.project / ".agent", self.sid), 1)
        health = json.loads((self.logs / (".watcher-health." + self.sid)).read_text())
        self.assertGreater(health["last_success"], 0)
        log = (self.logs / ("watcher." + self.sid[:12] + ".log")).read_text()
        self.assertIn('"comments": 1', log)

    def test_task_values_are_redacted_without_changing_structure(self):
        watcher = self.watcher_cycle({})
        agent = self.project / ".agent"
        patch = {
            "add": [{"name": "Release packaging", "files": "", "verify": "Check comments"}],
            "update_status": [{"match": "Release packaging", "to": "verified"}],
            "comments": [{"match": "Release packaging", "comment": "Review comments"}],
        }
        original = json.dumps(patch)
        with mock.patch.dict(os.environ, PASSWORD="comments"):
            counts = watcher.apply_tasks_patch(agent, patch)
        self.assertEqual(counts, {"add": 1, "update_status": 1, "comments": 1})
        self.assertEqual(json.dumps(patch), original)
        text = (agent / "TASKS.md").read_text()
        self.assertIn("Release packaging", text)
        self.assertIn("verified", text)
        self.assertIn("Check [REDACTED:PASSWORD]", text)
        self.assertIn("Review [REDACTED:PASSWORD]", text)

    def test_task_only_redaction_failure_never_appends(self):
        watcher = self.watcher_cycle({"tasks_patch": {"comments": [{
            "match": "Useful task", "comment": "private input",
            "verbatim_evidence": "Please retain this useful task comment."}]}})
        target = self.project / ".agent/TASKS.md"
        target.write_text("existing user content\n")
        (self.hooks / "redact-secrets.sh").write_text("#!/bin/sh\nprintf partial; exit 1\n")
        self.assertEqual(watcher.main(), 1)
        self.assertEqual(target.read_text(), "existing user content\n")
        self.assertEqual(watcher.read_cursor(self.project / ".agent", self.sid), 0)

    def test_numeric_task_fields_cannot_publish_credentials(self):
        credential = int("49182736" * 2)
        self.env["AUDIT_PASSWORD"] = str(credential)
        watcher = self.watcher_cycle({})
        agent = self.project / ".agent"
        target = agent / "TASKS.md"
        original = "| Existing task | pending |\n"
        evidence = f"Use deployment verification code {credential}."
        (self.root / "turns.jsonl").write_text(json.dumps({
            "type": "user", "message": {"content": evidence}}) + "\n")
        for group, fields in (("add", ("name", "files", "verify")),
                              ("update_status", ("match", "to")),
                              ("comments", ("match", "comment"))):
            for field in fields:
                with self.subTest(group=group, field=field):
                    target.write_text(original)
                    watcher.write_cursor(agent, self.sid, 0)
                    row = {key: "Deployment" for key in fields}
                    row.update({field: credential, "verbatim_evidence": evidence})
                    envelope = {"tasks_patch": {group: [row]}}
                    with mock.patch.object(watcher, "_call_codex", return_value=json.dumps(envelope)):
                        self.assertEqual(watcher.main(), 1)
                    self.assertEqual(target.read_text(), original)
                    self.assertEqual(watcher.read_cursor(agent, self.sid), 0)
                    health = json.loads((self.logs / (".watcher-health." + self.sid)).read_text())
                    self.assertEqual(health["last_success"], 0)
                    self.assertGreater(health["failures"], 0)

        envelope = {"tasks_patch": {"add": [{"name": "Deployment", "files": "service.conf",
                    "verify": str(credential), "verbatim_evidence": evidence}]}}
        with mock.patch.object(watcher, "_call_codex", return_value=json.dumps(envelope)):
            self.assertEqual(watcher.main(), 0)
        self.assertNotIn(str(credential), target.read_text())
        self.assertIn("[REDACTED:AUDIT_PASSWORD]", target.read_text())
        self.assertEqual(watcher.read_cursor(agent, self.sid), 1)

    def test_failed_health_publication_restores_reminders(self):
        watcher = self.watcher_cycle({"narrative": "Important new project context."})
        health = self.logs / (".watcher-health." + self.sid)
        write_text = Path.write_text
        replace = Path.replace

        def fail_write(path, *args, **kwargs):
            if path.name.startswith(health.name + "."):
                write_text(path, "partial")
                raise OSError(errno.ENOSPC, "No space left on device")
            return write_text(path, *args, **kwargs)

        def fail_replace(path, destination):
            if destination == health:
                raise OSError(errno.ENOSPC, "No space left on device")
            return replace(path, destination)

        for failure in (mock.patch.object(Path, "write_text", fail_write),
                        mock.patch.object(Path, "replace", fail_replace)):
            with self.subTest(failure=failure), failure, \
                 mock.patch.object(watcher, "_call_codex", side_effect=RuntimeError("unavailable")):
                (self.logs / (".compact-tier." + self.sid[:12])).unlink(missing_ok=True)
                health.write_text(json.dumps({"last_success": int(time.time()) - 60, "failures": 0}))
                self.assertEqual(watcher.main(), 1)
                self.assertEqual(watcher.main(), 1)
                self.assertIn("8 tool calls", self.nudge())
                self.assertIn("Context", self.nudge(tokens=180000))
                self.assertEqual(list(self.logs.glob(health.name + ".*.tmp")), [])
                self.assertEqual(watcher.read_cursor(self.project / ".agent", self.sid), 0)
        self.assertEqual(watcher.main(), 0)
        self.assertGreater(json.loads(health.read_text())["last_success"], 0)
        self.assertEqual(json.loads(health.read_text())["failures"], 0)
        self.assertNotIn("8 tool calls", self.nudge())

    def test_health_invalidation_failure_stops_daemon(self):
        watcher = self.watcher_cycle({})
        health = self.logs / (".watcher-health." + self.sid)
        health.write_text(json.dumps({"last_success": int(time.time()) - 60, "failures": 0}))
        write_text, unlink = Path.write_text, Path.unlink

        def fail_write(path, *args, **kwargs):
            if path.name.startswith(health.name + "."):
                raise OSError(errno.ENOSPC, "No space left on device")
            return write_text(path, *args, **kwargs)

        def fail_unlink(path, *args, **kwargs):
            if path == health:
                raise PermissionError("health directory is read-only")
            return unlink(path, *args, **kwargs)

        with mock.patch.object(sys, "argv", [arg for arg in sys.argv if arg != "--once"]), \
             mock.patch.object(Path, "write_text", fail_write), \
             mock.patch.object(Path, "unlink", fail_unlink), \
             mock.patch.object(watcher.time, "sleep", side_effect=AssertionError("daemon kept running")):
            self.assertEqual(watcher.main(), 1)
        self.assertTrue(health.exists(), "the refusal leaves old health on disk")
        self.stub("tmux", "exit 1")
        self.assertIn("8 tool calls", self.nudge())

    def test_render_failure_fails_cycle_and_preserves_retry(self):
        spec = importlib.util.spec_from_file_location("watcher", REPO / "scripts/context-watcher.py")
        watcher = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(watcher)
        transcript = self.root / "turns.jsonl"
        transcript.write_text(json.dumps({"type": "user", "message": {
            "content": "Important new project context."}}) + "\n")
        argv = ["watcher", "--session-id", self.sid, "--project-dir", str(self.project),
                "--transcript", str(transcript), "--min-new-turns", "1", "--once"]
        context = self.project / ".agent/FULL_CONTEXT.md"
        context.write_text("previous rendered context\n")
        health = self.logs / (".watcher-health." + self.sid)
        previous = {"last_success": int(time.time()) - 60, "failures": 0}
        health.write_text(json.dumps(previous))
        write_text = Path.write_text
        replace = os.replace

        def fail_write(path, *args, **kwargs):
            if path.name.startswith(".FULL_CONTEXT."):
                write_text(path, "partial")
                raise OSError(errno.ENOSPC, "No space left on device")
            return write_text(path, *args, **kwargs)

        def fail_replace(source, destination):
            if Path(destination) == context:
                raise OSError(errno.ENOSPC, "No space left on device")
            return replace(source, destination)

        with mock.patch.object(sys, "argv", argv), mock.patch.dict(os.environ, self.env, clear=True), \
             mock.patch.object(watcher, "_call_codex", return_value=json.dumps({
                 "narrative": "Important new project context."})), \
             mock.patch.object(watcher, "_call_gemini", side_effect=RuntimeError("unavailable")):
            for failure in (mock.patch.object(Path, "write_text", fail_write),
                            mock.patch.object(os, "replace", fail_replace)):
                with failure:
                    self.assertEqual(watcher.main(), 1)
                self.assertEqual(watcher.read_cursor(self.project / ".agent", self.sid), 0)
                self.assertEqual(json.loads(health.read_text())["last_success"], previous["last_success"])
                self.assertEqual(context.read_text(), "previous rendered context\n")
                self.assertEqual(list((self.project / ".agent").glob(".FULL_CONTEXT.*.tmp")), [])
            self.assertEqual(json.loads(health.read_text())["failures"], 2)
            self.assertIn("8 tool calls", self.nudge())
            events = list((self.project / ".agent/events").glob("*.md"))
            self.assertTrue(events)
            self.assertTrue(all("Important new project context." in p.read_text() for p in events))
            self.assertEqual(watcher.main(), 0)
        self.assertEqual(watcher.read_cursor(self.project / ".agent", self.sid), 1)
        self.assertIn("Important new project context.", context.read_text())
        self.assertEqual(json.loads(health.read_text())["failures"], 0)
        self.assertGreater(json.loads(health.read_text())["last_success"], previous["last_success"])

    def test_render_read_failure_keeps_previous_view(self):
        spec = importlib.util.spec_from_file_location("watcher", REPO / "scripts/context-watcher.py")
        watcher = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(watcher)
        agent = self.project / ".agent"
        (agent / "events").mkdir()
        event = agent / "events/context.md"
        event.write_text("important context\n")
        context = agent / "FULL_CONTEXT.md"
        context.write_text("previous view\n")
        read_text = Path.read_text

        def unreadable(path, *args, **kwargs):
            if path == event:
                raise OSError(errno.EIO, "Cannot read event")
            return read_text(path, *args, **kwargs)

        with mock.patch.object(Path, "read_text", unreadable):
            with self.assertRaises(OSError):
                watcher.render_full_context(agent)
        self.assertEqual(context.read_text(), "previous view\n")


if __name__ == "__main__":
    unittest.main()
