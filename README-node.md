# The node (opt-in, macOS)

A node keeps a Mac reachable for other Claude sessions and keeps the Personal Assistant (PA) alive there. Nothing of this exists until you run `megavibe node install`; a megavibe user with one Mac and no PA never sees it.

## What runs

| Piece | Where | What it does |
|---|---|---|
| LaunchAgent `com.megavibe.node` | `~/Library/LaunchAgents/com.megavibe.node.plist` | Runs `node.sh` at login and every 300 s, only in a logged-in GUI session (`Aqua`). |
| `node.sh` | `~/.megavibe/node/` | Keeps a node session in tmux session `main` (`TMUX_SESSION`), in a window named after the Mac's `LocalHostName`; the Claude session inside it is named `NODE-<host>` (model `sonnet`). Where `pa.on` exists, starts the PA in tmux session `megavibe-personal`. Syncs the PA's memory repo. Types a warning into the node window once a day when the Claude login expires within 168 h, has expired, or is logged out. It starts things; it never stops or kills anything. |
| `pa-start.sh` | `~/.megavibe/node/` | The one PA launcher: `megavibe --name "Personal Assistant"` in `~/.megavibe/personal`. A first start chooses the session id, records it in `pa.session`, and makes the PA run `/rehydrate` and read its `megavibe-deliverables/`; every later start resumes that conversation under the same name (see "When the PA or a session dies"). `megavibe assistant` uses the same launcher (the installed copy, else the template; without a node folder every start is fresh). |
| `CLAUDE.md` | `~/.megavibe/node/` | The node session's role: takes no work, relays to the PA, never runs setup for another session. |
| `node.conf` | `~/.megavibe/node/` | Settings, `KEY=value`, read by the scripts and never sourced; a value that fails its pattern is logged to `node.log` and replaced by the default. |

Settings and defaults: `NODE_MODEL=sonnet`, `PA_MODEL=` (empty: Claude's own default for new sessions; set `opus` to start new PA sessions on Opus), `TMUX_SESSION=main`, `NODE_PREFIX=NODE-`, `COMMIT_NAME=megavibe node`, `COMMIT_EMAIL=megavibe-node@localhost` (the memory repo's automatic commits).

`PA_MODEL` applies only to new sessions. Restarts and resumes keep the last live model, including changes made with `/model`. Node sessions are recreated as new sessions, so each uses `NODE_MODEL`. Registered repo sessions also keep their last model on resume; `--fresh` uses their saved launch-time model.

Switch files in `~/.megavibe/node/` (set them with the commands, not by hand):

| File | Command | Meaning |
|---|---|---|
| `node.off` | `megavibe node off` / `on` | The node starts nothing. Running sessions are not stopped. |
| `pa.on` | `megavibe node pa on` / `off` | Keep the PA running on this Mac. |
| `memory.push` | `megavibe node memory push` | This Mac writes the memory repo: commit what changed, push. |
| `memory.pull` | `megavibe node memory pull` | This Mac keeps a standby copy: fetch and fast-forward only, never while a PA runs or is set to run here. |

`megavibe node status` shows all of it, including which installed node files differ from the template. `megavibe update` prints a notice when the installed node is stale. For a Git checkout, launch Megavibe once after updating to sync the template. Run `megavibe node install` to refresh `pa-start.sh`, `node.sh`, and `CLAUDE.md`. It keeps replaced files as `.prev` copies and preserves `node.conf` and the switches.

## When the PA or a session dies

Everything here lives in tmux, so one dead tmux server takes the PA, the node and every repo session with it. The node's LaunchAgent brings the node back within five minutes; the rest is this section.

**The PA comes back as itself.** With `pa.on` set, the node starts the PA when tmux session `megavibe-personal` is gone, through `pa-start.sh`, which resumes the conversation recorded in `~/.megavibe/node/pa.session` (`megavibe --resume <id>`): context and session-scoped schedules return, and the first prompt tells the PA to check its schedules and run `megavibe node session check`. The session name is always `Personal Assistant`, fresh or resumed, so sessions that report to it by name keep reaching it. `megavibe node pa session` shows the recorded conversation, `megavibe node pa session <id>` records one (for a PA that was started another way, or after `/clear`, which begins a conversation the file does not know), `megavibe node pa session none` makes the next start fresh. The file is per Mac and not part of the memory repo: a standby that takes over starts fresh from the notes, `handback` forgets the conversation recorded on the Mac that hands back, and so does a `takeover` on a Mac that was a standby or that pulls in newer notes.

