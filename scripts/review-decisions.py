#!/usr/bin/env python3
"""
Megavibe — review staged decisions from the context-watcher.

The watcher stages decisions (the high-stakes category — durable, propagates
everywhere) instead of auto-applying them. This walks the staging file(s),
shows each candidate + its verbatim evidence, and either appends accepted
ones to .agent/DECISIONS.md or marks them rejected.

Usage:
  scripts/review-decisions.py                              # walk all sessions, current project
  scripts/review-decisions.py --session SID                # one session only
  scripts/review-decisions.py --project-dir /path/to/proj  # off the current cwd
  scripts/review-decisions.py --list                       # non-interactive, just show counts
  scripts/review-decisions.py --yes-all                    # accept everything (use sparingly)
"""

from __future__ import annotations

import argparse
import fcntl
import json
import os
import subprocess
import sys
from contextlib import ExitStack
from datetime import datetime, timezone
from pathlib import Path


def find_pending_files(agent_dir: Path, session: str | None) -> list[Path]:
    logs = agent_dir / "LOGS"
    if not logs.exists():
        return []
    pattern = f"pending-decisions.{session}.jsonl" if session else "pending-decisions.*.jsonl"
    return sorted(logs.glob(pattern))


def load_rows(p: Path) -> list[dict]:
    rows: list[dict] = []
    if not p.exists():
        return rows
    for line in p.read_text().splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            rows.append(json.loads(line))
        except json.JSONDecodeError:
            continue
    return rows


def write_rows(p: Path, rows: list[dict]) -> None:
    """Atomic full-file rewrite (cheap — these files stay small)."""
    tmp = p.with_suffix(p.suffix + ".tmp")
    tmp.write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows))
    tmp.replace(p)


def next_decision_number(decisions_path: Path) -> int:
    """Find the highest existing decision row number in DECISIONS.md so we
    continue the sequence rather than colliding."""
    if not decisions_path.exists():
        return 1
    highest = 0
    for line in decisions_path.read_text().splitlines():
        # rows look like:  | 92 | ... | YYYY-MM-DD |
        if not line.startswith("|"):
            continue
        parts = [p.strip() for p in line.split("|")]
        if len(parts) >= 2 and parts[1].isdigit():
            highest = max(highest, int(parts[1]))
    return highest + 1


def render_decision_row(num: int, row: dict) -> str:
    title = row.get("title", "?")
    rationale = row.get("rationale", "?").replace("\n", " ")
    evidence = (row.get("verbatim_evidence", "") or "").replace("\n", " ")
    date = row.get("date", "?")
    # Match the existing DECISIONS.md table format
    return f"| {num} | {title} | {rationale} Evidence: \"{evidence}\" | {date} |\n"


