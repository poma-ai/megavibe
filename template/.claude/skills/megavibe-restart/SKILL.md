---
name: megavibe-restart
disable-model-invocation: true
user-invocable: true
description: Save background work, update megavibe and resume this exact conversation, optionally on another model or effort
argument-hint: "[--model MODEL] [--effort LEVEL]"
---

# Megavibe Restart

Start this skill only when the user types `/megavibe-restart`. The model may offer the command, but must not invoke the skill itself.

Update megavibe and resume this conversation with new hooks, rules, and skills.

1. Check your own transcript for running tasks you started in this session
   (Bash `run_in_background`, async agents, Monitors, and named tmux sessions).
   Check this session's harness task list when available and verify any tmux
   sessions by name. List the running tasks, say which end with the session,
   and name the tmux jobs that keep running after `/exit`. Identify any verified
   job-specific lifecycle exceptions. If you cannot establish the list, say so.

2. Prepare this session’s handover and scoped restart marker:

```bash
bash "${MEGAVIBE_HOME:-$HOME/.megavibe}/scripts/restart.sh" request
```

If the user typed `--model MODEL` and/or `--effort LEVEL` after the command
(arguments: $ARGUMENTS), pass them as a switch instead, leaving out what was
not given:

```bash
MEGAVIBE_SWITCH_MODEL='MODEL' MEGAVIBE_SWITCH_EFFORT='LEVEL' bash "${MEGAVIBE_HOME:-$HOME/.megavibe}/scripts/restart.sh" request
```

Put each value in single quotes as shown; a value that is not a plain model
name or effort level is refused by the helper.

The conversation then resumes with that model and effort. When the model
changes, the launcher first compacts the conversation headless with the
model it ran on (so the new model reads a summary, not the whole
transcript) and starts the resumed session with `/rehydrate`; if that
model is unknown or the compaction fails, it says so and switches without
compacting. Use model names the `claude --model` flag takes (`sonnet`,
`opus`, `claude-sonnet-5-5`). Any other argument: tell the user and stop.

The helper prints the handover path under `.agent/sessions/<session id>/`.
Read it. It records task IDs, start times, safe local output paths and
observed executable names, with command arguments and environment omitted.
Survival labels are expectations only; verify each PID and start time.
Observations can be incomplete and do not prove an unlisted job stopped.

3. **Append your own notes to that file before exiting.** Include non-megavibe
background work the handover capture cannot explain: scheduled prompts you created
(including `/watch`), Monitor heartbeats, servers started for tests, long jobs
in named tmux sessions, and anything detached. For each, write its purpose,
task ID/PID/tmux name, output location, how to check it, and how to restart or
re-arm it if still needed. Do not include credentials or environment values.
Do not blindly relaunch a job that may survive.

4. Repeat the task check in step 1 before asking the user to exit. Then say:

> Handover saved. When ready, type `/exit` to complete the restart. The wrapper updates,
> syncs hooks/rules/skills, and resumes this conversation by session ID
> (on MODEL / at LEVEL, when a switch was given).

Do not exit Claude programmatically from this skill. The user types `/exit`.
If the helper cannot establish the exact ID or the launcher is too old,
it reports a skipped restart in one line. Do not tell the user a restart is
armed after a failure: restart that conversation manually once instead.
To cancel an armed request, run the helper with `cancel <session id>`.

At SessionEnd the helper refreshes machine evidence while preserving your
notes. A matching successful capture and confirmed process exit permit the
replacement launch. Only that replacement’s SessionStart activates the reminder;
a failed launch stays `not-restarted`. The matching startup/resume shows it once (or a bounded summary pointing to the retained
file). Check each job's PID/start time and actual survival, re-arm its heartbeat
or restart it only if needed, and say which you dropped.

For several sessions, `megavibe restart-all` reports sessions requiring this
manual flow; `--others` excludes the caller. Automatic pane input is removed
because tmux cannot atomically verify Claude's editor and submit `/exit`.
