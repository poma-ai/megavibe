#!/usr/bin/env python3
"""
Megavibe context-watcher — long-running daemon that keeps .agent/ files fresh
from a live Claude Code transcript, with NO in-session token tax.

Lifecycle: one process per Claude session. Spawned by on-session-start.sh
into a named tmux session ('mvw-<sid12>'); cleaned up by on-session-end.sh.

Loop (every --interval seconds, default 300):
  1. Read new turns from --transcript past .agent/LOGS/.flush-cursor.<sid>.
  2. If fewer than --min-new-turns, skip.
  3. Send the slice + existing .agent/ files to a backend (Codex; or, on a machine without Codex, capped Gemini via gemini-review.sh).
  4. Parse the JSON envelope. Substring-validate every verbatim_evidence
     against the slice. Lessons additionally require user-role evidence.
  5. Auto-apply narrative/lessons/tasks_patch under flock.
  6. Stage decisions to .agent/LOGS/pending-decisions.<sid>.jsonl —
     human gates these via scripts/review-decisions.py.
  7. Advance cursor atomically (write tmpfile, rename).

SIGTERM does one last flush then exits clean.

Operational notes:
  - The daemon writes to .agent/ files OUTSIDE the Claude session, so it
    does not trigger PostToolUse hooks. But its writes DO bump file mtimes,
    which log-tool-event.sh notices and uses to reset the stale-context
    counter — exactly the intended side-effect.
  - Pure subscription path is best-effort: if all backends fail, the cycle
    is logged and skipped. The watcher never blocks the user.
  - Multi-session: concurrent watchers on the same project use flock on
    .agent/<FILE>.lock to serialize append-to-shared-files.

Usage:
  scripts/context-watcher.py \\
    --session-id <SID> \\
    --project-dir <PROJ> \\
    --transcript ~/.claude/projects/<slug>/<sid>.jsonl \\
    [--interval 300] [--min-new-turns 10] [--max-turns 200]
    [--once] [--backend gemini|codex|auto]
"""

from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import os
import re
import signal
import socket
import subprocess
import sys
import time
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

# ---------- transcript slice + role extraction (shared with the spike) ------

def load_transcript_slice(path: Path, cursor: int, max_turns: int) -> tuple[list[dict], int]:
    turns: list[dict] = []
    new_cursor = cursor
    if not path.exists():
        return [], cursor
    with path.open() as f:
        for i, line in enumerate(f):
            if i < cursor:
                continue
            line = line.strip()
            if not line:
                new_cursor = i + 1
                continue
            try:
                obj = json.loads(line)
            except json.JSONDecodeError:
                new_cursor = i + 1
                continue
            turns.append(obj)
            new_cursor = i + 1
            if len(turns) >= max_turns:
                break
    return turns, new_cursor


def slice_date_range(turns: list[dict]) -> tuple[str, str]:
    stamps: list[str] = []
    for t in turns:
        ts = t.get("timestamp") or (t.get("message") or {}).get("timestamp")
        if isinstance(ts, str) and len(ts) >= 10:
            stamps.append(ts[:10])
    if not stamps:
        today = datetime.now(timezone.utc).date().isoformat()
        return today, today
    return stamps[0], stamps[-1]


def compact_turn(t: dict) -> dict | None:
    typ = t.get("type")
    if typ not in ("user", "assistant"):
        return None
    msg = t.get("message") or {}
    role = msg.get("role") or typ
    content = msg.get("content")
    pieces: list[str] = []
    if isinstance(content, str):
        pieces.append(content[:4000])
    elif isinstance(content, list):
        for c in content:
            if not isinstance(c, dict):
                continue
            ctype = c.get("type")
            if ctype == "text":
                pieces.append(c.get("text", "")[:4000])
            elif ctype == "thinking":
                pieces.append(f"[thinking] {c.get('thinking','')[:2000]}")
            elif ctype == "tool_use":
                name = c.get("name", "?")
                inp = json.dumps(c.get("input", {}))[:500]
                pieces.append(f"[tool_use:{name}] {inp}")
            elif ctype == "tool_result":
                out = c.get("content", "")
                if isinstance(out, list):
                    out = " ".join(
                        x.get("text", "") if isinstance(x, dict) else str(x)
                        for x in out
                    )
                pieces.append(f"[tool_result] {str(out)[:1500]}")
    if not pieces:
        return None
    return {"role": role, "text": "\n".join(pieces)}


# ---------- prompt + validation (mirrors the spike v3) ---------------------

def read_tail(path: Path, max_chars: int = 8000) -> str:
    if not path.exists():
        return f"(no {path.name})"
    try:
        data = path.read_text()
        return data if len(data) <= max_chars else data[-max_chars:]
    except OSError:
        return f"(unreadable {path.name})"


