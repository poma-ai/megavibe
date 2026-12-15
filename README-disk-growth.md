# Disk growth log

Answers "what filled the disk" over time. A snapshot (`disk-watch.sh check`, `top`) shows the state now; this shows the trend and which directory grew. On the machine it was written for, Megavibe's own files were 0.25 GB of 192 GB used: the growers were Codex and Claude session logs, Go/npm caches, Playwright browsers and a container VM disk image.

## Two parts

- **Free-space trend, automatic.** `disk-midsession.sh` calls `disk-watch.sh growth record` from its EXIT trap, after every warning has printed, once per `MEGAVIBE_DISK_GROWTH_MINS` of tool activity (default 5, `0` = off; the hook's own check interval `MEGAVIBE_DISK_CHECK_MINS` is a floor). A sample is one `statvfs` and a file append into `~/.megavibe/disk-growth/log.jsonl`: no `du`, no child process. Free space is read from `MEGAVIBE_DISK_PATH` when set (default `$HOME`), the volume `disk-watch.sh` measures; every row records which path and which filesystem, and a report or rate limit never mixes two (identity is the volume total size: two different volumes of identical size mounted alternately at one path are not told apart). Watched-path overrides are made absolute without resolving `..`, so the filesystem decides what they mean.
- **Directory sizes, on demand.** `disk-watch.sh growth scan` measures every watched directory once (a few seconds to about 10 s on a developer laptop with 19 of them; `MEGAVIBE_DISK_GROWTH_DU_SECS` 20 per directory, `MEGAVIBE_DISK_GROWTH_SCAN_SECS` 100 for the whole scan, enforced per directory, plus up to a second per timed-out directory to reap a stuck `du`) and prints them largest first. The mid-session LOW/CRITICAL message tells the session to run it. Run it again later: growth is the difference between two complete scans. A `du` of caches can walk millions of files, so it never runs from the hook: the caller reads the hook's output only after it exits and a du there delayed the warning.

`disk-watch.sh growth report [hours]` shows the free-space trend, the biggest drops between samples, the largest directories at their last scan and growth between scans. `growth paths` lists what is watched.

## What is watched

Directories that do not exist or are unreadable on the machine are skipped, so the list can be wide: language caches (Go, npm, pnpm, yarn, bun, cargo, rustup, gradle, m2, nvm, pyenv, conda, uv), `~/.cache`, `~/Library/Caches`, local models (ollama, LM Studio), Xcode/Android, IDE state (JetBrains, VS Code, Cursor, Zed), agent logs (`~/.codex`, `~/.claude/projects`, `~/.megavibe`, `~/Library/Logs`), VM and container disks (OrbStack, Docker, Colima, Lima, minikube, Podman, Parallels, VMware), `/private/var/vm` and `/private/tmp`. Nested entries overlap (a cache inside `~/Library/Caches` counts in both), so the sizes do not add up.

OrbStack's and Docker Desktop's data sit in another app's container (`~/Library/Group Containers`, `~/Library/Containers`). macOS refuses or prompts, so they are not listed. Add them with `MEGAVIBE_DISK_GROWTH_PATHS` (colon-separated, replaces the default list) if the terminal has access.

## VM disks and reclaim hints

A VM or container disk image (OrbStack, Docker, Colima, Lima, minikube, Podman, Parallels, VMware) is the one grower where freeing space may not free space: the image file shrinks when the runtime hands the freed blocks back, which some runtimes do on their own and others only on request. When a watched directory is one of those, `scan` and `report` say so. If the file stays large after you free space inside the guest, use the runtime's own reclaim.

To see your own runtime's reclaim command next to its directory, put one line per path in `~/.megavibe/personal/disk-reclaim.hints` (`MEGAVIBE_DISK_RECLAIM_HINTS_FILE` points elsewhere): the path, a tab, the text. `~` is allowed and a hint applies to the path and everything below it. The text is printed and never run, because a reclaim acts on another app's running VM and the commands differ per runtime. Lines starting with `#` are ignored.

`MEGAVIBE_DISK_GROWTH_EXTRA_PATHS` (colon-separated) adds directories to the list in effect without replacing it, for a grower the default list does not know. A listed path that does not exist shows as a gap.

## Reading the numbers

- `du -skxH` counts allocated blocks, so sparse images show what they hold, and stays on one volume.
- A `du` that times out or fails is a gap ("no reading"), never a zero; the report lists only paths whose newest reading is a gap.
- A `du` with unreadable subdirectories is a lower bound and marked so. Growth uses complete readings when there are two. A directory that is never complete (stock macOS `~/Library/Caches` has protected subfolders, so every scan is partial) is compared on its readable part and labelled: the unreadable set is the same each scan, but a permission change between two scans would show as growth.
- A drop with no matching directory is unattributed: an unlisted place, or no scan around it (`disk-watch.sh top`).

## Limits

Free-space samples exist only while a session is active, so an overnight or across-restart swing shows as one step. A scan that cannot write the log still prints its sizes and exits 1. Read-only apart from its own log, never deletes anything. Tests: `tests/disk-growth.test.sh`.
