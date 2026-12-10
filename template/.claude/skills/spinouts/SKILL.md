---
name: spinouts
description: Subagent spin-outs and batch jobs. Load before splitting a plan of 3 or more tasks across subagents, before briefing or launching a subagent that will wait on a long job, and before a batch job over many bulky items (images, PDFs, long logs). Holds the wave and file-overlap rules, the brief template with the model pin, context-size batching, and the 170-second cache-warm wait recipe.
---

# Subtask Spinouts

When a plan has 3+ tasks, consider spinning independent tasks out to parallel subagents. The primary benefit is **context freshness** — each agent gets a clean window with only the context it needs, avoiding quality degradation from accumulated exploration history.

## When to spin out

Spin out when ALL of these hold:
- 3+ tasks in the plan
- Tasks have **non-overlapping file sets** (no two tasks edit the same file)
- Each task is **self-contained** — doesn't need to import from, or share types/interfaces with, other tasks in the same wave
- Each task is substantial enough to benefit from fresh context (not a one-liner)
- Tasks don't depend on each other's output

Do NOT spin out when:
- Tasks are tightly coupled (A's output feeds B's input)
- Tasks need to modify shared files (index exports, shared type definitions, config files)
- Session context is still fresh (early in session, small codebase)
- A single-file refactor or small change
- You need to see results of task A before planning task B

## Structured task format

When planning for spinouts, add a spinout plan section below the existing tasks in `.agent/TASKS.md`. Do not reformat existing task rows — append the spinout plan separately:

```markdown
## Spinout plan

| # | Task | Files | Verify | Depends | Status |
|---|------|-------|--------|---------|--------|
| 1 | Add auth middleware | src/middleware/auth.ts, src/types/auth.ts | curl -I /protected → 401 | — | pending |
| 2 | Add login route | src/app/api/login/route.ts | curl -X POST → 200 + cookie | 1 | pending |
| 3 | Add signup route | src/app/api/signup/route.ts | curl -X POST → 201 | 1 | pending |
| 4 | Add protected dashboard | src/app/dashboard/page.tsx | browser shows dashboard | 1 | pending |

Waves: [1] → [2, 3, 4]
```

The **Files** column is the coordination mechanism. Before spawning, verify: **no file appears in two tasks within the same wave.**

## Dispatch protocol

1. **Group into waves.** Tasks with no unresolved dependencies AND non-overlapping files go in the same wave. Tasks that share files or depend on an incomplete task go in a later wave. Tasks that modify shared resources (index files, type exports, configs) go in their own wave.

   ```
   Wave 1: [Task 1]            — no deps, runs alone (others depend on it)
   Wave 2: [Task 2] [Task 3] [Task 4]  — all depend on 1, files don't overlap → parallel
   ```

2. **Pre-spawn overlap check.** For each wave, confirm no file appears in two tasks. If overlap exists, move one task to the next wave.

3. **Spawn subagents, pinned to Sonnet by default.** `Explore`, `Plan` and `general-purpose` carry no `model` field of their own — the Agent tool inherits whatever model the parent session is running (76% of subagent calls in September 2026 ran on Opus/Fable because the calling sessions did, for work that doesn't need it). Pass `model: "sonnet"` explicitly on every spin-out unless the task itself needs top-tier judgment (architecture tradeoffs, ambiguous debugging, anything you'd hesitate to delegate to a human junior) — in that case say so and let it inherit. For a pure read-and-summarize or mechanical-extraction task with no judgment call in it (digest this context, extract these facts, not decide anything), try `model: "haiku"` instead — matched the sonnet subagent once (n=1, 2026-10-04; backend comparison in `README-delegation-measurements.md`) at fewer tokens and half the price; escalate to sonnet if the output comes back thin. This is a default to override, not a hard rule: when in doubt, Sonnet first, re-run on the parent's model only if the result is visibly thin. For each task in the current wave, launch a `Task` subagent with this prompt structure. Keep the project context brief — summarize `WORKING_CONTEXT.md` to only what's relevant for this specific task, don't paste the whole file:

   ```
   You are implementing a single task in a larger plan. Edit ONLY the files listed.

   ## Project context
   [focused summary of WORKING_CONTEXT.md — only what this task needs to know]

   ## Your task
   Task: [name]
   Files to create/edit: [list — be explicit about create vs edit]
   Action: [what to do]
   Verification: [command + expected output]
   Done when: [acceptance criteria]

   ## Constraints
   - Edit ONLY the files listed above
   - If you discover you need to edit another file, STOP and report it instead
   - Run the verification command before finishing
   - Follow the background launch guidance in `process-discipline`. With
     either Bash backgrounding or tmux, wait in slices of at most 170 s on
     the job's rc file (the parent pastes the recipe here, with a unique NAME)
   - If you would wait more than about 35 minutes in total, report the exact
     command, its log path, its rc path and its tmux session name if applicable,
     and stop so the parent can take over the wait
   - Report: what you changed, verification result, any issues found
   ```