PROMPT_TEMPLATE = """You are the context watcher for a Claude Code session. You read raw transcript turns and emit ONLY a JSON envelope describing what should be appended to durable project context files.

**ABSOLUTE RULE: every extracted item must include `verbatim_evidence` — an EXACT substring (>=20 chars) lifted from the transcript slice below. No paraphrasing. No inference from existing context files. If you cannot quote it from the NEW SLICE, do not extract it.**

Items without valid evidence are dropped by an automated post-check.

## Existing project files (for de-duplication ONLY — never quote or extract from these)

### Tail of FULL_CONTEXT.md
{full_ctx}

### DECISIONS.md
{decisions}

### LESSONS.md
{lessons}

### TASKS.md
{tasks}

## NEW transcript slice (the ONLY source of truth for extraction)

Slice spans dates: {date_first} → {date_last}

{turns}

## Output

Emit a single JSON object — no prose before or after, no markdown fences. Schema:

{{
  "narrative": "string | null  // 1-3 sentence factual recap. null if nothing notable.",
  "decisions": [
    {{
      "title":             "short title",
      "rationale":         "1-2 sentences with the WHY",
      "date":              "YYYY-MM-DD  // from slice, use {date_last} if unsure",
      "verbatim_evidence": "exact >=20-char substring from the slice that demonstrates the decision was made"
    }}
  ],
  "lessons": [
    {{
      "pattern":           "short rule",
      "context":           "1 sentence on when/why it applies",
      "verbatim_evidence": "exact >=20-char substring from a USER correction/confirmation"
    }}
  ],
  "tasks_patch": {{
    "add":           [ {{ "name": "...", "files": "...", "verify": "...", "verbatim_evidence": "..." }} ],
    "update_status": [ {{ "match": "substring of existing task in TASKS.md above", "to": "done|in-progress|blocked", "verbatim_evidence": "..." }} ],
    "comments":      [ {{ "match": "substring of existing task in TASKS.md above", "comment": "1 line", "verbatim_evidence": "..." }} ]
  }}
}}

What counts:
- **Decision**: explicit verbal choice — USER said "let's do X / go with X / not Y, X" OR assistant proposed X and the user agreed. Implementation patterns the assistant inferred do NOT count.
- **Lesson**: the user explicitly CORRECTED something OR explicitly CONFIRMED a non-obvious choice. Generic best practices do NOT count.
- **Task add**: the user explicitly opened a new task / asked for new work.
- **Task status change**: a task already in TASKS.md was reported done / blocked / etc. in the slice.

Empty arrays are GOOD. `null` narrative is GOOD. Pad nothing.
"""


def build_prompt(turns: list[dict], agent_dir: Path) -> tuple[str, str, str]:
    compact = [c for c in (compact_turn(t) for t in turns) if c]
    turns_blob = "\n\n".join(f"### {c['role']}\n{c['text']}" for c in compact)
    user_blob = "\n\n".join(c["text"] for c in compact if c["role"] == "user")
    if len(turns_blob) > 120_000:
        turns_blob = turns_blob[-120_000:]
    date_first, date_last = slice_date_range(turns)
    prompt = PROMPT_TEMPLATE.format(
        full_ctx=read_tail(agent_dir / "FULL_CONTEXT.md", 6000),
        decisions=read_tail(agent_dir / "DECISIONS.md", 4000),
        lessons=read_tail(agent_dir / "LESSONS.md", 3000),
        tasks=read_tail(agent_dir / "TASKS.md", 3000),
        turns=turns_blob,
        date_first=date_first,
        date_last=date_last,
    )
    return prompt, turns_blob, user_blob


_WS_RE = re.compile(r"\s+")
def _norm_ws(s: str) -> str:
    return _WS_RE.sub(" ", s).strip()


