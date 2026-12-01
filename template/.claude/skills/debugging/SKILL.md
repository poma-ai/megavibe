---
name: debugging
description: Debugging a bug, regression or flaky result that is not obvious on first read.
---

# Debugging

A loop that goes red on this bug finds the cause, because every later step only consumes its signal. Without one, reading code produces plausible stories. Spend the effort on the loop first.

## 1. Build the loop

Pick the cheapest that reaches the bug, in this order:

1. A failing test at the narrowest seam that still reaches it.
2. A command with a fixture input, diffing output against a known-good result.
3. A recorded real input (payload, event, log) replayed through the code path alone.
4. A bisection: `git bisect run` over a script that exits 0 (good), 1 (bad) or 125 (cannot test this commit: skip), with a guard that turns any other status into 125, because git reads 2 to 127 as bad and 126 or 127 (script not runnable) would blame an innocent commit, in its own detached worktree (`git worktree add --detach <path outside the repo>`), never in a dirty or shared checkout: bisect moves HEAD for every session using that directory. Clean up with `git worktree remove`; one dirtied by build output is deleted as a directory (to the Trash) followed by `git worktree prune`.
5. A differential run: same input through the old and new version (each in a worktree as in 4, or from `git archive`), or two configs.
6. A throwaway harness around one function or one hook.
7. A script that drives a person through the manual steps and captures what they see. Last resort.

Run shell the way the product runs it: the same interpreter, `env -i` plus the real PATH, the real working directory. An interactive shell has aliases and functions the script will not have (a `find` that resolves to `bfs` accepted an option `/usr/bin/find` rejected).

Tighten it: faster, a sharper assertion on the symptom (not "did not crash"), deterministic (pin time and seed, isolate the filesystem). A flaky bug needs a higher reproduction rate, not a clean repro: loop the trigger 100 times, add load, narrow timing windows.

Done when you can name one command you already ran, show its output, and it fails on this bug. If you cannot build one, say so, list what you tried, and ask the user for access, a captured artifact or permission to instrument.

## 2. Find the cause

List two to five hypotheses, each with the observation that would falsify it. Change one variable per run. Instrument at the boundary between the last good and first bad state. For `set -e` scripts, check every pipeline that can exit non-zero on a legitimate empty result.

## 3. Fix

The bug report names a symptom. Check the other callers of what you are changing: if they share the defect, fix the shared function once. Keep the red loop as the regression check (a test where the project has a test practice, otherwise the script, noted in the commit).

## 4. Verify

The loop goes green, the original reported scenario works end to end, and nothing the loop did not cover was touched. A fix confirmed only by reasoning is a hypothesis. If the bug taught something general, add a line to `.agent/LESSONS.md` where `.agent/` exists.

## Boundaries

- Redact secrets in every command, output and artifact you show or save (`<REDACTED>`). Drive loops from environment variables.
- A bug in a live production system, or a loop that would send requests to one, loads `prod-access-discipline` first.