def prompt_user(row: dict, idx: int, total: int) -> str:
    print(f"\n────────  decision {idx}/{total}  ────────")
    print(f"  title:     {row.get('title','?')}")
    print(f"  date:      {row.get('date','?')}")
    print(f"  rationale: {row.get('rationale','?')}")
    print(f"  evidence:  \"{(row.get('verbatim_evidence','') or '')[:300]}\"")
    print(f"  staged:    {row.get('staged_at','?')}  session={row.get('session_id','?')}")
    while True:
        choice = input("  [a]ccept / [r]eject / [s]kip / [q]uit > ").strip().lower()
        if choice in ("a", "r", "s", "q"):
            return choice
        print("  (enter a, r, s, or q)")


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--project-dir", type=Path, default=Path.cwd())
    p.add_argument("--session", help="Limit to a specific session ID")
    p.add_argument("--list", action="store_true",
                   help="Just count pending decisions per session, don't review")
    p.add_argument("--yes-all", action="store_true",
                   help="Accept everything without prompting (skip the gate — use with caution)")
    args = p.parse_args()

    agent_dir = args.project_dir / ".agent"
    decisions_md = agent_dir / "DECISIONS.md"

    files = find_pending_files(agent_dir, args.session)
    if not files:
        print(f"No pending decisions in {agent_dir / 'LOGS'} "
              + (f"for session {args.session}" if args.session else ""))
        return 0

    if args.list:
        for f in files:
            pending = [r for r in load_rows(f) if r.get("status") == "pending"]
            print(f"  {f.name}: {len(pending)} pending")
        return 0

    accepted_rows: list[dict] = []
    reviewed_files: dict[Path, list[tuple[int, dict, dict]]] = {}
    counts = {"accepted": 0, "rejected": 0, "skipped": 0}

    for f in files:
        rows = load_rows(f)
        pending_idx = [i for i, r in enumerate(rows) if r.get("status") == "pending"]
        if not pending_idx:
            continue
        reviewed_files[f] = []

        for n, i in enumerate(pending_idx, 1):
            row = rows[i]
            if args.yes_all:
                choice = "a"
            else:
                choice = prompt_user(row, n, len(pending_idx))

            if choice == "q":
                return _finish_review(decisions_md, accepted_rows, reviewed_files, counts)
            elif choice == "a":
                accepted_rows.append(row)
                reviewed_files[f].append((i, row, {
                    "status": "accepted", "reviewed_at": datetime.now(timezone.utc).isoformat()}))
                counts["accepted"] += 1
            elif choice == "r":
                reviewed_files[f].append((i, row, {
                    "status": "rejected", "reviewed_at": datetime.now(timezone.utc).isoformat()}))
                counts["rejected"] += 1
            else:  # s = skip — leave as pending
                counts["skipped"] += 1

    return _finish_review(decisions_md, accepted_rows, reviewed_files, counts)


def _finish_review(decisions_md: Path, accepted_rows: list[dict],
                   reviewed_files: dict[Path, list[tuple[int, dict, dict]]], counts: dict) -> int:
    try:
        # Validate every reviewed queue before publishing anything. Keep the
        # watcher locks through publication, ordered to avoid review deadlocks.
        with ExitStack() as locks:
            updated_queues = []
            for path, changes in sorted(reviewed_files.items()):
                if not changes:
                    continue
                lock = locks.enter_context(path.with_suffix(path.suffix + ".lock").open("a"))
                fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
                rows = load_rows(path)
                for index, original, update in changes:
                    if index >= len(rows) or rows[index] != original:
                        raise RuntimeError(f"reviewed row changed in {path}; queue left unchanged")
                    rows[index].update(update)
                updated_queues.append((path, rows))
            # Keep the queues retryable until redacted decisions have been saved.
            if accepted_rows:
                _flush_accepted(decisions_md, accepted_rows)
            for path, rows in updated_queues:
                write_rows(path, rows)
    except (OSError, RuntimeError) as exc:
        print(f"review-decisions: {exc}", file=sys.stderr)
        return 1
    _summary(counts)
    return 0


def _flush_accepted(decisions_md: Path, rows: list[dict]) -> None:
    hook = decisions_md.parent.parent / ".claude/hooks/redact-secrets.sh"
    if not os.access(hook, os.X_OK):
        raise RuntimeError("memory redactor is unavailable; accepted decisions were not saved")
    decisions_md.parent.mkdir(parents=True, exist_ok=True)
    with decisions_md.with_suffix(decisions_md.suffix + ".lock").open("a") as lock:
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        next_num = next_decision_number(decisions_md)
        blocks = [render_decision_row(next_num + i, row) for i, row in enumerate(rows)]
        try:
            result = subprocess.run([str(hook), "--strict"],
                                    input=("\n" + "".join(blocks)).encode("utf-8"),
                                    capture_output=True, timeout=20)
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise RuntimeError("memory redaction failed; accepted decisions were not saved") from exc
        if result.returncode != 0 or not result.stdout:
            raise RuntimeError("memory redaction failed; accepted decisions were not saved")
        with decisions_md.open("a", encoding="utf-8") as f:
            f.write(result.stdout.decode("utf-8", errors="replace"))
    print(f"\n  appended {len(rows)} row(s) → {decisions_md}")


def _summary(counts: dict) -> None:
    print(f"\n  accepted={counts['accepted']}  rejected={counts['rejected']}  skipped={counts['skipped']}")


if __name__ == "__main__":
    raise SystemExit(main())