Two gotchas:
- A resume that ends within 30 s counts as "that conversation is gone": the id is added to `pa.session.failed` and a fresh PA starts in its place. A PA you end within 30 s of a resume is replaced by a fresh one too. Not when the launcher refuses the resume because another live process still has that conversation open (exit 3, the old PA still running or exiting): `pa.session` is kept, no second PA starts, and `node.log` says so.
- No second PA: where the wrapper's session lock in the personal folder names a live Claude process (a PA resumed by hand in another terminal), neither the node nor `megavibe assistant` starts another; `node.log` says so. That check needs `jq`, and applies only where the node folder exists (without a node, `megavibe assistant` handles a live lock as it always did).

**Repo sessions are registered, and a vanished one is reported.** Start them through the register instead of a bare `tmux new-window`:

```
megavibe node session start NAME --dir DIR --task FILE [--model M] [--window W] [--prompt TEXT]
megavibe node session check        # exit 0 all present, 1 some vanished (listed), 2 could not say
megavibe node session resume NAME  # a vanished one: its conversation again; --fresh: a new one from the task file
megavibe node session done NAME    # it reported; drop NAME forgets it; list shows all
megavibe node session add NAME --window TARGET --task FILE [--dir DIR] [--sid ID]   # one that already runs
megavibe node session steer NAME --effort medium|high   # its effort, this session only, while it is idle
```

`start` (and `resume`) passes `MEGAVIBE_PARENT_SESSION` set to the `CLAUDE_CODE_SESSION_ID` of the session that runs the command (empty when there is none; an explicit `MEGAVIBE_PARENT_SESSION` in the caller's environment, empty or not, wins, and `takeover` hands it to the PA the same way), so `megavibe sessions` links the registered session to its starter and reports it as an orphan if that session ends (README "Launch records"). It opens a window in the node's tmux session running `megavibe --no-normalize --name NAME --session-id <new id> "<prompt>"` in `DIR` (exactly there: a conversation is bound to its folder, so give the repo or worktree root; names are lower case) (default prompt: read the task file, carry it out, report to the session named `Personal Assistant`), and writes `~/.megavibe/node/sessions/NAME` (state, window, folder, task file, started, conversation id). Liveness is a tmux user option on the window (`@mv_session`): it goes when the window goes, cannot survive a server restart, and survives a rename. `check` lists every session still registered as running whose window is gone, with its task file and the resume command, on every run until it is resumed, marked `done` or dropped; run it from the PA's recurring tick. A failed tmux listing is "unknown" (exit 2), never "all vanished"; tmux saying that no server runs (or that its socket is missing or refuses) is the one failure that counts as gone, and even then a session whose recorded process (pid and start time) is still alive is listed as `UNSEEN` (exit 2 when nothing vanished) and is not resumed: a tmux socket file cleaned out of `/tmp` under a live server looks exactly like a dead server. `resume` uses `megavibe --resume <id>`; if that window closes at once, either the conversation no longer exists or another live process still has it open (the launcher refuses a second writer, exit 3; `megavibe sessions` shows a live holder, and that is the one to go to), and `--fresh` starts a new one with a brief to reconstruct the state from the task file and the repo.

`steer` changes a running session's effort for that session only, without restarting it. It opens the `/effort` picker in the session's own pane (found by its `@mv_session` stamp), moves the marker to the level and presses `s` ("use this session only"); typing `/effort LEVEL` would also save the level as the default for that model in the user's settings. It types only when the session is idle, as its `session-busy.sh` hook last recorded (a prompt marks it busy, the end of a turn idle; a missing or unreadable marker counts as busy), its screen shows no working indicator (`esc to interrupt`: a turn Claude starts by itself after a background task has no prompt to mark it busy), and its input line is empty (dim placeholder text is ignored, and the line below must be the input box's border, which no dialog has). It reads the marker before pressing `s` and presses Esc on any doubt (nothing saved), and requires Claude Code's `(this session only)` answer afterwards (otherwise it reports a failure and points at the saved setting). The picker opens at the session's level, so a session already there gets Esc and nothing else. The status line's state file (`~/.megavibe/sessions-state/<conversation id>.json`) follows at its next refresh; steer waits up to 10 seconds and says so if it has not. Only `medium` and `high`: other levels are the user's to pick by hand. It needs the conversation id in the register (`start` records it; `add` with `--sid`). The picker's layout is Claude Code's and can change between versions; steer then refuses rather than guessing.

