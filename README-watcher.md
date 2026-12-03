# Context Watcher

A long-running daemon that keeps `.agent/` files fresh from the live Claude Code transcript — with **no in-session token tax**.

The watcher flushes narrative on a trickle while you work. The session still owns the close-out synthesis: decisions with reasons, tasks with owners and blockers, a summary event and `.agent/LOGS/.closeout-done.<sid12>`. At high context it refreshes this after each completed step and continues working; automatic compaction needs no user action.

**Status: default ON.** Opt out per session with `MEGAVIBE_WATCHER=0`.

---

## How it runs

One `python3 ~/.megavibe/scripts/context-watcher.py` process per Claude session, hosted in a named tmux session `mvw-<sid12>`.

- **Spawned** by `on-session-start.sh` (matcher `startup`) — automatically, unless `MEGAVIBE_WATCHER=0` is set in the shell that launched Claude.
- **Killed** by `on-session-end.sh` (matcher `.*`) which `tmux kill-session`s the daemon. The daemon catches the resulting SIGHUP, does one final flush, then exits.
- **Self-contained**: lives entirely in tmux, never disowned to launchd, no LAN ports, no PID files needed.

## What it does each cycle (default every 300s)

1. Reads new turns from the transcript JSONL past the cursor at `.agent/LOGS/.flush-cursor.<sid>`.
2. If fewer than `--min-new-turns` (default 10), skips.
3. Sends the slice and existing memory to Codex, with Gemini as the fallback. Codex defaults to `gpt-5.6-terra` at low reasoning effort; `MEGAVIBE_CODEX_MODEL` and `MEGAVIBE_CODEX_EFFORT` override those settings. Gemini is called through `gemini-review.sh` (direct API, flash-lite, `thinkingLevel: low`) when `GEMINI_API_KEY` is set, and has no Gemini CLI fallback: `gemini -p` on 3.x Flash can spend minutes thinking, and in the 2026-09-06 watcher log sample every CLI attempt timed out. Use a billed-project key; the documented daily call, cost and input caps apply. It is available for this work only when Codex is unavailable, unless `--backend gemini` explicitly selects it; that flag does not bypass caps. Cycles run at half rate while Gemini is the backend. If all backends fail, the cursor stays put, the failure is logged, and fallback memory reminders remain enabled or return after two failed cycles. `--once` exits nonzero on backend, parsing or write failure.
4. Parses the JSON envelope. Drops any item whose `verbatim_evidence` (>=20 chars) isn't a substring of the slice. Lessons additionally require evidence from a **user-role** turn — so the assistant's self-reflection can't masquerade as a user-confirmed pattern.
5. **Auto-applies** (low-stakes, easy to revert, under `flock`):
   - `narrative` → write a redacted event in `.agent/events/` with the slice's actual date, then render `FULL_CONTEXT.md`
   - `lessons` → redact and append to `LESSONS.md`
   - `tasks_patch` → redact complete field values, then append rows to `TASKS.md`; status changes / comments land as `<!-- watcher notes -->`
6. **Stages** (high-stakes, durable rationale):
   - `decisions` → `.agent/LOGS/pending-decisions.<sid>.jsonl` — gated by human review

A narrative flush succeeds only after `FULL_CONTEXT.md` is published. An event
read failure, temporary-file write failure or rename failure fails the cycle,
keeps its cursor for retry and increments the health failure count. An event
already written remains available; the previous rendered view stays in place.
A retry can produce another recap of the same slice.

Lessons and task writes require the same strict redactor as narrative events.
Task redaction filters complete string values before shortening display text;
schema keys stay unchanged even when a credential value matches a key.
Published task fields must be strings. Numeric or other non-string field values
fail the cycle before any task rows are written, keeping its cursor for retry.
Unavailable or failed redaction leaves the affected register unchanged and keeps
the cursor for retry. Writes completed earlier in the cycle remain in place.
The optional `~/.megavibe/redact-vars` file may be absent, but a configuration
read error makes strict redaction fail before it emits any content.