def validate_evidence(env: dict, slice_text: str, user_text: str,
                      min_chars: int = 20) -> tuple[dict, list[str]]:
    norm_slice = _norm_ws(slice_text)
    norm_user = _norm_ws(user_text)
    dropped: list[str] = []

    def keep(item: dict, label: str, require_user: bool = False) -> bool:
        ev = item.get("verbatim_evidence", "") or ""
        if not isinstance(ev, str) or len(ev.strip()) < min_chars:
            dropped.append(f"{label}: evidence missing/short ({len(ev)} chars)")
            return False
        nev = _norm_ws(ev)
        if nev not in norm_slice:
            dropped.append(f"{label}: evidence not in slice")
            return False
        if require_user and nev not in norm_user:
            dropped.append(f"{label}: evidence not from user-role turn")
            return False
        return True

    out = dict(env)
    if isinstance(out.get("decisions"), list):
        out["decisions"] = [d for i, d in enumerate(out["decisions"])
                            if keep(d, f"decision[{i}]")]
    if isinstance(out.get("lessons"), list):
        out["lessons"] = [l for i, l in enumerate(out["lessons"])
                          if keep(l, f"lesson[{i}]", require_user=True)]
    tp = out.get("tasks_patch") or {}
    for k in ("add", "update_status", "comments"):
        if isinstance(tp.get(k), list):
            tp[k] = [x for i, x in enumerate(tp[k])
                     if keep(x, f"tasks_patch.{k}[{i}]")]
    out["tasks_patch"] = tp
    return out, dropped


def dedup_decisions(env: dict, decisions_md: Path,
                    title_floor: int = 30) -> tuple[dict, list[str]]:
    """Drop candidate decisions whose normalized title is already a substring
    of the existing DECISIONS.md corpus.

    Gemini sometimes re-extracts the same decision multiple times — once from
    the conversation, again from a commit message that quoted it in tool
    output, etc. The watcher v3 evidence-check passes both, so the same row
    can stage twice. This filter looks at the existing durable file and
    skips candidates that look like dupes BEFORE staging.

    Conservative bias: requires a normalized title prefix of at least
    `title_floor` chars to be found verbatim in the existing corpus.
    Short or generic titles (<title_floor chars normalized) cannot dedup
    by title alone — they pass through, on the theory that ambiguity should
    favor inclusion (user can reject in review). False positives here are
    silent data loss; false negatives just mean a duplicate to reject by hand.
    """
    dropped: list[str] = []
    if not decisions_md.exists():
        return env, dropped
    try:
        corpus = _norm_ws(decisions_md.read_text()).lower()
    except OSError:
        return env, dropped

    out = dict(env)
    decs = out.get("decisions") or []
    kept: list[dict] = []
    for i, d in enumerate(decs):
        title = (d.get("title") or "").strip()
        ntitle = _norm_ws(title).lower()
        # Use the longest distinctive prefix we have, capped at 60 chars.
        probe = ntitle[:60]
        if len(probe) >= title_floor and probe in corpus:
            dropped.append(f"decision[{i}] '{title[:40]}': title already in DECISIONS.md")
            continue
        kept.append(d)
    out["decisions"] = kept
    return out, dropped


def parse_envelope(raw: str) -> dict[str, Any]:
    s = raw.strip()
    if s.startswith("```"):
        nl = s.find("\n")
        s = s[nl + 1:] if nl != -1 else s
        if s.endswith("```"):
            s = s[:-3]
    s = s.strip()
    start, end = s.find("{"), s.rfind("}")
    if start == -1 or end == -1:
        raise ValueError("no JSON object in output")
    return json.loads(s[start:end + 1])


# ---------- backend dispatch with fallback ---------------------------------

LAST_BACKEND = ""                 # which backend answered the last call
args_backend_forced_gemini = False  # --backend gemini: the user chose it, skip the codex gate


def call_backend(prompt: str, preferred: str, timeout: int, log) -> str:
    """Try preferred backend, then fall back. Raise if all fail.

    Pure-subscription path: if both gemini and codex CLIs are missing or
    error out, the caller logs the cycle as skipped — never crashes the
    daemon. The user keeps working unaffected.
    """
    order = []
    if preferred == "gemini":
        order = ["gemini", "codex"]
    elif preferred == "codex":
        order = ["codex", "gemini"]
    else:  # auto: codex first. A flush every 5 minutes per session on the
        # Gemini API bills every token; codex draws on a plan already paid for,
        # and on a small model at low effort answers this prompt in seconds
        # (measured 2026-09-18). Gemini stays as the fallback.
        order = ["codex", "gemini"]

    global LAST_BACKEND, args_backend_forced_gemini
    args_backend_forced_gemini = (preferred == "gemini")
    last_err = None
    for backend in order:
        try:
            if backend == "gemini":
                text = _call_gemini(prompt, timeout)
            elif backend == "codex":
                text = _call_codex(prompt, timeout)
            else:
                continue
            LAST_BACKEND = backend
            return text
        except Exception as e:
            log(f"backend={backend} failed: {type(e).__name__}: {str(e)[:200]}")
            last_err = e
            continue
    raise RuntimeError(f"all backends failed; last={last_err}")