Give each session its own folder (a worktree): the wrapper asks an interactive question when another session holds the folder's lock, and a detached window cannot answer it. A session started with a chosen id gets no model from the usage router; pass `--model`.

### Restart records and secret sync

Each watchdog run atomically writes its epoch to `~/.megavibe/node/last-alive`, even with `node.off` set. A gap longer than three five-minute intervals, or a macOS boot newer than that stamp, produces one `node.log` line: `back after N min (last alive HH:MM, boot HH:MM, clean shutdown: yes|no|unknown)`. The gap measures time between watchdog runs, including sleep, shutdown, and the pre-boot disk-unlock screen; it is not an exact power-off duration. Boot time comes from macOS `sysctl`; shutdown evidence comes from `last -1 shutdown` (`yes` if newer than the stamp, `no` if older, `unknown` if unavailable or unparseable). Other platforms report unknown boot/shutdown information. With no previous stamp there is no inferred outage.

On that first run after a gap, the node also writes `~/.megavibe/node/restart-note.txt` before starting sessions. **The assistant reads this file after a restart.** It contains the same gap line, the existing session check's vanished-session names and resume commands (or its uncertainty report), and whether secret sync has succeeded since this start. Each restart replaces the previous note; later syncs update its success status. A note holding only a lock notice is removed by the next run, and the node writes its output captures to the system temporary directory (`TMPDIR`), where the OS temp cleaner removes any leftover after a kill or power loss. The fresh and resumed PA prompts remind it to read the note when present.

Secret sync remains PA-only and logs failures at most once an hour. The most recent failed attempt's exit status and recognized stderr diagnostics are kept in the owner-only `node/secret-sync-failed.txt` (at most 20 stderr lines / 4 KiB, plus the status). Stderr goes to an owner-only temporary file in the system temporary directory. After the helper finishes or reaches its 60-second deadline, at most the last 64 KiB are filtered; unknown diagnostics are suppressed in the retained report and the temporary file is removed. Stdout is discarded. A child retaining stderr cannot delay this capture or hold the run lock. Each failure replaces the report; success, disabling PA sync or an unavailable secrets tool removes it on the next enabled node run. During the first three minutes of the node's recorded start (first run or detected gap), a failed sync gets up to two extra attempts, twenty seconds apart; later runs try once. A successful sync after failures logs `secret sync ok after N failed attempts` once, counting attempts across runs.

The node's waiting parent holds its run lock; the worker closes the descriptor before starting any helpers or sessions. The CLI's memory init, clone, takeover and handback use the same structure, including failure cleanup. Captured helper stdout is read from a fixed regular-file snapshot after the bounded helper exits, so descendants cannot delay capture by keeping a pipe open. Brief contention is quiet. A held lock with no progress for longer than 30 minutes plus 11 seconds per configured peer produces an hourly log line and a retained `restart-note.txt` notice, displayed by `megavibe node status`. Age is wall-clock time since `.lock`'s modification time, refreshed on every successful acquisition and between worker steps without reopening the lock descriptor; it is checked only after acquisition fails. After hours asleep with no run holding the lock, the next run acquires it, refreshes the time and clears any lock notice: the old file alone never triggers a warning. A run held across sleep refreshes the time when it advances to its next step after waking. Before that progress, sleep still counts toward age; an inherited lock with no advancing worker continues to age. The lock is never replaced automatically: age alone cannot distinguish an inherited lock from a stalled live run, and replacing it could allow concurrent writers.

### Optional peer watch

Set `NODE_PEERS` in `node.conf`, without quotes, to enable checks on every active run:

```ini
NODE_PEERS=studio=studio.example,192.0.2.10 spare=spare.example
```

