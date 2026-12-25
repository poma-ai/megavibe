# CLAUDE.md — Megavibe Framework

This is the **meta-project**: the multi-agent orchestration framework itself. This CLAUDE.md governs work _on_ megavibe, not work _using_ megavibe (that's in `~/.claude/CLAUDE.md`).

## Project identity

Megavibe is a bootstrapper + protocol for AI-assisted development. It is NOT a software application — it's config, shell scripts, and markdown that get deployed _onto_ other projects. The core thesis: externalize all context to files, regenerate working context from the full log via AI subcontractors (Gemini or Codex, with automatic fallback), never rely on lossy compaction.

**There is no build step or package.json.** Shell regression tests live in `tests/`; run the tests relevant to a change, inspect the output, and confirm idempotency where applicable.

## File map

| File | Purpose | Change risk |
|------|---------|-------------|
| `megavibe` | CLI wrapper — setup + init + launch Claude | High — primary entry point |
| `install.sh` | One-command cross-platform install (`curl \| bash`) | Medium — bootstrap only |
| `setup.sh` | One-time machine bootstrapper (tools, MCP, CLI, protocol) | High — affects all users |
| `init.sh` | Per-project bootstrapper (.agent/, hooks, skills, settings) | High — affects all projects |
| `template/CLAUDE.md` | Core protocol — installed to `~/.claude/CLAUDE.md` | Critical — review required |
| `template/.claude/rules/*.md` | 3 protocol rules: `shared-memory` (eager stub), `deliverables` and `claude-md-authoring` (path-scoped, `paths:` front matter, load only when a matching file is read). Every unscoped rule is loaded into every session, so procedures belong in skills | Medium — review recommended |
| `template/.claude/skills/*/SKILL.md` | 8 slash-command skills (rehydrate, catchup, doc-review, megavibe-restart, clip, init-feature, finish-feature, watch) and 6 procedure skills loaded on demand by their description (delegation, spinouts, process-discipline, prod-access-discipline, compaction-lifecycle, disk-and-trash; moved out of the eager rules and protocol, bodies verbatim). The protocol keeps each invariant plus a "load the X skill before Y" pointer | Medium — protocol text, review required |
| `template/sr-style.md` | Communication-style prompt, layered via `--append-system-prompt` on every launch | Medium — affects every session |
| `template/statusline.sh` | Context usage progress bar | Low |
| `template/.claude/settings.json` | Hook registrations template | Medium — when hooks change |
| `template/.claude/hooks/*.sh` | Hook scripts template (canonical list in init.sh) | Medium |
| `scripts/guard-run.sh` | Runs the blocking PreToolUse guards from the project or the installed template and blocks the tool call if both copies are unavailable | High — guard dispatch |
| `template/.claude/hooks/rules-dedupe.sh`, `tests/rules-dedupe.test.sh` | One copy of the megavibe rules per directory tree: Claude Code loads parent directories' `.claude/rules/` too, so a project nested in a megavibe parent keeps no copy of the rules the parent carries (run by `init.sh` and on SessionStart startup/resume). Deletes only untracked, regular copies identical to the template (any content under `init.sh`, which always overwrote them); under `--init` it also removes untracked, regular copies of rule files megavibe retired (now skills) whose first heading is megavibe's, in the project and in megavibe parents | Medium — deletes files |
| `template/.claude/agents/summarizer.md` | Summarization agent (sonnet) — called by allocation or fallback per the `delegation` skill | Low — rarely changes |
| `template/.claude/agents/reviewer.md` | The independent reviewer (Sonnet at high effort, fresh context, runs things) — always available and never switchable off; called when allocated or required by the floor in `template/.claude/skills/delegation/SKILL.md` | Medium — affects every review |
| `scripts/reviewers.sh` | The `MEGAVIBE_REVIEWERS` allow-list — which of non-negotiable 4's reviewers are switched on. Consulted by the review scripts **only under `--as-reviewer`** (they are also the general Codex/Gemini transport), and by `on-session-start.sh`. Front end: `megavibe reviewers` | Medium — gates every review |
| `scripts/gemini-review.sh` | Gemini via direct API with `thinkingLevel: low` — the only Gemini path that returns complete reviews on 3.x; installed to `~/.megavibe/scripts/`. `--fallback` is what lets it review at all in the default set. Outside a review it is the rationed no-Codex alternative: refuses while Codex is usable (exit 4), flash-lite only, reserved-before-sent daily call/$/input caps with a ledger (exit 5), `--budget` | Medium — spends money |
| `scripts/codex-review.sh` | The primary backend for reviews, re-hydration and large context, over `codex exec`. `--model`/`--effort` override the user's `~/.codex/config.toml` per call — used for summarising; reviews leave `--effort` off and `--model` off except to select different Codex models for a ship pair | Medium |
| `scripts/codex-job.sh`, `tests/codex-job.test.sh` | Starts a Codex WORK job (implementation, fix round, measurement), not a review. `--model` and `--effort` are required (above high refused; high needs `--why`). Both usage windows are shown before the start. The prompt goes on stdin with a rule appended: no typing into terminal panes, no messages to other sessions. The worker-env.sh allow-list is used unless `--inherit-env`. The job runs in its own process group, which SIGTERM/HUP (and SIGINT in the foreground) stop as a whole. Writes a JSONL ledger with model, effort and reason. No parallel cap: how many jobs run is the caller's judgement. The delegation skill points work jobs at it | Medium — can orphan a job on SIGKILL |
| `.claude/hooks/*.sh` | Live hooks for THIS repo (copied from template) | Should mirror template |
| `.claude/rules/*.md` | Live rules for THIS repo (copied from template; empty when a megavibe parent such as `~/dev` carries them, see `rules-dedupe.sh`) | Should mirror template |
| `.claude/agents/*.md` | Live agents for THIS repo (copied from template) | Should mirror template |
| `scripts/google-oauth-mint.sh` | Per-user Google OAuth refresh token for scopes a gcloud login does not carry (Ads, Workspace Admin, GA4 Admin). Loopback consent, token 0600 in ~/.config. `groupwrite` is a WRITE scope — see the header | Medium — touches credentials |
| `scripts/mint-gemini-key.sh`, `pick-gemini-model.sh` | Admin-side Gemini key minting on the billed project (now the default; `--free-tier` opts into the dropped mode), and flash-model probing. Free-tier keys are 20 req/day and train on prompts — not a backend | Medium — touches credentials |
| `scripts/usage-route.sh`, `template/.claude/hooks/usage-advisory.sh`, `template/statusline.sh` | Subscription-first routing. The statusline logs account-wide Claude usage to `~/.megavibe/usage/claude.jsonl`; `usage-route.sh` turns it into a band (over / normal / under, with hysteresis) that `megavibe` applies as `--model`/`--effort` on a fresh launch only and the hook relays to subagent choices. Any user choice, missing data or a reset window means no effect (a stale reading inside a live window can still raise `over`, never `under`). Also: the launcher bars API billing unless `MEGAVIBE_ALLOW_API_BILLING=1`. `usage-route.sh codex|balance` apply the same bands to the Codex weekly record and compare actual daily budgets, as advice only. Detail: README "Subscription-first routing" | High — changes the model a session starts on |
| `scripts/user-default.py`, `tests/user-default.test.sh` | Watches the user-level `model` / `effortLevel` / `modelSettings.<model>.effortLevel` in the Claude user settings (`MEGAVIBE_USER_SETTINGS`, else `$CLAUDE_CONFIG_DIR`, else `~/.claude`; the router reads the same file) (what `/model` and `/effort` save unless "this session only" is picked): one line at each launch when one was set or changed since the last launch (state in `~/.megavibe/state/`), `megavibe default [clear [model|effort]]` to show or remove them (backup, atomic write, refuses invalid JSON), opt-in `MEGAVIBE_DEFAULT_AUTOCLEAR=1`. README "Subscription-first routing" | Medium — rewrites the user's Claude settings on `clear` or opt-in |
| `scripts/usage-probe.sh`, `usage-route.sh forecast`, `tests/usage-forecast.test.sh`, `tests/statusline-usage.test.sh` (the statusline's `claude-shape.json` record and `usage-route.sh windows`) | Elapsed-window usage forecast and actual daily budget (target 95) reported by `usage-route.sh forecast`; balance, the advisory hook and `tick.sh` lead with the budget and flag scheduled first-day forecasts as unreliable. Sprint retains its recent-pace checks; bands still use the straight line. `usage-probe.sh` keeps the Codex reading fresh: `template/node/node.sh` calls `run --every 30` when `pa.on` is set (the PA's Mac); no PA, no probe, and no scheduler of its own. README "Recent-pace forecast" | Medium — feeds allocation; the probe makes a paid call on PA Macs |
| `usage-route.sh redeemed`, `megavibe usage redeemed`, `tests/usage-redeemed.test.sh` | Redeemed reset credits: an explicit mark (one line in `~/.megavibe/usage/<provider>-redeemed.jsonl`, with each session's last value before it) after which the router reads the use since the mark from sessions that have refreshed since the credit; the forecast splits the window at marks. No mark: byte-identical output. README "Redeemed reset credits" | Medium — changes used, band and forecast after a mark |
| `usage-route.sh sprint` / `sprint-advice`, `tests/usage-sprint.test.sh` | End-of-window sprint: in a weekly window's last 4 hours with at least two points of room below the sprint target (99%), an advice sentence (relayed by `usage-advisory.sh`) to put that subscription's top tier on the hardest open work; the one exception to the 95% target, stated in the `delegation` skill. Advice only: no band, launch or balance decision reads it. README "End-of-window sprint" | Medium — steers allocation |
| `scripts/scratch-volume.py`, `tests/scratch-volume.test.sh` | Selects a private scratch base when the launcher starts on another volume and records the mount. The shared root list discovers safe roots from the current project and the volume registry. | Medium |
| `scripts/project-storage.py`, `scripts/git-size-guard.py`, `scripts/git-incoming.py`, `scripts/disk-snapshots.py`, `scripts/disk-watch.sh`, `scripts/attendance.py`, `tests/disk-hygiene.test.sh`, `tests/trash-gate.test.sh` | Project-volume storage and footprint receipts, auto-commit size guard, failed-push latch and explicit incoming-directory Trash cleanup, snapshot diagnostics and allocation admission (a slow Trash measurement warns from a background-refreshed cache, never refuses by timeout); the attendance check that refuses the Trash emptier before an unanswerable prompt. See README "Disk space" | High — allocation and Git/Trash boundaries |
| `scripts/disk-footprint.py`, `tests/scratch-footprint.test.sh` | Boot-volume allocation estimate for low-disk SessionStart warnings and `disk-watch.sh footprint`. Counts user scratch, attributed temp, and registered Megavibe worktrees under a three-second deadline. | Low |
| `scripts/scratch-root.sh`, `scripts/review-copy.sh`, `tests/scratch-root.test.sh`, `tests/review-copy.test.sh` | `scratch-root.sh` resolves the session temp root (`CLAUDE_CODE_TMPDIR` when usable, else the default) for the scripts that name it, and the trash emptier's harness regex accepts the moved cwd file; `review-copy.sh` is the cheap frozen copy that replaces `cp -R` of a repository (and removes it again, write-protected copies included) | Medium — the emptier's regex is the critical part |
| `scripts/scratch-own.sh`, `scratch-end.sh`, `tests/scratch-own.test.sh` | Identifies owned temp entries using session-marked review copies, post-stamp reviewer scratch with a recorded dead PID, and entries registered with `register [SID] PATH...` (defaults to `CLAUDE_CODE_SESSION_ID`). Reports other entries by size and age. Unit cleanup removes eligible attributed entries and clears eligible contents of the short session `TMPDIR`, keeping the directory and its `.sid` marker. SessionEnd can remove the whole short directory and also sweeps the session’s scratchpad across known roots. `scratch-orphans.sh` gives the startup sweep six seconds to remove scratch for ended sessions and old, unopened numbered pytest runs. `scratch-tmpdir.sh` registers custom Claude config directories at SessionStart for liveness checks across sessions. Damaged records, missing or unreadable registered config or sessions directories, unmatched `claude` processes, and inconclusive process scans suspend session scratch cleanup. | High — deletes scratch |
| `scripts/disk-watch.sh`, `disk-check.sh`, `disk-midsession.sh`, `log-tool-event.sh`, `watch-background.sh`, `tests/scratch-budget.test.sh`, `tests/disk-midsession.test.sh`, `tests/project-storage.test.sh` | Two-volume free-space watch and session scratch budget. Periodic reports start at 2 GiB and repeat after another GiB, with the three largest other temp entries on a low volume. Stop blocks the main thread on a validated overage, including with an incomplete storage registry, with a 256 MiB growth latch. `MEGAVIBE_DISK_WATCH=0` disables the checks. The growth log (`disk-growth.py`, `tests/disk-growth.test.sh`, `README-disk-growth.md`, `disk-watch.sh growth`) is read-only: the hook records free space only, `growth scan` measures the watched directories on demand. See README "Session scratch" | Medium — can block Stop |
| `template/.claude/hooks/pr-review-overlap.sh`, `tests/pr-review-overlap.test.sh` | Advisory nudge before `gh pr review`/`gh pr comment` or a `gh api` write to a pull request's reviews or comments, when the same GitHub account already reviewed or commented on that pull request in the last hours (two sessions answering one review request). Matches the command shape with one bounded regex, 2 s deadline, never denies; `MEGAVIBE_OVERLAP_CHECK=0` switches it off | Low — advisory only |
| `template/.claude/hooks/ledger-path.sh`, `tests/ledger-hooks.test.sh` | The project's ledger (opt-in system of record for tasks and decisions) for the hooks that count, name or date it. Asks with bash builtins whether any `ledger` entry is in reach (may say yes too often, never no where `scripts/ledger.py` finds one) and only then runs `ledger.py where` (2 s at most) or `counts` (5 s); the rules live in `ledger.py` alone. Sourced by `log-tool-event.sh`, `compaction-autopilot.sh`, `on-session-start.sh`, `on-compact.sh`, `on-pre-compact.sh`, `compact-readiness.sh` and the launcher (its open-work line). README "Ledger" | Medium — runs after every tool call |
| `tests/approval-away.test.py` (the approval settings block, the same text in `block-dangerous-bash.sh` and `block-public-push.sh`) | `MEGAVIBE_APPROVAL_AWAY=deny`: ask becomes deny when nobody attends. The guards build their question first and the block works on the finished text: no setting, output or failure may turn an ask or a deny into an allow, and a fault leaves the question (the test injects faults). README "Refuse instead of asking" | High — approval prompts |
| `scripts/approval-verdict.py`, `tests/approval-verdict.test.py` | `MEGAVIBE_APPROVAL_VERDICT=1`: a model's one-line reading on top of the same questions, from one isolated call, under the same invariant. Keep it free of state, logs and settings files. README "A model's reading on top of a question" | High — approval prompts |
| `scripts/trash.sh`, `scripts/trash-review.py`, `template/.claude/hooks/trash-watch.sh`, `tests/trash.test.sh`, `tests/trash-arrival.test.sh`, `tests/trash-identity.test.sh` | Trash ledger and review: `rm` runs as `trash.sh` (rmtrash plus a ledger line per item), arrival rules mark safe scratch droppable, a queued worker copies backups and classifies unsure metadata, and the hook asks only about unresolved unsure/restore-candidates at 1024 MB or at 100 MB with an item older than seven days, honours explicit attendance before payload or entrypoint inference and stamps only emitted notices, an item counts unless a complete no-follow, device-bounded identity scan of its Trash finds it gone (moved or renamed items count where found; anything undecidable counts at its recorded size as unverified and only Keep applies to it), `trash-review.py apply` restores, keeps, backs up or marks droppable; it never deletes. The real-delete guard in `block-dangerous-bash.sh` is its other half; the remote-delete guard in the same hook (`tests/remote-delete.test.sh`) sends deletes inside `ssh`/`sftp`/`rsync --delete` to the permission prompt, since a remote host has no Trash | High — moves user files |
| `scripts/trash-empty.sh`, `template/.claude/hooks/block-permission-hooks.sh`, its gate in `block-dangerous-bash.sh`, the ask-rule merge and `--trash-greenlight-managed` in `setup.sh` | The Trash-emptying path: empties what arrival classification or the review marked droppable (or `--all`), and runs only behind a `permissions.ask` prompt (honoured under bypass, forwarded to the phone). The lock is the script, not the hook: it exits 5 unless its ancestors are Anthropic's signed `claude` (codesign on the live pid) and the harness shell below it, with the measured command-line shape, was given exactly `~/.megavibe/scripts/trash-empty.sh [--all]` (it reads that shell's command line with `ps`; spellings no regex list can finish, like `cd -P … && ./tr*h-e*`, cannot pass). That proves Claude Code's shell was given the approved command, not that a human answered: a `PermissionRequest` hook can answer for the user, so the script exits 6 while one is visible in a settings file and `block-permission-hooks.sh` (plus a text rule in `block-dangerous-bash.sh`) refuses writing one; plugins, frontmatter hooks, a second `claude` with other settings and the agent's own deleting code stay a documented boundary. The script runs under `#!/bin/bash -p` with a fixed PATH and a wiped environment, and deletes through one embedded python program that works relative to a pinned `~/.Trash` descriptor. Permission repair is scoped to droppable selections and uses file descriptors without following symlinks. The hook is the first net: it lets exactly that spelling through and refuses other Bash text that names the script (`trash-e…`; so `git add` that file by name, `bash -n`, `grep` and commit messages naming it are over-blocked: use `git add scripts/`, a directory loop, the Read tool, `git commit -F`). Never give the script an env knob, a `--yes`, or a `trash-review.py` subcommand (`python3` is allowed and typable), never add a "human at a terminal" path (an agent can open a Terminal window), and keep tests on the marked one-line test points (`# TE_*`). README "Trash greenlight" | Critical : destructive path |
| `scripts/effort-cap.sh`, `tests/effort-cap.test.sh` | Opt-in `MEGAVIBE_EFFORT_CAP` (low, medium or high) for the headless workers: run by `codex-review.sh`, `claude-review.sh`, `codex-job.sh`, `amass.sh` and `context-watcher.py` only when the variable is set; an empty answer or a failure keeps the effort. README "Subscription-first routing" | Low — opt-in |
| `scripts/worker-env.sh`, `tests/worker-env.test.sh` | The allow-list environment every model worker megavibe starts gets (`env -i` plus PATH, HOME, locale, TMPDIR, proxies, CA files, the CLI's config dir; `CODEX_API_KEY` to codex only; `ZDOTDIR=/var/empty`), the `MEGAVIBE_REVIEWER_ENV_PASS` pass-through (logged by name, credential-like names refused), the Codex sandbox policy (`allow_login_shell=false`, KEY/SECRET/TOKEN names out of commands) and the brief note. Sourced by `codex-review.sh`, `claude-review.sh`, `codex-job.sh`, `usage-probe.sh`; run as a command by `context-watcher.py`. A wrapper without it refuses to start a worker. The test plants canaries and runs every wrapper against stub CLIs | High — what a worker's commands can print |
| `template/.claude/hooks/env-dump-guard.sh`, `tests/env-dump-guard.test.sh` | PreToolUse: refuses a Bash command that prints the whole environment into the tool result (`env`/`printenv` with nothing to run, `env NAME=`, bare `export`/`set`/`declare -p`/`-x`) unless redirected to a file (a pipe is refused); reading one named variable still works; heredoc bodies and quoted text are not inspected. The refusal shows only the blocked command name. PreToolUse runs through the guard runner when installed. PostToolUse and PostToolUseFailure run directly and report an environment dump in a Bash result, a failed call's included, by variable name only. Runs in every project; `"MEGAVIBE_ENV_DUMP_GUARD": "0"` in the user's own `~/.claude/settings.json` env block switches it off (a bare export, an inline prefix or a project's settings files do not) | Medium — can refuse a Bash call |
| `template/.claude/hooks/cloud-token.sh` | Keeps `kubectl` and `gcloud` carrying a freshly minted token so a non-interactive session never asks for an interactive login. Inert until `~/.megavibe/personal/cloud-token.conf` exists | Medium — touches credentials |
| `scripts/tick.sh`, `scripts/claude-auth-check.sh`, `template/.claude/skills/watch/SKILL.md` | Unattended windows. `tick.sh` is one deterministic watch tick (PRs updated and reviews and comments from others on the watched repos since the last tick, review requests addressed to you, Linear comments, orphaned sessions (`sessions.sh --status`), the login lifetime, both subscriptions' usage; first line `NEEDS ACTION (n)` or `quiet`, plus `INCOMPLETE` when a call failed or was truncated, in which case the window is kept; config in `~/.megavibe/personal/tick.conf`, window state in `~/.megavibe/tick/`), scheduled in a session by `/watch` through Claude Code's cron; `megavibe tick` runs one. `claude-auth-check.sh` reads the login expiry from `claude auth status` (the keychain entry or `~/.claude/.credentials.json` only as a fallback, where a stale record is unknown, never expired) and warns when the login will not outlast the horizon; `on-session-start.sh` carries its line, `megavibe auth` runs it. Never prints a secret; a failed `gh`/Linear call is reported, not retried. README "Unattended windows" | Medium — reads credentials metadata; network calls |
| `scripts/sessions.sh`, the `record_launch` block of `megavibe`, `tests/launch-record.test.sh`, `tests/sessions.test.sh` | Session tree and orphans. The wrapper writes `~/.megavibe/launches/<claude pid>.json` (pid, parent session, parent pid and cwd, start time) after each `claude` launch; `megavibe sessions [--orphans]` joins it to Claude's session registry by pid (start times must agree) and flags live sessions whose launcher session has ended (a parent not found by pid or id, with a newer non-sibling session in its recorded cwd, is "not found": told apart from "ended" by `--orphans` only; `--status` counts both); `on-session-start.sh` shows an "Orphaned sessions" row only when there are any. `MEGAVIBE_PARENT_SESSION` is read once at the top of the wrapper and unset (claude and its tools must not inherit it); an inherited `CLAUDE_CODE_SESSION_ID` is believed only when an ancestor is that session's registry entry. README "Launch records" | Medium — the launch path; read-only elsewhere |
| `scripts/ledger.py`, `tests/ledger.test.sh` | `megavibe ledger ...`: the opt-in system of record, a `ledger/` folder with `ledger.json` and one JSON file per decision, task or question. Other tools may write the same files: unknown fields must survive every write, every writer takes the flock on `.lock`, writes are temp file plus rename, and nothing is deleted. README "Ledger" | Medium — writes the user's records |
| `scripts/second-opinion.sh`, `scripts/deliverables-index.sh`, `tests/deliverables-where.test.sh` | Second opinion on a hard problem (Codex gpt-6-astra, high effort, scratch dir); the phone-copy ledger and `INDEX.md` for `megavibe-deliverables/` (SendUserFile bookkeeping), plus the project registry (`~/.megavibe/state/projects.list`, appended by `on-session-start.sh`), `where <name|path>` and the wrong-project `check` that `after-edit.sh` runs. Installed to `~/.megavibe/scripts/` by `setup.sh` | Low — advice and bookkeeping |
| `template/.claude/shared-memory-full.md` | Long shared-knowledge routing text, loaded on demand by the `rules/shared-memory.md` stub, only when a value is printed or the user asks why it is not working (about 440-480 tokens with the one-line protocol bullet, estimated from byte count; the eager cost when no `MEGAVIBE_MEMORY_*` server is set). The stub reads only `~/.megavibe/template/.claude/shared-memory-full.md`; the project copy `init.sh` still installs to `.claude/` (and `.gitignore` ignores) is not read by anything (not in `rules/`, which loads eagerly) | Critical — review required |
| `scripts/memory-config.sh` | Prints the `MEGAVIBE_MEMORY_*` values a session may trust, read only from the user-level `~/.claude/settings.json` (found through `$HOME`, which is not defended since `~` in the rule expands from it too; process env, cwd and git state are deliberately ignored because a cloned repo can steer them) and only when plain tokens. `rules/shared-memory.md` runs it instead of reading the env. `megavibe memory` (list/set/unset, in `megavibe`) edits the same file with quoted values. Tests: `tests/memory-config.test.sh`, `tests/repo-id.test.sh`, `tests/memory-set.test.sh` | High — trust boundary for shared memory |
| `scripts/repo-id.sh` | Prints the normalized `org/name` repo id from the `upstream`/`origin` remote; the label for shared-memory entries (`rules/shared-memory.md`). Exit 1 = no usable remote, an id equal to a shared label, or `memory-config.sh` missing beside it | Low — read-only |
| `scripts/amass-gate.sh` | The sweep before a reader round, enforced: `codex-review.sh` and `claude-review.sh` call `check` under `--as-reviewer` and exit 6 without an `amass.sh run` for this directory (`$PWD`; legacy rows by basename) with at least one successful call in the ledger within `MEGAVIBE_AMASS_GATE_MINS` (120) and, in git, of the same content (the run row's `fingerprint`: a tree hash of the tracked files, every `.agent/` and `megavibe-deliverables/` left out, taken when the sweep froze its input), or a `--no-amass` waiver for that one call: only `oversize` and `prose` (checked against the reviewer's files) or `hotfix` (owed sweep shown by `status` in `on-session-start.sh` and `tick.sh`); any other reason exits 2. `MEGAVIBE_AMASS_GATE=0` is the off switch; a missing jq, an unreadable ledger or an unwritable one (waiver) warns and fails open. The `reviewer` subagent is not gated (a known gap). Tests: `tests/amass-gate.test.sh`; `tests/claude-review.test.sh` sets the gate off | Medium — can refuse every review |
| `scripts/codex-progress.sh` | Reads a Codex job's real progress log (`~/.codex/sessions/.../rollout-*.jsonl`: path, size, idle time, last assistant messages and commands, `--brief` for a Monitor loop); `watch-background.sh` builds its heartbeat from it for background Codex commands. Read-only, bounded tail | Low — read-only |
| `template/.claude/hooks/block-public-push.sh`, `tests/public-push.test.sh` | Pre-push guard for public repositories: resolves the push target, looks its visibility up with `gh` (cached), scans a PUBLIC target's outgoing commits for home paths, token shapes, emails and the user's denylist (`~/.megavibe/personal/public-push.deny`), asks on hits, on unknown visibility and on a public repository missing from the user's known-public list (`public-push.known-public`), and denies with a re-issue instruction where it could not see the push (chains, variables, an unresolvable `-C`/`--git-dir`/`--work-tree`). The text a `gh` command publishes (pull requests, issues, comments, reviews, releases, `gh api` writes) is scanned the same way on a public target; a text it cannot see is denied with the instruction to pass a file; a session link or `Claude-Session:` trailer in a message or text bound for a public repository is denied outright (a commit another remote already holds, or a tag on one, asks). Override only through the launch environment, never an inline prefix. Fails open on its own errors until the target is known to be public, then asks | Medium — can prompt on or refuse a push |
| `scripts/leak-scan.sh` | Pre-push check that this PUBLIC repo publishes no secrets/internal identifiers, and nothing that only works inside one company | Low — read-only |
| `THIRD_PARTY_NOTICES.md` | MIT notices for the two upstreams `sr-style.md` adapts | Low — licensing |
| `README-watcher.md` | Context-watcher detail | Low |
| `README-delegation-measurements.md` | Evidence and history moved out of the `delegation` skill (measurements, A/B notes, cache-heartbeat numbers); read only when a rule there points at it | Low |
| `README-compaction-readiness.md` | Full semantics of `compact-readiness.sh` (moved out of `template/CLAUDE.md`); read only when its short rule there points at it | Low |
| `scripts/megavibe-node.sh`, `template/node/` (`node.sh`, `pa-start.sh`, `CLAUDE.md`, `memory.gitignore`), `tests/node.test.sh`, `tests/node-lock.test.sh`, `tests/node-restart.test.sh`, `tests/node-sessions.test.sh`, `README-node.md` | Opt-in node (`megavibe node ...`): a LaunchAgent keeps a thin node session and, where `pa.on` is set, the PA alive in tmux; syncs the PA's memory repo (push on the writer, ff-only pull on a standby, never while a PA runs there); `takeover`/`handback`. `pa-start.sh` is the ONE PA launcher, also used by `megavibe assistant`: it resumes the conversation recorded in `node/pa.session` under the fixed name `Personal Assistant` and never starts a second PA. `megavibe node session ...` is the register of started repo sessions (`node/sessions/`, liveness = a tmux window user option); its test runs a real tmux on a private `-L` server only, with no kill verb. Never runs `launchctl` itself (the guard in `block-dangerous-bash.sh` stays; `install` prints the line); never stops a session | Medium — starts paid sessions, rewrites the PA's notes folder |
| `.agent/` | Live context for developing megavibe itself | Continuous |
| `README.md` | Full documentation | When features change |

## Communication style prompt

`template/sr-style.md` is appended to every session's system prompt by the wrapper
(`--append-system-prompt`, non-destructive). Adapted from
github.com/disler/fixing-smartass-opus-5 (MIT); section 5 from
github.com/DietrichGebert/ponytail (MIT). Disable for one run with
`MEGAVIBE_STYLE=0 megavibe`.

Three gotchas:
- Upstream says "never add a co-author to a commit message" and this harness
  requires the `Co-authored-by` trailer. That rule is deliberately dropped; do not
  re-sync it from that upstream. Its deviations are marked `[mv]` in the file;
  the ponytail ones are in this file instead (next bullet), so `[mv]` is no longer
  a complete index of what was changed.
- It rides the wrapper's `diff -rq` template sync to `~/.megavibe/template/`, so it
  is user-level. `init.sh` does not deploy it into projects.
- Two upstreams now, so "re-sync from upstream" is ambiguous — check which section
  before touching one. Section 5 adapts selected ponytail guidance as prompt text
  (the ladder with its one-line rung, the scope step, the root-cause/caller rule,
  the test rule, the closing skipped/unchecked line, the never-trade list, the
  `SHORTCUT:` marker; re-checked against v5.2.0 on 2026-10-15); its rule files
  and skills for 20+ agents are a distribution problem megavibe does not have, and
  are deliberately not imported. Deviations: the test rule applies only where the
  project has a test practice, the closing skipped/unchecked line is for code
  changes and omittable, and hardware calibration is dropped from the never-trade
  list; ponytail's "shortest working diff
  wins" and "deletion over addition" are dropped — as absolutes they invite the
  under-delivery this harness forbids — and its `shortcut:` marker is upper-cased to
  `SHORTCUT:` so the convention does not depend on knowing that project.
- Section 5's three paragraphs after the ladder (unverified assumptions in a plan,
  nearby conventions, removing what the change made unused) are
  megavibe's own wording, not taken from either upstream.


## Critical invariants

1. **Idempotency is sacred.** Both `setup.sh` and `init.sh` must be safe to re-run. Every create/copy/install checks before writing. Test by running twice — second run must show all "skip" messages.

2. **Marker-based dedup and update.** `<!-- megavibe-v3 -->` and `<!-- /megavibe-v3 -->` bracket the protocol block in `template/CLAUDE.md`. The start marker prevents duplicate installs; the end marker enables `setup.sh` to surgically replace the block on re-run. Never remove or rename either marker. If bumping to v4, update both markers AND the grep patterns in `setup.sh`.

3. **Hook safety guards.** Every hook script must:
   - `[ -d ".agent" ] || exit 0` — no-op outside megavibe projects
   - `command -v jq &>/dev/null || exit 0` — graceful without jq
   - Never block Claude over infra issues (exit 0, not exit 2)
   - Exception: `block-dangerous-bash.sh`, `enforce-pr-format.sh`, `block-stray-working-context.sh`, `block-permission-hooks.sh` and `env-dump-guard.sh` exit 2 intentionally
   - Exception: `block-dangerous-bash.sh`, `rm-to-trash.sh`, `block-permission-hooks.sh` and `env-dump-guard.sh` intentionally run in every project (safety is universal), and `cloud-token.sh` does too (a reauth wall is not project-specific; it is inert until its config exists), so they skip the `.agent` guard

4. **Template/live parity.** `template/.claude/` and the repo's own `.claude/` should stay in sync. After editing a template hook, run `bash init.sh .` to sync the live copy.

5. **No project CLAUDE.md in template.** `init.sh` never touches a project's `CLAUDE.md`. The protocol lives user-level. Project CLAUDE.md is the user's domain.

## This repo is PUBLIC — check before you push

Two questions, every time, and the second one is the one that gets skipped:

1. **Is anything published that should not be?** Credentials, internal hostnames, GCP projects, colleagues' names, customer or property IDs, binaries. This repo ships credential-touching scripts and is written inside a company that has all of those lying around.
2. **Does any of it only make sense to us?** Hardcoded org defaults, internal tool names, workflows that assume our cluster. These are not leaks — they are what makes a published tool useless to the strangers it was published for. A stranger with a Claude subscription and nothing else must be able to `curl | bash` this and get a working setup.

Run `scripts/leak-scan.sh` before pushing anything that touches `scripts/`, `install.sh`, `setup.sh`, or docs. It fails the run on findings and prints `file:line` only — never the matched value, since a scanner that echoes a secret into a terminal or an agent transcript has moved the leak rather than found it.

Two gotchas worth holding even without reading the script:

- **History counts as published.** A secret deleted in a later commit is still served by GitHub at its blob URL, forever, and a force-push does not revoke it. Rotation is not optional at that point. The default scan reads all history; `--fast` skips it and is for tight loops only.
- **The org-coupling check is a REVIEW, not a verdict.** Legitimate `poma-ai` references exist — the repo URL, the licence, the poma-memory dependency — so it never fails the run. Read the lines it prints rather than trusting the exit code for that axis.

Accidentally publishing binaries or sensitive briefs can require a history rewrite; `scripts/leak-scan.sh` flags tracked binaries and `.gitignore` guards credential-shaped files.

## Verification protocol

Before committing changes to scripts or hooks:

```bash
# 1. Idempotency: run init.sh twice on a temp project
mkdir -p /tmp/mv-test && bash init.sh /tmp/mv-test
bash init.sh /tmp/mv-test  # hooks "synced", .agent/ files "skip"

# 2. Hook executability
ls -la /tmp/mv-test/.claude/hooks/*.sh  # all -rwxr-xr-x

# 3. Settings merge: pre-existing settings.json preserved
mkdir -p /tmp/mv-test2/.claude
echo '{"permissions":{"allow":["Read"]}}' > /tmp/mv-test2/.claude/settings.json
bash init.sh /tmp/mv-test2
# verify both original permissions AND megavibe hooks present

# 4. Marker detection
grep "megavibe-v3" ~/.claude/CLAUDE.md

# 5. Hook isolation: no-ops without .agent/
cd /tmp && echo '{}' | /path/to/hooks/log-tool-event.sh  # exits silently
```

For hook logic changes, test the specific scenario (counter nudge at 8 calls, rehydration flag set/clear, on-compact JSON output with special characters).

`atomic_install` is triplicated in `init.sh`, `setup.sh` and `megavibe`. If only one copy receives a fix, a stale copy can still abort `megavibe` at launch, so keep all three function bodies byte-identical and verify that their hashes match:

```bash
# 5b. Check that the three atomic_install bodies match.
for f in init.sh setup.sh megavibe; do
  printf '%s %s\n' "$f" "$(sed -n '/^atomic_install()/,/^}/p' "$f" | md5 -q)"
done   # all three hashes must match

```

```bash
# 6. Update propagation: just re-run the scripts
bash setup.sh                 # always updates protocol + statusline
bash init.sh /path/to/project # always syncs hooks from template
```

## Shell scripting conventions

- `set -euo pipefail` at top of every script
- `$()` not backticks; `"$VAR"` not `$VAR`
- `[[ ]]` for bash conditionals
- `jq` for JSON — never grep/sed on JSON
- Keep ordinary hook paths fast and local. Guarded publishing paths can perform visibility requests with a 12-second timeout and local content scans; document those costs separately.

## Protocol / template changes require second opinion

Changes to `template/CLAUDE.md` affect every downstream project. Before modifying:

1. **Independently review** the proposed change using the allocation and review tiers in `template/.claude/skills/delegation/SKILL.md`:
   - What could break for existing users?
   - Does it conflict with Claude Code built-in behavior?
   - Is the instruction clear enough that Claude will follow it?
2. **Test with a real project.** Apply the updated protocol, run a non-trivial task, confirm Claude follows the new rules.
3. **Update README.md** to reflect protocol changes.

For hook changes, ask Codex — it runs the script in a scratch-write sandbox (the project read-only, a throwaway directory writable, no network) — for edge cases (missing files, race conditions, unexpected input, shell quoting). A reviewer that only reads the diff is the measured failure mode here.

## Subcontractor model routing

| Scenario | Route | Why |
|----------|-------|-----|
| Reviewing protocol text changes | Allocate readers per `template/.claude/skills/delegation/SKILL.md`, "Two review tiers" | The protocol is critical; the same ship gate and availability/failure floor apply |
| Reviewing hook shell scripts | Allocate readers per `template/.claude/skills/delegation/SKILL.md`, "Two review tiers"; reviewers must run the scripts | Hooks are templates and may guard security or destructive paths; reading alone missed a P1 in every measured case |
| Intermediate round on ordinary code in a consuming project | One reader allocated per `template/.claude/skills/delegation/SKILL.md` | The same intermediate tier applies to critical work in this repo |
| Researching CLAUDE.md best practices, Claude Code features | Web search / Codex | Needs current community info |
| Comparing megavibe to alternatives | Codex, or Gemini for a very large input | Second opinion on architecture |
| README edits, prose polish, small script fixes | Handle directly | Not worth delegation overhead |

## Architecture decisions

| Decision | Rationale |
|----------|-----------|
| `.agent/` files, not Mem0 | Megavibe's `.agent/` + Claude Code's built-in auto-memory (`~/.claude/projects/.../memory/`) cover project + cross-session context. Mem0 would be a third layer with SaaS dependency, free-tier limits, and known bugs. |
| No swarms/antfarm | ~10 files of shell + markdown. Single-agent Claude is sufficient. Swarms add git worktree coordination for zero benefit at this scale. |
| Re-hydration by allocation in the `delegation` skill (`reviewers.sh digest-chain` supplies availability and failure fallbacks; Gemini rails in `gemini-review.sh`) | Measured 2026-09-18 on the same 196 KB input: Codex `gpt-5.6-terra` at low effort, 23 s; Claude `summarizer`, 87 s and the richest output but 125K tokens of the calling session's own quota; Gemini flash-lite, 9 s and the thinnest, and the only one billed per token. Codex can take this work on plan tokens when its plan has room. Via `codex-review.sh`, not MCP: codex-cli 0.154.0 removed its MCP server. |
| Gemini demoted from peer reviewer to Codex's fallback | Over 11 paired reviews in one day it produced 4 wrong headline findings and 5 SHIP verdicts on code with confirmed blockers, against Codex reproducing real defects in every unit. Kept in the chain, not deleted: it had 1 unique real catch, and on a machine without Codex it is the only external reviewer, joining the subagent in the default set. |
| User-level protocol, project-level hooks | Protocol in `~/.claude/CLAUDE.md` = one source of truth everywhere. Hooks in `.claude/settings.json` = project-scoped, interact with local `.agent/`. |
| No Context7 / Sequential Thinking MCP | No external library deps (pure shell + markdown). The Explore→Plan→Implement→Verify workflow already provides structured reasoning. |
| No claude-mem plugin | Built-in auto-memory + `.agent/` files already provide durable cross-session context. claude-mem adds value for very long projects but isn't needed for this small framework. |

## Subagent usage

- **`Explore`**: Trace hook interaction flows end-to-end, deep-dive into event chains
- **`Plan`**: Before multi-file changes (e.g., adding a new hook type)
- **`general-purpose`**: Web research on Claude Code features, hook API changes, community practices
- **Codex** (`codex-review.sh`): protocol text review, reviewing the full README for consistency — Gemini only as its fallback

Don't use subagents for: single-file edits, README tweaks, reading one script.

## Compaction lifecycle

**At context pressure, save and continue.** Write or refresh the close-out: decisions with reasons in `.agent/DECISIONS.md`, tasks with owners and blockers in `.agent/TASKS.md`, and a summary event via `.claude/hooks/agent-log.sh append`; then `touch .agent/LOGS/.closeout-done.<sid12>` (the first 12 characters of this session ID). Continue working immediately. While context is high, refresh that close-out after each completed step, even when the marker already exists: automatic compaction can happen at any moment. This applies with the watcher on or off; its narrative writes do not replace this synthesis. Never ask the user to run `/compact`, announce waiting for compaction, or pause, slow down or hand work back because of context level. Mention compaction to the user only when asked, or once if auto-compaction is disabled in the session settings; keep working in that case too. After any compaction, run `/rehydrate` without being asked, read the resulting working context and carry on; when the hook reports a fresh working context, read it in full and continue instead.

## Known gotchas

- `init.sh` expands hook paths with `jq @sh`; `scripts/project-files.py` locks, merges and publishes settings while preserving custom registrations. Test concurrent edits, renamed legacy projects and repeated initialization when changing this path.
- `on-compact.sh` builds JSON via `jq -Rs` — escaping is delicate. Test with content containing quotes, newlines, special chars.
- `log-tool-event.sh` counter resets on ANY write to `.agent/*.md`. By design (prefers low false-negatives over precision) — which also means it reads 0 whenever an event or the watcher wrote, and says nothing about whether `DECISIONS.md` and `TASKS.md` are current. `compact-readiness.sh` reports uncovered event identities as an advisory check; `on-pre-compact.sh` and the close-out nudges carry its report.
