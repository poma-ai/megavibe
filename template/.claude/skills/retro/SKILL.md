---
name: retro
description: Session retrospective that proposes improvements to the agent's environment (steering files, checks, hooks, skills), not to the code. User-typed only.
disable-model-invocation: true
---

# Retro

Read how a session went and propose changes to the environment that would have made it cheaper or more correct. The output is a ranked list of candidates. Edit nothing until the user picks.

## Steps

1. Pick the sources: the session the user names, else the current one. Take the transcript (`~/.claude/projects/<project-slug>/<session-id>.jsonl`), `.agent/events/` and `.agent/LESSONS.md`. Read slices with `jq`, `grep` or `head`/`tail`, never a whole transcript. When counting tokens, deduplicate on `message.id` first: one reply writes one line per content block, each carrying the same usage.
2. Before judging any steering text, read the authoring rules in `.claude/rules/claude-md-authoring.md` (it applies to skills and the protocol too).
3. For each category below, collect candidates that have evidence in the sources: a turn, a path, a quoted correction. A category with no evidence yields nothing.
4. Rank by cost avoided per change and present them with reference codes (`F1`, `F2`, ...). Each carries the evidence, the proposed change and the file it lands in. Close with the one change worth doing first.

## Categories

- Navigation: the session spent many calls finding a file or fact. Candidate: a pointer in CLAUDE.md or the relevant skill, placed where the agent already looks.
- Automated checks: an error the agent made late that a test, linter, hook or CI job would have caught early. Read the project's own check command and CI workflow first. A check that exists but is unwired or broken is the finding, not a new one.
- Standards: classify the violation. A mechanical one (fixed pattern, banned call, file location) gets a deterministic check. A judgement call goes into the reviewer brief, not the implementer's always-loaded text: the implementer is under the most context pressure, the reviewer under the least.
- Steering size: instructions that are long, duplicated across files, or a no-op because the agent already does it by default. Candidate: cut, or move behind a pointer. Use this category whenever `template/CLAUDE.md` or a skill grew in the period.
- Recurring corrections: the same correction appears in LESSONS.md more than once, or twice in one session. Prose did not hold it. Candidate: promote it to a hook or a check, and keep the lesson line as the reason.
- Tool economy: an expensive call whose output was mostly discarded. Candidate: a narrower command, a pipe, a wrapper.
- Information access: a fact the agent needed was unavailable (a log not teed, a service not readable). Candidate: grant read access or capture the output.

## Boundaries

- Do not edit steering files, add hooks or write lessons during the retro. Accepted candidates become their own change, with the usual review.
- Do not propose an addition to the eager protocol without naming what it replaces.