def _call_gemini(prompt: str, timeout: int) -> str:
    """Gemini through gemini-review.sh, so the cost rails apply to the watcher too.

    The alternative for machines WITHOUT codex, and the heaviest recurring caller
    (one flush per session every few minutes): the script refuses while codex is
    usable (exit 4), enforces the daily call/dollar/input caps (exit 5), records
    every call in ~/.megavibe/gemini-usage.jsonl, and never uses Pro. A refusal
    raises, so the cycle is logged as skipped and the session is unaffected. The
    old direct API call and the `gemini -p` CLI fallback are gone: neither could be
    metered, and the CLI stalls on 3.x thinking anyway.
    """
    import tempfile
    script = Path(__file__).resolve().parent / "gemini-review.sh"
    if not script.exists():
        raise RuntimeError("gemini-review.sh not found next to the watcher")
    env = dict(os.environ)
    env["MEGAVIBE_GEMINI_CALLER"] = "watcher"   # rationed to a share of the day's caps
    if args_backend_forced_gemini:        # --backend gemini is an explicit choice
        env["MEGAVIBE_GEMINI_DIGEST"] = "1"
    with tempfile.NamedTemporaryFile("w", suffix=".md", delete=False) as fh:
        fh.write(prompt)
        pf = fh.name
    try:
        # Own process group, so a timeout can take down curl as well as bash (bash alone
        # would leave curl running, unrecorded, and its EXIT cleanup would never run).
        global _ACTIVE_PGID
        proc = subprocess.Popen(["bash", str(script), "--prompt-file", pf, "--max", "12000"],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                env=env, start_new_session=True)
        _ACTIVE_PGID = proc.pid
        try:
            out, err = proc.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            import signal as _sig
            try:
                os.killpg(proc.pid, _sig.SIGTERM)
                try:
                    proc.communicate(timeout=3)
                except subprocess.TimeoutExpired:
                    os.killpg(proc.pid, _sig.SIGKILL)
                    proc.communicate()
            except ProcessLookupError:
                pass
            raise RuntimeError(f"gemini timed out after {timeout}s")
        finally:
            _ACTIVE_PGID = None
    finally:
        try:
            os.unlink(pf)
        except OSError:
            pass
    if proc.returncode != 0:
        raise RuntimeError(f"gemini exit={proc.returncode}: {err.strip()[-300:]}")
    return out


def _cap_effort(effort: str) -> str:
    """Opt-in MEGAVIBE_EFFORT_CAP (effort-cap.sh); any failure keeps the effort."""
    if not os.environ.get("MEGAVIBE_EFFORT_CAP"):
        return effort
    try:
        r = subprocess.run(["bash", str(Path(__file__).resolve().parent / "effort-cap.sh"), "codex", effort],
                           capture_output=True, text=True, timeout=20)
    except (OSError, ValueError, subprocess.SubprocessError):
        return effort
    sys.stderr.write(r.stderr)
    capped = r.returncode == 0 and r.stdout.strip() == os.environ["MEGAVIBE_EFFORT_CAP"]
    return r.stdout.strip() if capped else effort


def _call_codex(prompt: str, timeout: int) -> str:
    # codex CLI: `codex exec` with the prompt on stdin.
    # NOT --quiet: codex-cli 0.154.0 rejects it ("unexpected argument '--quiet'"),
    # so every codex-backed flush failed for anyone without a GEMINI_API_KEY.
    # Same release that removed `mcp-server`.
    # Small model, low effort: extraction does not reason (0-94 reasoning tokens
    # at every effort on a 60K-token input, measured 2026-09-18), so the model
    # sets the time and the plan tokens. Both overridable for a plan that lacks
    # this model; an unknown model fails the call and the chain falls to gemini.
    model = os.environ.get("MEGAVIBE_CODEX_MODEL", "gpt-5.6-terra")
    effort = _cap_effort(os.environ.get("MEGAVIBE_CODEX_EFFORT", "low"))
    # The transcript slice is untrusted text and codex can run commands, so codex gets the allow-list
    # environment every megavibe worker gets (worker-env.sh), never the watcher's, and the same
    # sandbox policy (no login shell, KEY/SECRET/TOKEN names and the codex key out of commands).
    helper = Path(__file__).resolve().parent / "worker-env.sh"
    if not helper.exists():
        raise RuntimeError("worker-env.sh not found next to the watcher; refusing to start codex with this environment")
    base = ["bash", str(helper), "codex", "--", "codex", "exec", "--sandbox", "read-only",
            "--skip-git-repo-check", "--color", "never",
            "-c", "allow_login_shell=false",
            "-c", "shell_environment_policy.ignore_default_excludes=false",
            "-c", 'shell_environment_policy.exclude=["CODEX_API_KEY","OPENAI_API_KEY"]']
    cmd = list(base)
    if model:
        cmd += ["-m", model]
    if effort:
        cmd += ["-c", f"model_reasoning_effort={effort}"]
    r = subprocess.run(cmd + ["-"],
                       input=prompt, capture_output=True, text=True, timeout=timeout)
    if r.returncode != 0 and (model or effort):
        # Retry with whatever ~/.codex/config.toml names. The pinned model is an
        # optimisation, not a requirement, and a plan that does not expose it
        # would otherwise fail EVERY five-minute flush for the life of every
        # session — a default-on feature going permanently silent because of a
        # model name. Before this pin existed, _call_codex passed no -m and so
        # always worked.
        cmd = list(base)
        capped = _cap_effort("")   # a saved default above the cap
        if capped:
            cmd += ["-c", f"model_reasoning_effort={capped}"]
        r = subprocess.run(cmd + ["-"],
                           input=prompt, capture_output=True, text=True, timeout=timeout)
    if r.returncode != 0:
        raise RuntimeError(f"codex exit={r.returncode}: {r.stderr[:400]}")
    return r.stdout