4. **Collect results.** After all tasks in a wave complete:
   - Review each subagent's report
   - If a task failed: decide whether to retry it alone, fix it inline, or abort remaining waves
   - If a task reported needing files outside its scope: handle those edits inline before the next wave
   - Run integration-level verification (build, lint, tests) before proceeding to the next wave

5. **Update `.agent/TASKS.md`** — mark completed tasks, note any issues, proceed.

When jobs share a clone, serialize `git worktree add` and `git worktree prune` under the same per-clone lock. Concurrent operations can collide on Git’s lock and exit 128. Use a directory lock acquired with `mkdir` or use `lockf` on macOS, where `flock` is absent by default. In a block that permits command failure, capture `rc=$?` on its own line immediately after the Git command, before any command substitution or lock cleanup can overwrite the status.

## Batch jobs: split by context size, not by task count

When one job walks many items that are each judged on their own (checking labels, describing charts, auditing documents) and their tool results are bulky (images, PDFs, long logs), do not let one subagent's context grow far past about 400K tokens. Give each batch of items a fresh subagent instead.
- **Single jobs count too.** This applies even when the job is a single task: the 3+ task gate above is about planning, not context.
- **Dependent items stay together.** Items that must be compared with each other go in the same subagent, with the evidence the comparison needs. A summary handed to the next batch can drop exactly that evidence.
- **Shared output files.** Independent items that write one shared file go to batches in sequence, not in parallel, per the overlap check above.
- **Fan-out and merge.** Fan out in waves of a few at a time, and merge compact verdicts in the parent, never the raw material.
- **When it pays.** Do not split a job that fits under 250K anyway. Otherwise the fixed cost each subagent pays (briefing plus first call) decides the gain. In the measured job (see Why, below), with 250K batches: 3.7x at 74K, 2.6x at 125K, 2.1x at 150K, 1.5x at 175K, about break-even at 200K (weighted). Keep the briefing lean, and estimate before splitting when it is large.

**Sizing.** Aim to keep each subagent's context under about 250K tokens. That is a margin below the first observed reset, not a measured safe threshold. A parent cannot see a subagent's context, so estimate it:
- **Count reads, not items.** In the measured job, each item took about 34 image reads (author-counted from the transcript), about 100K tokens per item, so the simulated 250K batches averaged about 1.5 items; real batches split between items, never inside one. Per-call growth varied about 4x within the job: medians of about 8K per call in the first 32 calls and about 29K after (22K median, 32K mean overall), so do not size from a per-call figure.
- **Run one small pilot batch first** (one or two items, well under 250K, so nothing in it has been trimmed yet; if its context ever fell between requests, the figure is a floor). Its context size is the sum of `input_tokens`, `cache_creation_input_tokens` and `cache_read_input_tokens` on its last request, not a sum over the transcript. Subtract its starting context and divide by the items it handled: that is the tokens per item to size the rest from, with headroom.

**Why (measured 2026-10-11 on one real job; a projection, not a re-run; re-measure if a later build behaves differently):** splitting before 250K was projected to cut input cost about 2-4x across single-assumption checks (3.7x price-weighted in the base case), but a stacked worst case (doubled per-call growth plus doubled briefing) falls to about break-even (0.9-1.1x), so it pays only while each batch's fixed cost stays small next to the context it saves; a bulky briefing is a reason to batch closer to 350K, at the cost of less margin below the first reset. Mechanics, numbers and checks: https://github.com/poma-ai/megavibe/blob/main/README-delegation-measurements.md

## Subagents: keep the cache warm while waiting

