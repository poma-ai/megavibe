---
name: retro
description: Session retrospective that proposes improvements to the agent's environment (steering files, checks, hooks, skills), not to the code. User-typed only.
argument-hint: "[session id; default: this session]"
disable-model-invocation: true
---

# Retro

Read how a session went and propose changes to the environment that would have made it cheaper or more correct. The output is a ranked list of candidates. Leave steering files, hooks and lessons unchanged until the user picks.

## Steps

1. Pick the sources. A session id the user names must be a UUID (refuse anything else); with no id given and no `$CLAUDE_CODE_SESSION_ID`, list `ls -t "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"/projects/*/*.jsonl | head` and confirm the pick with the user; otherwise use the id given, else `$CLAUDE_CODE_SESSION_ID`. Locate the transcript by that exact id: `ls "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"/projects/*/<id>.jsonl` (quote the prefix, require exactly one match). Take the checkout from the transcript's own `cwd` field (`jq -r 'select(.cwd) | .cwd' <file> 2>/dev/null | head -1`; confirm it is an existing directory with `test -d` and ask the user when it is not), never from the project directory name: Claude Code replaces every character other than a letter or digit with `-`, so that name cannot be reversed. Use `.agent/events/` and `.agent/LESSONS.md` only from that checkout. Never read a whole transcript. Read metadata first (turn numbers, types, tool names, counts, total lines with `wc -l`). Read message text only through a suppressing filter, so nothing secret-shaped reaches tool output, one page at a time: set `$a` and `$b` to a transcript line range of at most 150 lines, read it, then move the range forward over the part of the session you are judging (a long session is read in several pages, not by its first records). A message's `content` is a string or an array of blocks, so select with `[input_line_number, .type, ((.message.content? // "" | if type=="string" then . else map(.text? // (if .type=="tool_result" then (.content | if type=="string" then . else map(.text? // empty) | join(" ") end) else empty end)) | join(" ") end))]` (the line number is the turn reference, and tool results carry the errors a retro needs) and send jq's stderr to `/dev/null` because jq echoes the offending input on an error: `jq -cR --argjson a <start> --argjson b <end> 'select(input_line_number > $a and input_line_number <= $b) | (fromjson? // empty) | <selector>' <file> 2>/dev/null | grep -viE 'authoriz|bearer|passw|secret|token|api[_-]?key|private key|credential|://[^ /]*:[^ /@]*@|(^|[ "\\]|\\n)(-u|--user)' | grep -vE '[A-Za-z0-9+/=_-]{40,}' | jq -c '.[2] |= .[0:400]'` drops every record (one JSON line each) that mentions a credential word or a `-u`/`--user` option or holds a 40-character token-like run. The last jq cuts each record's text to 400 characters AFTER the filters, so one large result cannot fill a page and a secret straddling the cut is still caught whole. Absolute paths and 40-hex commit ids also match that run, so a gap in the output does not mean nothing happened there. A page with no records at all is not proof of an empty range (jq errors are hidden): retry on a shorter range before concluding. A malformed line (for example a partial last record of a live session) is skipped, not fatal. The filter is best effort and misses secret shapes without a credential word (a bare key or password on its own): leave out any record you cannot show safely, and cite it by turn number. When counting tokens, deduplicate on `message.id` first: one reply writes one line per content block, each carrying the same usage.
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