# ---------- file-application primitives ------------------------------------

class FileLock:
    """flock-based exclusive lock. Multi-session safety on shared .agent/ files."""

    def __init__(self, path: Path):
        self.path = path
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self._fh = None

    def __enter__(self):
        self._fh = open(self.path, "a+")
        fcntl.flock(self._fh.fileno(), fcntl.LOCK_EX)
        return self

    def __exit__(self, exc_type, exc, tb):
        if self._fh:
            fcntl.flock(self._fh.fileno(), fcntl.LOCK_UN)
            self._fh.close()


def append_with_lock(target: Path, text: str) -> None:
    target.parent.mkdir(parents=True, exist_ok=True)
    lock_path = target.with_suffix(target.suffix + ".lock")
    with FileLock(lock_path):
        with target.open("a") as f:
            f.write(text)


def _redact(agent_dir: Path, body: str) -> str:
    """Refuse to publish memory when redaction is unavailable or fails."""
    hook = agent_dir.parent / ".claude" / "hooks" / "redact-secrets.sh"
    if not os.access(hook, os.X_OK):
        raise RuntimeError("memory redactor is unavailable")
    try:
        r = subprocess.run([str(hook), "--strict"], input=body.encode("utf-8"),
                           capture_output=True, timeout=20)
        if r.returncode == 0 and r.stdout:
            return r.stdout.decode("utf-8", errors="replace")
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise RuntimeError("memory redaction failed") from exc
    raise RuntimeError("memory redaction failed")


def _redact_values(agent_dir: Path, value):
    """Filter complete string values without changing schema keys or types."""
    if isinstance(value, str):
        return _redact(agent_dir, value) if value else value
    if isinstance(value, dict):
        return {key: _redact_values(agent_dir, item) for key, item in value.items()}
    if isinstance(value, list):
        return [_redact_values(agent_dir, item) for item in value]
    return value


def append_event(agent_dir: Path, body: str) -> Path:
    """Write one immutable entry. No lock, because there is nothing to contend.

    The old path appended to a shared FULL_CONTEXT.md under an flock. That
    serialises writers on one machine and does nothing across two: the file is
    synced, the lock file is not, so a second Mac's appends were resolved away
    whole-file with no conflict copy. A unique write-once path has no such
    failure mode on any transport. FULL_CONTEXT.md is now rendered from these.
    """
    events = agent_dir / "events"
    events.mkdir(parents=True, exist_ok=True)
    ts = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    # Event filenames enter version control; keep machine names out of them.
    host = hashlib.sha256(socket.gethostname().encode("utf-8")).hexdigest()[:8]
    out = events / f"{ts}-{host}-{uuid.uuid4().hex[:6]}.md"
    out.write_text(_redact(agent_dir, body), encoding="utf-8")
    render_full_context(agent_dir)
    return out


def render_full_context(agent_dir: Path) -> None:
    """Rebuild the derived view: snapshot, then every event in timestamp order.

    Safe to clobber and safe to run concurrently — the content is reproducible
    from the events, and the result is renamed into place so no reader ever
    sees a partial file.
    """
    snapshot = agent_dir / "snapshot.md"
    events = agent_dir / "events"
    parts = []
    if snapshot.exists():
        parts.append(snapshot.read_text(encoding="utf-8", errors="replace"))
    if events.is_dir():
        for f in sorted(events.glob("*.md")):
            parts.append(f.read_text(encoding="utf-8", errors="replace"))
    tmp = agent_dir / f".FULL_CONTEXT.{os.getpid()}.tmp"
    try:
        tmp.write_text("".join(parts), encoding="utf-8")
        os.replace(tmp, agent_dir / "FULL_CONTEXT.md")
    except OSError:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass
        raise