## Reviewing staged decisions

```bash
python3 ~/.megavibe/scripts/review-decisions.py            # walk current project, interactive
python3 ~/.megavibe/scripts/review-decisions.py --list     # just counts
python3 ~/.megavibe/scripts/review-decisions.py --yes-all  # accept everything (use sparingly)
```

Accepted decisions get appended to `.agent/DECISIONS.md` continuing the existing sequence number; rejected ones stay in the staging JSONL with `status: rejected` for audit.

Accepted rows pass through the strict redactor in full immediately before they
are appended, including evidence beyond the review preview. This also applies
to `--yes-all` and accepting rows before quitting. Missing or failed redaction
exits nonzero and leaves the register and review queues unchanged for retry.
Queue rows are marked accepted only after publication succeeds.
Before publication, every reviewed row is checked against its latest queue under
the watcher's lock. A changed row aborts the review without changing the register
or saving any statuses. Queue locks stay held through publication, preserving
new rows and excluding conflicting reviews on the same machine. A separate
register lock keeps numbering consecutive across reviews of different sessions.

Pending decisions remain in the review queue until handled; they do not automatically enter `DECISIONS.md`. `compact-readiness.sh` reports the queue count and path in the pre-compact alert and in tier reminders when the watcher lacks recent successful writes or has repeated failures. It can also be run directly while refreshing the close-out; the report is advisory.

## Enabling / disabling

The watcher is **on by default** — `claude` (or `megavibe`) launches and the spawn hook will start it automatically, provided tmux is on PATH and `~/.megavibe/scripts/context-watcher.py` exists.

```bash
# Disable for one session
MEGAVIBE_WATCHER=0 claude

# Disable persistently
echo 'export MEGAVIBE_WATCHER=0' >> ~/.zshrc   # or ~/.bashrc
```

The in-session tier nudges and eight-call stale-context reminder suppress only when the watcher has a durable write in the last 15 minutes, fewer than two failed cycles since that write, and a live `mvw-<sid12>` tmux session. Health is recorded separately for each full session identifier in `.agent/LOGS/.watcher-health.<session>`. Before the first write, after two failures, or with an expired, missing or invalid health record, fallback reminders stay enabled. Skipped cycles and valid responses that write no memory do not refresh the success time. A new successful write resets the failure count. The close-out prompt in `compaction-autopilot.sh` remains independent of this gate.

Only narrative, lesson or task writes establish successful publication. A cycle
that only stages decisions advances the transcript cursor but leaves the prior
success time and failure count unchanged, so pending proposals cannot suppress
fallback reminders.

If health publication fails, the watcher removes the previous success record and
exits nonzero. It also exits if removal is refused, so its liveness cannot keep
stale success active. The revival hook can retry on a later tool call.

## The ratio nudge (model-facing)

With the watcher running and sessions on the model's full window (the launcher sets it unless you chose a window yourself), context can grow much larger before the harness auto-compacts. Most of the time that's fine — the watcher is flushing knowledge as you work. But occasionally context grows faster than the watcher can keep up with: a long exploration burst, a wall of tool output, etc.

For that case `log-tool-event.sh` fires a **once-per-session** reminder to the model when:

- `tokens > 400K`, **AND**
- `tokens_grown_per_hour / agent_writes_per_hour > 100K` (the watcher is genuinely outrun)

Sample output:

```
Context at 580K — grew 230K in the last hour with 1 .agent/ writes.
The watcher is being outrun. Save or refresh the close-out per the
Compaction lifecycle protocol now and after each completed step while
context is high; continue working.
```

The reminder requires no user action. The session does not request manual compaction, announce a wait, pause, slow down or hand work back because of context level. It mentions compaction only when asked, or once if auto-compaction is disabled in the session settings. After compaction it runs `/rehydrate` (or reads the fresh working context reported by the hook) and continues without being asked.

If you want to suppress the ratio reminder for a session, `touch .agent/LOGS/.user-nudge-fired.<sid>` (or just ignore it — it only fires once anyway).

## Inspecting / killing