Each entry is `name=host[,fallback-address]`. Hosts and fallbacks must be host names or IPv4 addresses using only ASCII letters, digits, dots and hyphens, starting with a letter or digit. A colon (including `host:port` and IPv6 literals) or any other character rejects the entire entry: it is not checked or notified, and one log line names the entry, at most once an hour. Other valid peers are still checked. The node tries TCP port 22 on the host, then the fallback only if the host cannot connect. Connect/DNS and reading the first server line each have a two-second deadline. It sends no authentication or commands. An open port is `up`; a first banner or pre-authentication line containing `This system is locked` is `locked`; failed connections are `unreachable`. A silent open port counts as `up` when the read deadline expires. This does not prove the peer's node is running or its disk unlocked.

The initial observation and each change of state produce one log line and, on macOS where `osascript` exists, one local notification. State is stored in `.peer-<name>` in the node directory. With `NODE_PEERS` unset or empty there are no peer checks, notifications, or peer-state changes. `node.off` also suspends peer checks. No automatic takeover occurs.

## Install

```
megavibe node install [--pa] [--memory push|pull|none]
```

It writes the node folder and the plist and prints the line(s) that load the agent. **megavibe does not run `launchctl` for you.** `block-dangerous-bash.sh` refuses, from a Claude session, a `launchctl` (or `osascript`, `crontab`) command that names `~/.megavibe`, because such a command starts a process outside Claude Code's process tree, and a megavibe script that ran it would be a way around that guard. So you type it, in Terminal:

```
launchctl bootstrap gui/<uid> ~/Library/LaunchAgents/com.megavibe.node.plist
```

After `install`, run `megavibe node status` after the next watchdog run, and again later if the node seems stuck; read the retained `node notice:` line (not the log excerpt, which can show an old warning). A `Node lock:` notice appears only after a blocked run of the upgraded `node.sh`, and also while a current node run is merely slow, so check who holds the lock first with the read-only `lsof <node folder>/.lock`, using the `node folder:` path that `status` prints. Only if the holder is a tmux server started by an older `node.sh` does it still hold the run lock; end that tmux server yourself once its sessions are saved or closed: ending it stops every session in it, the PA included (the node never breaks the lock).

When the agent is already loaded and the plist did not change, nothing needs loading: the next run uses the refreshed `node.sh`. When the plist changed, `install` prints a `bootout` line first. To remove the node: `launchctl bootout gui/<uid>/com.megavibe.node`, then move its owned plist to Trash. Preserve or archive the node folder with the installation; it holds configuration and session state. Close running sessions separately. See README, **How do I uninstall?**, before moving the installation.

Requires tmux, perl, and the `megavibe` and `claude` commands on the PATH that `node.sh` sets (`/opt/homebrew/bin`, `/usr/local/bin`, `~/.local/bin`, system paths): a LaunchAgent does not see a shell profile, so a `claude` that lives only under nvm or a custom npm prefix needs a symlink in `~/.local/bin`. `megavibe assistant` keeps the PATH of the shell it runs in.

## Two Macs: the PA's memory

The PA's notes (`~/.megavibe/personal`, its `.agent/` events and registers, `megavibe-deliverables/`) can live in a git repo whose origin is a bare repo on the writing Mac. A standby Mac holds a copy its node keeps current, so the PA can be started there when the writer is down.

On the writing Mac:

```
megavibe node memory init [--origin PATH]
```

Creates the repo with an allow-list `.gitignore` (template `template/node/memory.gitignore`: `.agent/`, `CLAUDE.md`, `tools/`, `tick.conf`; logs, per-session state, rendered views and indexes stay out; an existing `.gitignore` without an exact `/*` line is kept as `.gitignore.prev` and its rules are appended after the allow-list, so what it excluded stays excluded), scans every file the first commit would hold for secret-shaped text (private keys, cloud, GitHub and Slack tokens, `sk-` keys, `ACCESS_TOKEN=`/`api_key:`/`"refresh_token":`-style assignments in any case; prints `file:line` only, commits nothing on a hit), commits, creates the bare origin (default `~/.megavibe/personal-memory.git`), pushes, and sets `memory push`. Deliverables remain ignored local output, including in existing memory repositories; already tracked content is not automatically untracked. A memory repository that tracks them on purpose (an explicit `!megavibe-deliverables` negation) is left alone. Size guards apply before staging and committing (50 MiB/file, 500 MiB/directory by default). Failed or interrupted automatic pushes pause retries; inspect `node/memory-push.log`, repair and successfully push manually. It prints the URL for the standby.

