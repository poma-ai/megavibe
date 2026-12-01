#!/usr/bin/env python3
"""Decision review preserves queued additions and redacts accepted rows."""
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import select
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

REPO = Path(__file__).resolve().parents[1]


class ReviewDecisions(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="review-decisions-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.project = self.root / "project"
        self.logs = self.project / ".agent/LOGS"
        self.logs.mkdir(parents=True)
        self.decisions = self.project / ".agent/DECISIONS.md"
        self.original = "| 7 | Existing decision | Keep this rationale | ? |\n"
        self.decisions.write_text(self.original)
        self.redactor = self.project / ".claude/hooks/redact-secrets.sh"
        self.redactor.parent.mkdir(parents=True)
        shutil.copy2(REPO / "template/.claude/hooks/redact-secrets.sh", self.redactor)
        self.env = dict(os.environ, HOME=str(self.home), TMPDIR=str(self.root),
                        MEGAVIBE_HOME=str(self.home / ".megavibe"),
                        CLAUDE_CONFIG_DIR=str(self.home / ".claude"))

    def stage(self, queue="fixture", **fields):
        row = dict(status="pending", title="Service configuration",
                   rationale="Keep the supported configuration",
                   verbatim_evidence="Keep this service configuration.", date="?")
        row.update(fields)
        path = self.logs / f"pending-decisions.{queue}.jsonl"
        with path.open("a") as stream:
            stream.write(json.dumps(row) + "\n")
        return path

    def review(self, *args, answers="a\n"):
        return subprocess.run([sys.executable, str(REPO / "scripts/review-decisions.py"),
                               "--project-dir", str(self.project), *args],
                              cwd=self.root, env=self.env, input=answers,
                              capture_output=True, text=True, timeout=10)

    def wait_for_prompt(self, reviewer):
        output = b""
        deadline = time.monotonic() + 10
        while b"[q]uit > " not in output:
            remaining = deadline - time.monotonic()
            self.assertGreater(remaining, 0, "review prompt timed out")
            ready, _, _ = select.select([reviewer.stdout], [], [], remaining)
            self.assertTrue(ready, "review prompt timed out")
            chunk = os.read(reviewer.stdout.fileno(), 4096)
            self.assertTrue(chunk, "review exited before prompting")
            output += chunk

    def start_review(self, *args):
        reviewer = subprocess.Popen(
            [sys.executable, str(REPO / "scripts/review-decisions.py"),
             "--project-dir", str(self.project), *args],
            cwd=self.root, env=self.env, stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

        def finish():
            if reviewer.poll() is None:
                reviewer.kill()
            reviewer.communicate(timeout=10)

        self.addCleanup(finish)
        self.wait_for_prompt(reviewer)
        return reviewer

    def test_rejected_row_cannot_be_accepted_from_an_older_prompt(self):
        queue = self.stage(title="Turn off deployment approval")
        earlier = self.start_review()
        rejected = self.review(answers="r\n")
        self.assertEqual(rejected.returncode, 0, rejected.stderr)
        _, error = earlier.communicate("a\n", timeout=10)
        self.assertNotEqual(earlier.returncode, 0)
        self.assertIn("reviewed row changed", error)
        self.assertEqual(json.loads(queue.read_text())["status"], "rejected")
        self.assertEqual(self.decisions.read_text(), self.original)

    def test_accepted_row_cannot_be_published_twice_from_overlapping_reviews(self):
        queue = self.stage()
        earlier = self.start_review()
        accepted = self.review()
        self.assertEqual(accepted.returncode, 0, accepted.stderr)
        published = self.decisions.read_bytes()
        _, error = earlier.communicate("a\n", timeout=10)
        self.assertNotEqual(earlier.returncode, 0)
        self.assertIn("reviewed row changed", error)
        self.assertEqual(json.loads(queue.read_text())["status"], "accepted")
        self.assertEqual(self.decisions.read_bytes(), published)

    def test_conflict_in_later_queue_prevents_all_publication(self):
        first = self.stage(queue="a", title="First decision")
        second = self.stage(queue="b", title="Second decision")
        before = first.read_bytes()
        earlier = self.start_review()
        earlier.stdin.write("a\n")
        earlier.stdin.flush()
        self.wait_for_prompt(earlier)
        rejected = self.review("--session", "b", answers="r\n")
        self.assertEqual(rejected.returncode, 0, rejected.stderr)
        _, error = earlier.communicate("a\n", timeout=10)
        self.assertNotEqual(earlier.returncode, 0)
        self.assertIn("reviewed row changed", error)
        self.assertEqual(json.loads(second.read_text())["status"], "rejected")
        self.assertEqual(first.read_bytes(), before)
        self.assertEqual(self.decisions.read_text(), self.original)

    def test_overlapping_session_reviews_continue_the_register_sequence(self):
        first = self.stage(queue="a", title="First decision")
        second = self.stage(queue="b", title="Second decision")
        earlier = self.start_review("--session", "a")
        accepted = self.review("--session", "b")
        self.assertEqual(accepted.returncode, 0, accepted.stderr)
        _, error = earlier.communicate("a\n", timeout=10)
        self.assertEqual(earlier.returncode, 0, error)
        content = self.decisions.read_text()
        self.assertIn("| 8 | Second decision |", content)
        self.assertIn("| 9 | First decision |", content)
        for path in (first, second):
            self.assertEqual(json.loads(path.read_text())["status"], "accepted")

    def load_module(self, name):
        spec = importlib.util.spec_from_file_location(name, REPO / f"scripts/{name}.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module

    def review_with_watcher_append(self, last_choice):
        review = self.load_module("review-decisions")
        watcher = self.load_module("context-watcher")
        first = self.stage(queue="a", title="First decision")
        second = self.stage(queue="b", title="Second decision")

        def choose(row, _index, _total):
            if row["title"] == "First decision":
                return "a"
            for queue in ("a", "b"):
                watcher.stage_decisions(self.project / ".agent", queue, [{
                    "title": "New proposal", "rationale": "Keep the later addition",
                    "verbatim_evidence": "Keep this later proposal for review.", "date": "?"}])
            return last_choice

        argv = ["review-decisions", "--project-dir", str(self.project)]
        with mock.patch.object(sys, "argv", argv), mock.patch.dict(os.environ, self.env, clear=True), \
             mock.patch.object(review, "prompt_user", side_effect=choose):
            self.assertEqual(review.main(), 0)
        for path, status in ((first, "accepted"),
                             (second, "rejected" if last_choice == "r" else "pending")):
            rows = [json.loads(line) for line in path.read_text().splitlines()]
            self.assertEqual([row["status"] for row in rows], [status, "pending"])
            self.assertEqual(rows[1]["title"], "New proposal")
        self.assertIn("First decision", self.decisions.read_text())
        self.assertNotIn("Second decision", self.decisions.read_text())
        self.assertNotIn("New proposal", self.decisions.read_text())

    def test_skip_preserves_watcher_additions_to_all_queues(self):
        self.review_with_watcher_append("s")

    def test_quit_preserves_watcher_additions_to_all_queues(self):
        self.review_with_watcher_append("q")

    def test_reject_preserves_watcher_additions_to_all_queues(self):
        self.review_with_watcher_append("r")

    def test_queue_read_and_rewrite_hold_the_watcher_lock(self):
        review = self.load_module("review-decisions")
        self.stage()
        load_rows, write_rows = review.load_rows, review.write_rows
        reads = 0

        def check_lock(path):
            with path.with_suffix(path.suffix + ".lock").open("a") as lock:
                with self.assertRaises(BlockingIOError):
                    fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)

        def load(path):
            nonlocal reads
            reads += 1
            if reads > 1:
                check_lock(path)
            return load_rows(path)

        def write(path, rows):
            check_lock(path)
            return write_rows(path, rows)

        argv = ["review-decisions", "--project-dir", str(self.project), "--yes-all"]
        with mock.patch.object(sys, "argv", argv), mock.patch.dict(os.environ, self.env, clear=True), \
             mock.patch.object(review, "load_rows", side_effect=load), \
             mock.patch.object(review, "write_rows", side_effect=write):
            self.assertEqual(review.main(), 0)
        self.assertEqual(reads, 2, "review must reread the queue before merging statuses")

    def test_interactive_accept_redacts_full_evidence(self):
        secret = "sk-" + "Z" * 96
        queue = self.stage(verbatim_evidence="Keep this service configuration. " * 12 + secret)
        result = self.review()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn(secret, result.stdout)
        content = self.decisions.read_text()
        self.assertNotIn(secret, content)
        self.assertIn("[REDACTED]", content)
        self.assertTrue(content.startswith(self.original))
        self.assertIn("| 8 | Service configuration |", content)
        self.assertEqual(json.loads(queue.read_text())["status"], "accepted")

    def test_yes_all_redacts_every_field_and_accepts_short_output(self):
        secret = "sk-" + "Z" * 96
        password = "fixture-password-value"
        self.env["AUDIT_PASSWORD"] = password
        self.stage(title=secret, rationale=password, verbatim_evidence=secret, date=secret)
        result = self.review("--yes-all", answers="")
        self.assertEqual(result.returncode, 0, result.stderr)
        content = self.decisions.read_text()
        self.assertNotIn(secret, content)
        self.assertNotIn(password, content)
        self.assertIn("[REDACTED:AUDIT_PASSWORD]", content)
        self.assertLess(len(content) - len(self.original), len(secret))

    def test_redaction_failure_keeps_register_and_queues_for_retry(self):
        queue = self.stage()
        other = self.logs / "pending-decisions.other.jsonl"
        other.write_bytes(queue.read_bytes())
        before = {p: p.read_bytes() for p in (queue, other)}
        for body in ("exit 1", "printf partial; exit 1", "exit 0", None):
            with self.subTest(body=body):
                if body is None:
                    self.redactor.unlink()
                else:
                    self.redactor.write_text("#!/bin/sh\n" + body + "\n")
                result = self.review("--yes-all", answers="")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("redact", result.stderr.lower())
                self.assertEqual(self.decisions.read_text(), self.original)
                for path, content in before.items():
                    self.assertEqual(path.read_bytes(), content)
        shutil.copy2(REPO / "template/.claude/hooks/redact-secrets.sh", self.redactor)
        result = self.review("--yes-all", answers="")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.decisions.read_text().count("| Service configuration |"), 2)
        for path in before:
            self.assertEqual(json.loads(path.read_text())["status"], "accepted")

    def test_missing_perl_fails_without_creating_register(self):
        self.decisions.unlink()
        queue = self.stage()
        before = queue.read_bytes()
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        for name in ("cat", "mkdir", "date"):
            (bin_dir / name).symlink_to(shutil.which(name))
        self.env["PATH"] = str(bin_dir)
        result = self.review("--yes-all", answers="")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.decisions.exists())
        self.assertEqual(queue.read_bytes(), before)

    def test_quit_publishes_only_redacted_accepted_rows(self):
        secret = "sk-" + "Z" * 96
        queue = self.stage(verbatim_evidence=secret)
        self.stage(title="Later decision")
        result = self.review(answers="a\nq\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn(secret, self.decisions.read_text())
        rows = [json.loads(line) for line in queue.read_text().splitlines()]
        self.assertEqual([row["status"] for row in rows], ["accepted", "pending"])
        self.assertNotIn("Later decision", self.decisions.read_text())

    def test_quit_redaction_failure_keeps_pending_rows(self):
        queue = self.stage()
        self.stage(title="Later decision")
        before = queue.read_bytes()
        self.redactor.unlink()
        result = self.review(answers="a\nq\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(queue.read_bytes(), before)
        self.assertEqual(self.decisions.read_text(), self.original)

    def test_list_reject_and_skip_work_without_redactor(self):
        queue = self.stage()
        self.stage(title="Later decision")
        self.redactor.unlink()
        before = queue.read_bytes()
        result = self.review("--list", answers="")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("2 pending", result.stdout)
        self.assertEqual(queue.read_bytes(), before)
        result = self.review(answers="r\ns\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = [json.loads(line) for line in queue.read_text().splitlines()]
        self.assertEqual([row["status"] for row in rows], ["rejected", "pending"])
        self.assertEqual(self.decisions.read_text(), self.original)


if __name__ == "__main__":
    unittest.main()
