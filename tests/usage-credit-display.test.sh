#!/usr/bin/env bash
# Local synthetic ledgers and usage histories only.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
python3 - "$REPO" <<'PY'
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO = Path(sys.argv.pop())
NOW = 3000000000
RESET = NOW + 48 * 3600
BASE = b"claude|40|0.333|56|39|1.15|elapsed-window|56|55|2|27.5|estimate|fresh||missing\n"


class CreditDisplay(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="usage-credit-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.ledger = self.root / "ledger"
        self.usage = self.root / "usage.jsonl"
        self.env = {k: v for k, v in os.environ.items()
                    if not k.startswith(("MEGAVIBE_", "TICK_", "STUB_"))}
        self.env.update(HOME=str(self.root), MEGAVIBE_HOME=str(self.root / "mv"),
                        CLAUDE_CONFIG_DIR=str(self.root / "claude"),
                        MEGAVIBE_QUOTA_DIR=str(self.ledger), MEGAVIBE_NOW=str(NOW),
                        MEGAVIBE_USAGE_FILE=str(self.usage),
                        MEGAVIBE_USAGE_STATE=str(self.root / "route.json"),
                        MEGAVIBE_CODEX_HOME=str(self.root / "codex"),
                        MEGAVIBE_CODEX_STATE=str(self.root / "codex-route.json"),
                        MEGAVIBE_USER_SETTINGS=str(self.root / "settings.json"))
        self.rows = [dict(t=NOW-h*3600, sid="fixture-session", sd=dict(p=p, r=RESET))
                     for h, p in ((30, 10), (25, 16), (7, 34), (6, 34), (2, 38), (0, 40))]
        self.write_rows()
        tripwires = self.root / "bin"
        tripwires.mkdir()
        for command in ("codex", "claude", "curl", "wget", "gh", "osascript", "notify-send"):
            path = tripwires / command
            path.write_text('#!/bin/sh\necho called >> "$HOME/tripwire"\nexit 99\n')
            path.chmod(0o755)
        self.env["PATH"] = str(tripwires) + os.pathsep + os.environ["PATH"]

    def tearDown(self):
        self.assertFalse((self.root / "tripwire").exists(), "unexpected external command")

    def write_rows(self):
        self.usage.write_text("".join(json.dumps(row) + "\n" for row in self.rows))

    def record(self, kind, **fields):
        self.ledger.mkdir(exist_ok=True)
        data = json.dumps(dict(version=1, kind=kind, **fields), sort_keys=True, separators=(",", ":")).encode()
        path = self.ledger / (hashlib.sha256(data).hexdigest() + ".json")
        path.write_bytes(data + b"\n")
        return path

    def credit(self, name="first", hours=2, provider="claude", window="weekly"):
        return self.record("credit", id=name, expires_at=NOW + int(hours * 3600), provider=provider, window=window)

    def write_codex(self):
        directory = self.root / "codex/sessions/local"
        directory.mkdir(parents=True, exist_ok=True)
        rows = [dict(timestamp=dt.datetime.fromtimestamp(r["t"], dt.timezone.utc).isoformat().replace("+00:00", "Z"),
                     payload=dict(rate_limits=dict(primary=dict(window_minutes=10080, used_percent=r["sd"]["p"], resets_at=RESET))))
                for r in self.rows]
        (directory / "rollout-fixture.jsonl").write_text("".join(json.dumps(r)+"\n" for r in rows))

    def run_route(self, mode="forecast", provider="claude", display=True):
        args = ["bash", str(REPO / "scripts/usage-route.sh"), mode, "--peek"]
        if display:
            args.append("--credit-display")
        result = subprocess.run(args, env=dict(self.env, MEGAVIBE_ROUTER_PROVIDER=provider),
                                capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, b"")
        return result.stdout

    def snapshot(self):
        return {str(p.relative_to(self.root)): p.read_bytes()
                for p in self.root.rglob("*") if p.is_file()}

    def test_absent_state_exact_bytes(self):
        self.write_codex()
        before = self.snapshot()
        for provider in ("claude", "codex"):
            for mode, output in {
                "forecast": BASE,
                "sprint": b"claude|-|48.0|40|||||outside|\n",
                "status": b"normal|40|56|172800|0|7d 40% used, resets in 2d\n",
                "pace": b"claude|40|71.429|56|24|88|2\n",
            }.items():
                with self.subTest(provider=provider, mode=mode):
                    self.assertEqual(self.run_route(mode, provider), output.replace(b"claude", provider.encode()))
            # equal budgets on both sides: the pick names a side (Claude on an exact tie), never "-"
            with self.subTest(provider=provider, mode="balance"):
                self.assertTrue(self.run_route("balance", provider).startswith(b"claude|usage balance: "))
        self.assertEqual(self.snapshot(), before)

    def test_each_provider_uses_own_credit_and_weekly_reset(self):
        self.write_codex()
        self.credit(hours=1)
        self.assertEqual(self.run_route(provider="codex"), BASE.replace(b"claude", b"codex"))
        self.credit("second", hours=2, provider="codex")
        before = self.snapshot()
        for provider, hours, projection in (("claude", 1, 40.3), ("codex", 2, 40.7)):
            with self.subTest(provider=provider):
                raw, text = self.run_route(provider=provider).decode().splitlines()
                self.assertEqual(raw + "\n", BASE.decode().replace("claude", provider))
                self.assertTrue(text.startswith(provider.capitalize() + " credit-deadline forecast:"))
                self.assertIn(f"~{projection}% by ", text)
                self.assertIn(f"(in {hours:.1f} h) at 0.333 pts/h", text)
                self.assertIn("99% point in 177.2 h (after credit deadline and week end)", text)
                stamp = dt.datetime.fromtimestamp(NOW + hours * 3600, dt.timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")
                self.assertIn(stamp, text)
        self.assertEqual(self.snapshot(), before)
        # A Codex reset before its credit must not borrow Claude's later reset.
        path = self.root / "codex/sessions/local/rollout-fixture.jsonl"
        path.write_text(path.read_text().replace(str(RESET), str(NOW + 3600)))
        self.assertEqual(len(self.run_route(provider="codex").splitlines()), 1)
        self.assertEqual(len(self.run_route().splitlines()), 2)

    def test_expired_dismissed_wrong_scope_and_later_credits_ignored(self):
        self.write_codex()
        for provider in ("claude", "codex"):
            self.credit(provider + "-expired", hours=-1, provider=provider)
            self.credit(provider + "-now", hours=0, provider=provider)
            self.credit(provider + "-later", hours=49, provider=provider)
            self.credit(provider + "-boundary", hours=48, provider=provider)
            self.credit(provider + "-short", hours=1, provider=provider, window="five-hour")
            self.credit(provider + "-dismissed", hours=1, provider=provider)
            self.record("done", id=provider + "-dismissed")
            self.assertEqual(self.run_route(provider=provider), BASE.replace(b"claude", provider.encode()))

    def test_soonest_available_credit_wins_for_both_providers(self):
        self.write_codex()
        for provider in ("claude", "codex"):
            self.credit(provider + "-later", hours=4, provider=provider)
            self.credit(provider + "-sooner", hours=1, provider=provider)
            # Reminder receipts do not dismiss a credit.
            self.record("receipt", id=provider + "-sooner", reason="pressure")
            text = self.run_route(provider=provider).decode()
            self.assertIn("forecast: ~40.3% by ", text)
            self.assertIn("(in 1.0 h)", text)
            self.assertEqual(len(text.splitlines()), 2)

    def test_credit_never_changes_machine_forecast_or_decisions(self):
        self.write_codex()
        modes = ("forecast", "status", "status-pace", "pace", "sprint", "sprint-advice", "balance", "band", "claude", "codex")
        expected = {(p, m): self.run_route(m, p, display=False)
                    for p in ("claude", "codex") for m in modes}
        for provider in ("claude", "codex"):
            self.credit(provider, provider=provider)
        for (provider, mode), output in expected.items():
            with self.subTest(provider=provider, mode=mode):
                self.assertEqual(self.run_route(mode, provider, display=False), output)
                if mode != "forecast":
                    self.assertEqual(self.run_route(mode, provider), output)

    def test_malformed_state_suppresses_extra_line_without_writes(self):
        self.write_codex()
        self.credit()
        self.credit("second", provider="codex")
        broken = self.ledger / "broken.json"
        for data in (b"{", b"[]", b'{"version":1,"kind":"credit","id":[]}'):
            broken.write_bytes(data)
            before = self.snapshot()
            for provider in ("claude", "codex"):
                self.assertEqual(self.run_route(provider=provider), BASE.replace(b"claude", provider.encode()))
            self.assertEqual(self.snapshot(), before)

    def test_empty_ledger_default_location_and_tilde(self):
        self.ledger.mkdir()
        self.assertEqual(self.run_route(), BASE)
        self.env.pop("MEGAVIBE_QUOTA_DIR")
        self.ledger = self.root / "mv/personal/quota-resets"
        self.ledger.parent.mkdir(parents=True)
        self.credit()
        self.assertIn(b"credit-deadline forecast: ~40.7%", self.run_route())
        self.env["MEGAVIBE_QUOTA_DIR"] = "~/mv/personal/quota-resets"
        self.assertIn(b"credit-deadline forecast: ~40.7%", self.run_route())

    def test_absent_state_does_not_require_python(self):
        stub = self.root / "bin/python3"
        stub.write_text('#!/bin/sh\necho called >> "$HOME/tripwire"\nexit 99\n')
        stub.chmod(0o755)
        self.assertEqual(self.run_route(), BASE)

    def test_zero_pace_and_already_at_99(self):
        self.credit()
        for used, expected in ((0, b"not reached at current pace"), (99, b"already reached")):
            for row in self.rows:
                row["sd"]["p"] = used
            self.write_rows()
            self.write_codex()
            if used == 0:
                self.credit("second", provider="codex")
            for provider in ("claude", "codex"):
                self.assertIn(b"99% point " + expected, self.run_route(provider=provider))

    def test_99_point_before_deadline_and_between_deadline_and_week_end(self):
        self.credit(hours=3)
        for extra, expected in ((58, b"99% point in 1.2 h\n"),
                                (57, b"99% point in 2.5 h\n"),
                                (56, b"99% point in 3.8 h (after credit deadline)")):
            self.rows = [dict(t=NOW-h*3600, sid="fixture-session", sd=dict(p=p+extra, r=RESET))
                         for h, p in ((30, 10), (25, 16), (7, 34), (6, 34), (2, 38), (0, 40))]
            self.write_rows()
            self.assertIn(expected, self.run_route())

    def test_stale_forecast_unknown_and_missing_usage_quiet(self):
        self.credit()
        self.rows = self.rows[:-2]
        self.rows[-1]["t"] -= 1
        self.write_rows()
        text = self.run_route()
        self.assertTrue(text.startswith(b"claude|34||||||||||unavailable|unavailable||missing\n"))
        self.assertIn(b"credit-deadline forecast: unknown", text)
        self.assertIn(b"99% point unknown", text)
        self.usage.unlink()
        self.assertEqual(self.run_route(), b"claude|||||||||||unavailable|unavailable||missing\n")

    def test_installed_forecast_command(self):
        install = self.root / "mv"
        scripts = install / "scripts"
        scripts.mkdir(parents=True)
        shutil.copy2(REPO / "megavibe", install / "megavibe")
        for name in ("usage-route.sh", "quota-resets.sh", "quota-resets.py"):
            shutil.copy2(REPO / "scripts" / name, scripts / name)
        self.write_codex()
        def launch():
            result = subprocess.run(["bash", str(install / "megavibe"), "usage", "forecast"],
                                    cwd=self.root, env=self.env, capture_output=True, timeout=15)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stderr, b"")
            return result.stdout
        base = BASE + BASE.replace(b"claude", b"codex")
        self.assertEqual(launch(), base)
        self.credit()
        self.credit("second", provider="codex")
        output = launch().splitlines(keepends=True)
        self.assertEqual(output[0] + output[2], base)
        self.assertTrue(output[1].startswith(b"Claude credit-deadline forecast:"))
        self.assertTrue(output[3].startswith(b"Codex credit-deadline forecast:"))


unittest.main(verbosity=2)
PY