def apply_narrative(agent_dir: Path, narrative: str, slice_date: str) -> bool:
    if not narrative:
        return False
    block = f"\n## {slice_date} (auto-flushed by context-watcher)\n\n{narrative}\n"
    append_event(agent_dir, block)
    return True


def apply_lessons(agent_dir: Path, lessons: list[dict]) -> int:
    if not lessons:
        return 0
    target = agent_dir / "LESSONS.md"
    chunks = []
    for l in lessons:
        chunks.append(f"- **{l.get('pattern','?')}** — {l.get('context','?')}\n")
    append_with_lock(target, _redact(agent_dir, "\n" + "".join(chunks)))
    return len(lessons)


def apply_tasks_patch(agent_dir: Path, tp: dict) -> dict:
    """Append new tasks; for updates, append a separate 'flush note' rather
    than try to rewrite existing rows (table editing in markdown is fragile;
    a flush note preserves intent without risk of mangling the table)."""
    # Published fields follow the string schema. Numbers and other JSON values
    # must not bypass redaction through implicit conversion during formatting.
    for group, fields in (("add", ("name", "files", "verify")),
                          ("update_status", ("match", "to")),
                          ("comments", ("match", "comment"))):
        for row in tp.get(group, []):
            if any(field in row and not isinstance(row[field], str) for field in fields):
                raise RuntimeError(f"tasks_patch.{group} fields must be strings")
    # Filter complete values before formatting can shorten a credential in a
    # task match beyond recognition. Keep schema keys out of the text filter.
    if any(tp.get(key) for key in ("add", "update_status", "comments")):
        tp = _redact_values(agent_dir, tp)
    counts = {"add": 0, "update_status": 0, "comments": 0}
    target = agent_dir / "TASKS.md"
    blocks: list[str] = []
    for t in tp.get("add", []):
        blocks.append(
            f"| R-auto | {t.get('name','?')} | {t.get('files','?')} | "
            f"{t.get('verify','?')} | — | pending |\n"
        )
        counts["add"] += 1
    notes: list[str] = []
    for u in tp.get("update_status", []):
        notes.append(f"- watcher: '{u.get('match','?')[:60]}' → {u.get('to','?')}")
        counts["update_status"] += 1
    for c in tp.get("comments", []):
        notes.append(f"- watcher: '{c.get('match','?')[:60]}' — {c.get('comment','?')}")
        counts["comments"] += 1
    if blocks or notes:
        out = []
        if blocks:
            out.append("\n" + "".join(blocks))
        if notes:
            out.append("\n<!-- watcher notes -->\n" + "\n".join(notes) + "\n")
        append_with_lock(target, "".join(out))
    return counts


def stage_decisions(agent_dir: Path, sid: str, decisions: list[dict]) -> int:
    if not decisions:
        return 0
    target = agent_dir / "LOGS" / f"pending-decisions.{sid}.jsonl"
    target.parent.mkdir(parents=True, exist_ok=True)
    lock_path = target.with_suffix(target.suffix + ".lock")
    now = datetime.now(timezone.utc).isoformat()
    with FileLock(lock_path):
        with target.open("a") as f:
            for d in decisions:
                row = {**d, "status": "pending", "staged_at": now, "session_id": sid}
                f.write(json.dumps(row, ensure_ascii=False) + "\n")
    return len(decisions)


# ---------- cursor + daemon loop -------------------------------------------

def cursor_path(agent_dir: Path, sid: str) -> Path:
    return agent_dir / "LOGS" / f".flush-cursor.{sid}"


def read_cursor(agent_dir: Path, sid: str) -> int:
    p = cursor_path(agent_dir, sid)
    if not p.exists():
        return 0
    try:
        return int(p.read_text().strip() or "0")
    except (ValueError, OSError):
        return 0


def write_cursor(agent_dir: Path, sid: str, value: int) -> None:
    p = cursor_path(agent_dir, sid)
    p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_suffix(p.suffix + ".tmp")
    tmp.write_text(str(value))
    tmp.replace(p)  # atomic rename


