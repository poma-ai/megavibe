---
name: retro
description: Session retrospective that proposes improvements to the agent's environment (steering files, checks, hooks, skills), not to the code. User-typed only.
argument-hint: "[session id; default: this session]"
disable-model-invocation: true
---

# Retro

Read how a session went and propose changes to the environment that would have made it cheaper or more correct. The output is a ranked list of candidates. Leave steering files, hooks and lessons unchanged until the user picks.

## Steps

1. Pick the sources: the session id the user names (a UUID; refuse anything else), else the current one (`$CLAUDE_CODE_SESSION_ID`). The transcript directory is `${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects/` plus the working directory with `/` and `.` replaced by `-`; `ls -t *.jsonl` there lists candidates newest first when the user gave no id and the variable is empty; confirm the pick with the user. A named id may belong to another checkout or worktree: find it with `ls ${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects/*/<id>.jsonl` and use `.agent/` files only from the checkout whose path that directory encodes. Take the transcript (`<that directory>/<session-id>.jsonl`), `.agent/events/` and `.agent/LESSONS.md`. Read metadata first (turn numbers, types, tool names, counts). Read message text only through a redacting pipe, so no secret reaches tool output: `jq -r '<selector>' | perl -pe 's/(bearer\s+)\S+/$1<REDACTED>/gi; s/((token|password|passwd|secret|api[_-]?key)["\x27]?\s*[:=]?\s*)\S+/$1<REDACTED>/gi; s/\b(gh[pousr]_|sk-|xox[a-z]-|AKIA)\S+/<REDACTED>/g'`, and leave out text the filter cannot make safe. Never read a whole transcript. When counting tokens, deduplicate on `message.id` first: one reply writes one line per content block, each carrying the same usage.
2. Before judging steering text, read `claude-md-authoring.md` (in `.claude/rules/`, the copy in a parent directory's `.claude/rules/`, or `~/.megavibe/template/.claude/rules/`). It applies to skills and the protocol too.
3. For each category below, collect candidates that have evidence in the sources: a turn, a path, a quoted correction. A category with no evidence yields nothing.
4. Rank by cost avoided per change and number them with reference codes (`F1`, `F2`, ...). Each carries the evidence, the proposed change and the file it lands in. Close with the one change worth doing first. Where the project has a `megavibe-deliverables/` folder, write the list to `megavibe-deliverables/<date>-retro.md` and log it in `STATUS.md`'s `Asked for` table, as the protocol requires of a requested retrospective; otherwise answer in chat.

## Categories

- Navigation: the session spent many calls finding a file or fact. Candidate: a pointer in CLAUDE.md or the relevant skill, placed where the agent already looks.
- Automated checks: an error the agent made late that a test, linter, hook or CI job would have caught early. Read the project's own check command and CI workflow first. A check that exists but is unwired or broken is the finding, not a new one.
- Standards: classify the violation. A mechanical one (fixed pattern, banned call, file location) gets a deterministic check. A judgement call goes into the reviewer brief, not the implementer's always-loaded text: the implementer is under the most context pressure, the reviewer under the least.
- Steering size: instructions that are long, duplicated across files, or a no-op because the agent already does it by default. Candidate: cut, or move behind a pointer. Use this category whenever the protocol, a project `CLAUDE.md` or a skill grew in the period.
- Recurring corrections: the same correction appears in LESSONS.md more than once, or twice in one session. Prose did not hold it. Candidate: promote it to a hook or a check, and keep the lesson line as the reason.
- Tool economy: an expensive call whose output was mostly discarded. Candidate: a narrower command, a pipe, a wrapper.
- Information access: a fact the agent needed was unavailable (a log not teed, a service not readable). Candidate: grant read access or capture the output.

## Boundaries

- Redact secrets, tokens and personal data in anything you quote, save or put in a deliverable or `STATUS.md` row (`<REDACTED>`). Transcripts contain pasted credentials: name an evidence turn by number instead of pasting it.
- Leave steering files, hooks and lessons unchanged during the retro. Accepted candidates become their own change, with the usual review.
- Pair every proposed addition to always-loaded text with what it replaces.