```bash
# Is it running?
tmux ls | grep '^mvw-'

# What is it doing?
tail -f .agent/LOGS/watcher.<sid12>.log

# Manual kill (also happens automatically on session end)
tmux kill-session -t mvw-<sid12>

# What's pending review?
python3 ~/.megavibe/scripts/review-decisions.py --list
```

## When it skips

- `MEGAVIBE_WATCHER=0` → never spawns; unset defaults to enabled
- No `.agent/` directory in cwd → not a megavibe project
- `tmux` not on PATH → silent skip
- Transcript file not yet on disk at SessionStart → spawn skipped, but **self-heals**: see below
- All backends failed → cycle skipped, log entry written, next cycle retries

The watcher never blocks the user, never throws errors into the Claude context. Worst-case it does nothing useful that cycle.

## Self-heal + visibility

The spawn hook (`start-context-watcher.sh`) fires once at `SessionStart` and globs for the transcript JSONL. Claude Code sometimes hasn't written that file yet — without a retry, the watcher can stay down for the session and leave `.agent/` stale.

Two guards close that gap:

- **`revive-watcher.sh`** (PostToolUse, all tools) — if no `mvw-<sid12>` session is alive, it re-runs the spawn logic, throttled to once per 60s per session. By the first tool call the transcript exists, so a lost startup race heals on the next action. It passes the `transcript_path` from the hook input straight through, so the spawn skips the racey glob entirely.
- **Statusline warning** — when the watcher *should* be running (not opted out, prereqs present) but its tmux session is gone, `statusline.sh` appends a red **`⚠ autosave off`** to the bar. A bare context-% means nothing to someone who doesn't know the daemon exists; this names the problem in plain language. A brief flicker at startup is normal (revive heals it within one tool call); a persistent warning means autosave is genuinely down.

## Known quirks

**Commit-message mining.** Bash tool output that contains a git commit message ends up in the transcript slice the watcher reads. Gemini's evidence-quote check passes against commit messages perfectly — they're verbatim, >=20 chars, on disk. So a decision you captured in a commit message can re-stage as a "new" pending decision next cycle, even though it's already on a row in `DECISIONS.md`.

A pre-stage dedup filter (`dedup_decisions` in `context-watcher.py`) catches the obvious cases by checking whether the candidate title (normalized, lowercased, first 60 chars) already appears anywhere in `DECISIONS.md`. Titles shorter than 30 chars normalized can't be safely deduped this way and pass through — you'll see them in review and reject by hand if redundant.

This is acceptable noise; the cost of a false-positive rejection (silent data loss of a real decision) is higher than a false-negative pass-through (one extra reject click in the review CLI).

## Architecture notes

- **Cursor is line-indexed, atomic** (tmp + rename). Advanced only after successful application — a crash mid-cycle re-processes the same slice next time, no data loss.
- **flock on shared file appends.** Two concurrent watchers (same project, two sessions) serialize on `<file>.lock` next to each shared file.
- **Multi-session safety.** Pending-decisions queue is session-scoped; auto-applied files are project-scoped under lock.
- **Side-effect**: writes to `.agent/*.md` bump file mtimes, which `log-tool-event.sh` notices and uses to reset the in-session stale-context counter. Free benefit — Claude stops getting nagged when the watcher is doing the work. The cost: the counter then says nothing about `DECISIONS.md` and `TASKS.md`, which the watcher does not synthesise (it stages decisions and appends task notes). `compact-readiness.sh` compares those two files with the event log instead.

## Phase-out plan for tier nudges

Tier nudges in `log-tool-event.sh` stay live until the watcher has empirical evidence (a few real-session runs) that it keeps files current without intervention. Once that bar is cleared, the tier-nudge code in `log-tool-event.sh` (~80 lines) can be removed.

Until then: both run side-by-side. Tier nudges fire at 50/75/90% of the effective auto-compact threshold whenever the watcher lacks recent successful writes or has repeated failures; a healthy watcher writes files between turns. The independent close-out hook covers both cases.