def record_health(args, stats: dict, failed: bool) -> None:
    """Record published memory separately from pending proposals and liveness."""
    path = args.agent_dir / "LOGS" / f".watcher-health.{args.health_session_id or args.session_id}"
    try:
        health = json.loads(path.read_text())
        if (type(health.get("last_success")) is not int
                or type(health.get("failures")) is not int):
            raise ValueError("invalid health record")
    except (OSError, ValueError, AttributeError):
        health = {"last_success": 0, "failures": 0}
    if failed:
        health["failures"] += 1
    elif (stats.get("narrative_applied") or stats.get("lessons_applied")
          or any(stats.get("tasks", {}).values())):
        health = {"last_success": int(time.time()), "failures": 0}
    # Queued proposals, skipped cycles and empty results publish no memory.
    tmp = path.with_name(path.name + f".{os.getpid()}.tmp")
    try:
        tmp.write_text(json.dumps(health))
        tmp.replace(path)
    except OSError:
        # An earlier success must not suppress reminders after health stops
        # updating. Removing it needs no space for another status document.
        path.unlink(missing_ok=True)
        raise
    finally:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass


def checked_cycle(args, log) -> bool:
    stats = {}
    failed = False
    try:
        stats = run_cycle(args, log)
        failed = "parse_error" in stats
        log(f"cycle  {json.dumps(stats)}")
    except Exception as exc:
        failed = True
        log(f"cycle FAILED: {type(exc).__name__}: {str(exc)[:300]}")
    try:
        record_health(args, stats, failed)
    except OSError as exc:
        log(f"health write FAILED: {exc}")
        # Exit even if invalidating the previous record was refused. Liveness
        # must not keep that record healthy; the spawn hook can retry later.
        raise
    return not failed


_stop = False

# A kill request must terminate the watcher FAST, even when it's blocked mid-
# flush in call_backend (which can block up to --timeout, or hang on a stalled
# backend). On any stop signal we set _stop AND arm a hard-exit alarm: if the
# process hasn't exited within SHUTDOWN_GRACE seconds (e.g. a hung final flush),
# SIGALRM force-exits it. Without this, `tmux kill-session` (the on-session-end
# cleanup path) only delivers SIGHUP/SIGTERM — a watcher stuck in a backend call
# ignores it for minutes and gets stranded, which is the watcher accumulation
# this daemon was built to avoid.
SHUTDOWN_GRACE = 10

# Self-reap: if the transcript goes untouched this long, the owning session is
# gone or long-idle — exit so a watcher orphaned by an unclean session exit
# (crash / kill -9 of claude) can't linger forever. revive-watcher.sh respawns
# us on the next tool call if the session resumes, so a false reap of an idle-
# but-live session self-heals cheaply.
REAP_AFTER = 1800  # 30 min

_ACTIVE_PGID = None     # process group of an in-flight gemini-review.sh call, if any


def _kill_active(sig=signal.SIGTERM):
    """Take down an in-flight backend call (own session, so a plain exit would orphan it)."""
    pg = _ACTIVE_PGID
    if pg:
        try:
            os.killpg(pg, sig)
        except (ProcessLookupError, PermissionError):
            pass


def _handle_signal(signum, frame):
    global _stop
    _stop = True
    _kill_active()          # an in-flight gemini call must not outlive the watcher
    try:
        signal.alarm(SHUTDOWN_GRACE)
    except (ValueError, OSError):
        pass

def _handle_alarm(signum, frame):
    # Last resort: a stop was requested but we're still alive (hung flush).
    _kill_active(signal.SIGKILL)      # the hard deadline: no more asking
    os._exit(0)