A subagent's prompt cache lives 5 minutes by default (the main thread's usually
1 hour; both depend on billing and settings, so check the effective ones). Any
single tool call that blocks past that — `sleep`, an `until grep …` poll, a long
test run in the foreground — makes the next request re-write the whole context
as a cache write (1.25x input price) instead of a read (0.1x). Measured once (2026-10-14, one project): long foreground
waits made cache re-writes plus cache reads about 63% of a day's price-weighted tokens; the weights are API list-price ratios, not plan metering, and the `delegation` skill ("Cache heartbeat") shows the raw-token count can point the other way. Numbers: https://github.com/poma-ai/megavibe/blob/main/README-delegation-measurements.md

- **Brief every spin-out with the wait rule** (it is in the template above) and,
  for a job that needs waiting on, paste the recipe below with a unique NAME.
- **The recipe.** One slice is ONE call that waits and reports, never a burst of
  short polls (each call is a turn that re-reads the whole context). Pick one
  absolute scratch dir outside the project, without spaces, once (`/tmp` works;
  `$TMPDIR` is fine when it is absolute) and quote every path. Start the job
  once using the launch guidance in `process-discipline`. Use the same
  log-and-status wrapper in the Bash tool's `run_in_background` call or in
  the tmux launcher script. The subshell keeps `exit`, `cd` and pipelines
  inside the command from skipping the status. Capture a nonzero status with
  `|| rc=$?` so the launcher still writes the status file under `set -e`:
  `D=/tmp; rm -f "$D/mv-NAME.rc"; rc=0; ( set -o pipefail; cmd ) > "$D/mv-NAME.log" 2>&1 || rc=$?; printf '%s\n' "$rc" > "$D/mv-NAME.rc"`.
  For either launch method, wait and report progress in the same call:
  `D=/tmp; end=$((SECONDS+170)); until [ -s "$D/mv-NAME.rc" ] || [ $SECONDS -ge $end ]; do sleep 5; done; cat "$D/mv-NAME.rc" 2>/dev/null || echo pending; wc -c < "$D/mv-NAME.log"; tail -c 300 "$D/mv-NAME.log"`
  as a Bash call with `timeout: 200000` (`timeout(1)` does not exist on stock
  macOS). Read the byte count and tail against the rules in
  the `process-discipline` skill: a build or test run whose log has not grown for two
  slices is hung (a job that idles by design is healthy), repeating lines are a
  crashloop; act on it, do not keep waiting. When the rc file
  holds a number, it is the command's exit status (non-zero means it failed).
  The loop's own deadline bounds the call; the tool timeout is only a backstop
  that may kill the call or move it to the background (stop any backgrounded
  waiter before starting another).
- **A subagent's heartbeat is that loop, with the log check.** `watch-background.sh` tells a session
  to arm a Monitor; a payload carrying an `agent_id` (a subagent's call) gets the
  slice advice instead and is not recorded for the parent's Stop check. A subagent without Monitor (the `reviewer`) keeps the
  slice loop instead.
- **A Codex job's log shows start-up errors and its rc file the exit status, but not progress** (its stdout is redirected, the work is in its rollout): in each slice also print `~/.megavibe/scripts/codex-progress.sh --file <its rollout> --brief` (idle time, size, last assistant message; find the file once with `--path --cwd <its -C dir> --since <start epoch>`); see the `delegation` skill, "Watching a Codex job".
- **Waits over about 35 minutes belong to the parent** (a heuristic: a slice
  costs about 0.035 of the context per minute at 0.1x, a cold re-write 1.25).
  The parent starts and awaits such a job, if its own cache lifetime is longer,
  and briefs the subagent only for what follows. A subagent that finds itself
  waiting that long reports the exact command, its log path, its rc path and
  its tmux session name if applicable, then stops waiting. A tmux job can
  keep running after the subagent returns or the Claude session exits. The
  parent takes over the wait if the job is still running. Confirm the old job has stopped before
  restarting it, or two copies write the same outputs. Waits under about
  2.5 minutes fit in one slice.

## What NOT to do

- Don't spin out tasks that need to import from each other's new code (they'd fail)
- Don't spin out tasks that both need to update a shared file (index.ts, types.d.ts, package.json)
- Don't use `isolation: "worktree"` unless you actually need merge-based conflict resolution
- Don't add file-locking infrastructure — the plan IS the lock table (the one exception is the per-clone lock on Git worktree metadata above)
- Don't spin out if you'll spend more time partitioning than just doing the work sequentially
- Don't reformat existing TASKS.md rows to match the spinout format — append a new section