On the standby Mac (ssh from it to the writer must work without a password prompt; the node uses `BatchMode`):

```
megavibe node memory clone <host>:<path to the bare repo>
```

Refused while `pa.on` is set or a PA runs here. Steps: `git init`, add the origin, fetch, `reset` the index to the origin's default branch (files untouched), report where this Mac's files differ, copy every differing file to `~/.megavibe/node/memory-backup-<time>/`, check out, set the upstream, set `memory pull`. Files only this Mac has stay where they are.

### Takeover and handback

Run these yourself on the Mac concerned. A node session asked by another session to do them names the command and does not run it.

`megavibe node takeover` makes this Mac the active PA: it removes `memory.pull` **first** (so no node run can pull underneath the PA), takes the node's lock, fast-forwards the repo from origin (an unreachable origin, the usual case when the writer is down, starts from the local copy and says so; a diverged history stops with nothing started), sets `memory push` and `pa.on`, and starts the PA.

`megavibe node handback` stops being the active PA. It never stops the PA itself: it removes `pa.on` (so the node will not restart it); while the PA still runs it exits and asks you to end that session (`tmux attach -t megavibe-personal`, then `/exit`); then it commits, pushes, checks origin holds the last commit, and sets `memory pull`. A failed push keeps `memory push`, so the node keeps trying.

Moving the PA while both Macs are up: run `megavibe node handback` on the Mac that has it first (it pushes and turns that Mac into a standby), then `megavibe node takeover` on the other. A takeover cannot tell whether the other Mac's PA is still running.

Returning to the writer: when the writer boots, its node restarts its PA (`pa.on`). For a clean return, first `megavibe node handback` on the standby, then on the writer `megavibe node takeover` (it fast-forwards to the standby's commits). If the writer's PA already committed before the handback, the histories have diverged and takeover stops; merge by hand in `~/.megavibe/personal` (events are write-once files, so conflicts are rare; the registers can conflict).

## Known limits (SHORTCUTs in the code)

- Liveness is "the tmux window exists", for the node, the PA and registered sessions alike: a hung session keeps its window and is neither restarted nor reported. A session registered with `session add` that runs from a shell prompt leaves its window open when it ends.
- `/clear` inside the PA begins a conversation `pa.session` does not know; until it is recorded (`megavibe node pa session <id>`) a restart resumes the conversation from before the `/clear`.
- For fresh PA sessions with a recorded conversation, an unset `PA_MODEL` means Claude's own default model, not the usage router's choice. Resumes keep the session's last live model.
- The login warning is typed into the node window; if the session is not at its prompt, that day's line is lost or mangled.
- The pull checks for a running PA at the start of the run; a PA started by another route in the seconds before the merge is not seen (`takeover` avoids this for its own start).
- Each helper runs under a deadline that ends the helper, not its children.
- At most 3 starts per window per hour; after that it logs once and waits.
- The secret scan runs once, before the first commit; the node's later automatic commits are not scanned, so keep secrets out of the PA's folder (the allow-list `.gitignore` is the main guard).
- Two Macs that both hold `memory.push` at the same time diverge; nothing merges automatically.

Tests: `tests/node.test.sh` (stubbed tmux, scutil, launchctl and login check; real git on scratch repos), `tests/node-sessions.test.sh` (the session register against a real tmux on a private `-L` server, never the live one), `tests/node-restart.test.sh` (restart records, sync recovery and peer transitions with a scratch HOME and stub commands/socket module; no real tmux, launchd or network), and `tests/node-lock.test.sh` (descriptor inheritance, concurrent runs, stale-lock notices and bounded secrets diagnostics with real flock and scratch helpers).

**Codex usage probe.** While `pa.on` is set, each run also calls `usage-probe.sh run --every 30` (one tiny Codex call at most every 30 minutes, skipped when a Codex reading under 15 minutes old exists) so the usage forecast has fresh Codex readings (README "Recent-pace forecast"). Without `pa.on` the node makes no such call.