def run_cycle(args, log) -> dict:
    """One flush cycle. Returns a small stats dict for logging."""
    cursor = read_cursor(args.agent_dir, args.session_id)
    turns, new_cursor = load_transcript_slice(
        args.transcript, cursor, args.max_turns
    )
    stats = {"cursor": cursor, "new_cursor": new_cursor, "n_turns": len(turns)}
    if len(turns) < args.min_new_turns:
        stats["skipped"] = f"only {len(turns)} new turns (<{args.min_new_turns})"
        return stats

    prompt, slice_text, user_text = build_prompt(turns, args.agent_dir)
    stats["prompt_chars"] = len(prompt)

    raw = call_backend(prompt, args.backend, args.timeout, log)
    stats["raw_chars"] = len(raw)

    try:
        env = parse_envelope(raw)
    except (ValueError, json.JSONDecodeError) as e:
        stats["parse_error"] = str(e)[:200]
        return stats

    filtered, dropped = validate_evidence(env, slice_text, user_text)
    # Pre-stage dedup against existing DECISIONS.md — Gemini sometimes
    # re-extracts the same decision from a commit message that quoted it.
    filtered, dup_dropped = dedup_decisions(filtered, args.agent_dir / "DECISIONS.md")
    dropped.extend(dup_dropped)
    stats["dropped"] = len(dropped)
    stats["dedup_dropped"] = len(dup_dropped)
    if dropped:
        for d in dropped:
            log(f"  drop: {d}")

    slice_date = slice_date_range(turns)[1]
    nar_applied = apply_narrative(args.agent_dir,
                                  filtered.get("narrative") or "",
                                  slice_date)
    n_lessons = apply_lessons(args.agent_dir, filtered.get("lessons") or [])
    tp_counts = apply_tasks_patch(args.agent_dir,
                                  filtered.get("tasks_patch") or {})
    n_staged = stage_decisions(args.agent_dir, args.session_id,
                               filtered.get("decisions") or [])

    stats.update({
        "narrative_applied": nar_applied,
        "lessons_applied": n_lessons,
        "tasks": tp_counts,
        "decisions_staged": n_staged,
    })

    # Only advance cursor after successful application — if we crashed before
    # this, the next cycle re-processes the same slice (idempotency-friendly
    # vs catastrophic skip).
    write_cursor(args.agent_dir, args.session_id, new_cursor)
    return stats


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--session-id", required=True)
    p.add_argument("--health-session-id",
                   help="Full health key when cursor and queue names use a short session key")
    p.add_argument("--project-dir", type=Path, required=True)
    p.add_argument("--transcript", type=Path, required=True)
    p.add_argument("--agent-dir", type=Path, default=None,
                   help="Defaults to <project-dir>/.agent")
    p.add_argument("--interval", type=int, default=300,
                   help="Seconds between cycles (default 300 = 5min)")
    p.add_argument("--min-new-turns", type=int, default=10)
    p.add_argument("--max-turns", type=int, default=200)
    p.add_argument("--timeout", type=int, default=240,
                   help="Per-backend call timeout (seconds)")
    p.add_argument("--backend", choices=["gemini", "codex", "auto"],
                   default="auto")
    p.add_argument("--once", action="store_true",
                   help="Run one cycle then exit (testing)")
    args = p.parse_args()
    for key in (args.session_id, args.health_session_id or args.session_id):
        if not re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9._-]*", key):
            p.error("invalid session identifier")

    args.agent_dir = args.agent_dir or args.project_dir / ".agent"
    log_path = args.agent_dir / "LOGS" / f"watcher.{args.session_id[:12]}.log"
    log_path.parent.mkdir(parents=True, exist_ok=True)

    def log(msg: str) -> None:
        ts = datetime.now(timezone.utc).isoformat(timespec="seconds")
        line = f"{ts}  {msg}\n"
        try:
            with log_path.open("a") as f:
                f.write(line)
        except OSError:
            pass
        sys.stderr.write(line)

    signal.signal(signal.SIGTERM, _handle_signal)
    signal.signal(signal.SIGINT, _handle_signal)
    # SIGHUP fires when the parent tmux session is killed via 'tmux kill-session'
    # (the canonical shutdown path from on-session-end.sh). Handling it the same
    # as SIGTERM lets the watcher do its final flush before exit instead of
    # dying mid-cycle.
    signal.signal(signal.SIGHUP, _handle_signal)
    # Hard backstop: force-exits SHUTDOWN_GRACE seconds after the first stop
    # signal if a hung flush keeps the clean path from returning.
    signal.signal(signal.SIGALRM, _handle_alarm)

    log(f"watcher start  sid={args.session_id[:12]}  transcript={args.transcript.name}  "
        f"interval={args.interval}s  min-turns={args.min_new_turns}  backend={args.backend}")

    reaped = False
    while not _stop:
        # Self-reap when the session is gone / long-idle (see REAP_AFTER).
        if not args.once:
            try:
                idle = time.time() - args.transcript.stat().st_mtime
            except OSError:
                log("transcript gone — self-reaping")
                reaped = True
                break
            if idle > REAP_AFTER:
                log(f"transcript idle {int(idle)}s > {REAP_AFTER}s — session gone, self-reaping")
                reaped = True
                break

        try:
            succeeded = checked_cycle(args, log)
        except OSError:
            return 1

        if args.once:
            return 0 if succeeded else 1

        # Sleep in small ticks so SIGTERM is responsive
        # Half the flush rate while Gemini is the backend: it is metered per token.
        wait = args.interval * (2 if LAST_BACKEND == "gemini" else 1)
        slept = 0
        while slept < wait and not _stop:
            time.sleep(min(2, wait - slept))
            slept += 2

    # final pass before exit (best-effort) — skipped when self-reaped (no point
    # flushing a dead/idle session). Any backend hang here is bounded by the
    # SHUTDOWN_GRACE alarm a stop signal armed.
    if not args.once and not reaped:
        try:
            checked_cycle(args, log)
        except OSError:
            return 1

    log("watcher exit clean")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
