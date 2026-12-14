# Reset reminders (opt-in prototype)

Megavibe can remember user-entered reset credits and passively read subscription
windows already recorded on disk. It reminds the user; it never redeems a credit.
No ledger means no new tick subprocess, output, notification, or provider scan.
A user who never records a credit needs no configuration and sees no change.

## Safety rule

**The agent must never trigger a reset, open an interactive usage/reset picker,
or answer a confirmation prompt for the user.** In particular, the agent must
never open Codex's TUI `/usage` picker, even to inspect credits. Only the user
may open it and decide whether to confirm a reset. A reminder is permission to
relay text, not permission to perform the action. `done` only dismisses the local
record; it does not assert that the provider performed a reset.

The quota helper reads local files only. It never runs `codex`, `claude`, a
browser, a usage probe, or a network client. Optional desktop notifications use
fixed `osascript` or `notify-send` arguments. The surrounding tick retains its
existing GitHub/Linear/auth checks; use the standalone helper if only passive
quota checks are wanted.

## Start and operate

Both setup and the git-clone launch-time update install `quota-resets.sh` and
`quota-resets.py` alongside `tick.sh`. Python 3 and a Unix filesystem with `flock`
are required. In a source checkout, `bash scripts/quota-resets.sh` also works.
For the examples below, add the installed helpers to this terminal's PATH:

```bash
export PATH="${MEGAVIBE_HOME:-$HOME/.megavibe}/scripts:$PATH"
```

Read the credit's expiry **yourself** in the provider interface. Enter it once,
using a neutral ID of your choice and the actual expiry with a timezone:

```bash
quota-resets.sh add codex credit-1 2027-01-16T18:00:00+01:00
quota-resets.sh list
quota-resets.sh due --peek
```

Replace the example date. Epoch seconds also work; timezone-less dates,
milliseconds, and expiries at or before now are rejected. The default window is
`weekly`; use `--window five-hour` only if the credit actually applies there.
`claude` is also accepted for manually confirmed credits, but this does not
claim that every Claude subscription offers reset credits. Record each credit
once across your machines with a distinct ID. Repeating an identical `add` is
idempotent; changing its expiry or provider under the same ID is rejected.

**`add` does not schedule anything.** Choose one delivery owner and one of these
ways to run recurring checks:

- In an active Claude session, use `/watch 10m` with your usual watched repos or
  personal tick configuration. The watch prompt relays every `! quota-reset:`
  line verbatim and forbids acting on it; a schedule created before reminders
  were installed keeps its old prompt. A resumed session does not refresh the
  project's copy of the watch skill, so after an upgrade first run
  `bash ~/.megavibe/init.sh <project>` (or start a fresh, not resumed, session),
  then `/watch off` and `/watch` again. The installed watch skill runs ticks in that session; its documented
  schedule expires after seven days. `/watch status` checks it and `/watch off`
  stops it. Without watched repos and with Linear off, tick still reports its
  existing “nothing to watch” action; use standalone checks for quota-only use.
- For checks independent of an agent session, install a user scheduler entry
  yourself. For example, this crontab entry checks every ten minutes, requests
  a local desktop notification, and appends notices/errors to a private log (first create the private directory and log
  with owner-only permissions). Use your Python installation's PATH if cron
  cannot find `python3`:

  ```cron
  */10 * * * * bash "$HOME/.megavibe/scripts/quota-resets.sh" due --notify >> "$HOME/.megavibe/personal/quota-reminders.log" 2>&1
  ```

  With a custom `MEGAVIBE_HOME` or `MEGAVIBE_QUOTA_DIR`, set the same values at the
  start of the entry (cron does not read your shell profile), for example
  `MEGAVIBE_HOME="$HOME/mv" MEGAVIBE_QUOTA_DIR="$HOME/sync/quota" bash ...`, and adjust
  the script and log paths to match. Reading a log requires a
  person or a separately configured delivery service; logging alone is not an
  alert. Remove the scheduler entry to stop checks.

`quota-resets.sh observe` opts in without recording a credit and imports window
observations. `list` reads saved state only; it does not refresh observations or
opt in. `due` refreshes observations and prints newly due notices, quiet otherwise.
`due --peek` also reads current source evidence but saves nothing and sends no
notification. Use it for diagnostics; a plain `due` consumes the local reminder
receipt even when you redirect its output.

After using or dismissing a credit, run:

```bash
quota-resets.sh done credit-1
```

An expired credit remains visible as `expired` in `list` but produces no late
redemption reminder. `done` is idempotent. To correct a mistaken entry, dismiss
it and add a new ID. Neither command changes the subscription.

## Delivery, timing, and duplicate suppression

The helper emits a single line naming the provider, window, credit ID, UTC
expiry, and a user-only instruction. For Codex it tells the user to open `/usage`
in their own TUI, review the credit, and confirm only if wanted. Tick places
this on a separate `! quota-reset:` line and marks the report `NEEDS ACTION`.
The session can relay it on its next turn; there is no new always-running hook
or automatic injection into every session. A busy, sleeping, stopped, or
quota-blocked session can deliver late or not at all.

Tick's `--no-mark` and `--since` options preview reminders without saving receipts
or sending desktop notifications. An ordinary tick still records and delivers
reminders when its separate watch-window state is damaged or unreadable; it
reports that failure and leaves the window marks unchanged.

Rules use epoch seconds, independent of local timezone:

1. Expiry: remind when `0 < expires_at - now <= 3600` (exactly 60 minutes counts).
2. Pressure: with an available credit for that provider/window, remind if the
   latest reading is at most 35 minutes old, its reset is still ahead, and either
   the window's highest reading in its current reset is at least 100%, or a
   positive observed pace predicts exhaustion within the next hour, strictly
   before both the reset and the credit's expiry. Pace runs from the earliest
   settled same-reset observation between one and six hours before that highest
   reading to the highest reading itself, which must also be at most 35 minutes
   old (an older peak means usage stopped). No suitable pair means no estimate. This deliberately
   simpler estimate is separate from `usage-route.sh`'s elapsed-window forecast.
3. Only the earliest-expiring available credit per provider/window gets pressure
   reminders. Each credit can get its own expiry reminder. Expiry takes priority
   if both conditions apply.

Checks every ten minutes normally deliver the expiry notice with about 50–60
minutes left; every thirty minutes gives about 30–60 minutes. Recording a credit
later gives less lead time. There is no wake-from-sleep or guaranteed deadline
service. Set a separate personal calendar alarm for deadlines that cannot wait.

Observation writes and pruning finish before delivery or new receipts. The
helper flushes notices to stdout, attempts any requested desktop notifications,
then saves receipts, once per `(credit ID, reason)`. If observation maintenance
fails, no new receipts are saved, so a later check can retry. If a receipt write
fails partway through a batch, every acknowledged notice has already reached
stdout; unacknowledged notices may repeat. Tick retains this output even when
the helper fails and marks its report `INCOMPLETE`.
Pressure may be followed by one expiry notice; if both apply together both are
receipted. `done` suppresses all later reminders for that ID. Local concurrent
writers use a nonblocking lock through delivery and receipt writes; a busy/error
result is exit 2. Tick reports a failed check as `INCOMPLETE`.
Missing/malformed/conflicting ledger records fail
closed, preserve the files, and print a generic diagnostic without their contents.

For optional **local desktop** delivery, run `due --notify`, or set
`MEGAVIBE_QUOTA_NOTIFY=1` in the environment or private `personal/tick.conf` for
ticks. `--peek` and tick's `--no-mark` never notify. Desktop notifications need
an available graphical login and can be hidden by system settings. Failures
leave stdout as the delivery channel; receipts are still saved. Every tick that
sees the ledger delivers and receipts reminders, including a `/watch` tick set up
only for GitHub; if cron should own desktop delivery, set `MEGAVIBE_QUOTA_NOTIFY=1`
for ticks too, or keep ticks on that machine away from the ledger.
Flushed stdout is not an acknowledgement from a person or downstream service.
A crash before receipts are saved can repeat a notice; a consumer that drops
already-flushed output can still lose it. Delivery is not an exactly-once service.

For a phone, connect to the watched session using your existing Remote Control
setup and read the relayed message there. **This prototype has no phone push
transport and does not promise an OS push from Remote Control.** A user-configured
private notification service may forward nonempty stdout from standalone `due`;
it must forward text only, never run a reset command. Its credentials, scheduling,
retry and delivery acknowledgement are outside this prototype. Configure a single
consumer so a terminal check does not receipt the notice before that service sees
it. Remote notification delivery is not tested.

## Durable state and private synchronization

Default location: `$MEGAVIBE_HOME/personal/quota-resets`, where `MEGAVIBE_HOME`
defaults to `$HOME/.megavibe`. `MEGAVIBE_QUOTA_DIR` selects another directory.
New directories are mode 0700 and records mode 0600. Mode bits alone are not
private when an access control list grants other users access: on macOS a new
ledger directory created by the helper inherits ACLs from its parent (a shared
sync folder can grant read access to everyone), so the helper removes the ACL
from a directory it has just created (`chmod -N`), and its records then inherit
none. It never changes an existing directory or any parent: if a directory you
pointed `MEGAVIBE_QUOTA_DIR` at already carries an ACL, every writing command
refuses with a message and writes nothing. Default ACLs on Linux are not
checked. Keep it outside public
repositories; IDs should not contain account details. Source session IDs, paths,
account IDs, secrets and raw log text are never copied into records.

One JSON object per file, with a filename equal to the SHA-256 of its canonical
JSON (sorted keys, compact separators) plus `.json`. All records have `version: 1`:

| `kind` | Other fields | Writer |
|---|---|---|
| `credit` | `id`, `provider`, `window`, `expires_at` | User invokes `add` |
| `observation` | `provider`, `window`, `observed_at`, `resets_at`, `used_percent` | `observe` or non-peek `due` imports local logs |
| `receipt` | `id`, `reason` (`expiry` or `pressure`) | Non-peek `due` |
| `done` | `id` | User invokes `done` |

Timestamps are integer UTC epoch seconds. Writes use same-directory temporary
files and atomic rename. Credits, dismissals and receipts are immutable and are
never pruned. Every mutating command compacts derived observations: per
provider/window it retains the first and last point of each minute within six
hours of the latest usable observation (or of the window's highest reading, when
that is at most 35 minutes older), for the current reset, plus the highest
reading and the reading that sets the reset stamp. The latest reading survives
even when stale. One future observation per scope is retained
separately for clock skew but cannot drive reminders. At most about 3,200 observation
files remain across the four scopes. Minute sampling can slightly change a pace
estimate; these are advisory estimates, not predictions of provider behavior.
Read-only commands do not prune. Older large ledgers and peer merges remain
readable; the next mutation bounds their observations without a total-record cap.

For machines belonging to **one user and one account per provider**, point
`MEGAVIBE_QUOTA_DIR` on each machine at a private, locally materialized sync
folder, or merge the `*.json` files between default directories with your own
private file sync. Copy the same records, not fresh `add` commands with new IDs.
Exclude `.lock` and `.pending-*` temporary files. Merge by filename/union;
never replace a whole ledger with an older copy. A reintroduced old observation
is harmless and is pruned at the next mutation; lost receipts or dismissals are
not harmless. Ensure sync preserves permissions and does not evict files.

There is no bundled cloud transport or distributed lock. Offline machines can
both remind before receipts synchronize. Nominate one machine for delivery;
other machines can use `list` or `due --peek`. Conflicting records under one
credit ID stop checks and need private reconciliation. Verify `list` on both
machines after sync. Do not mix accounts in a ledger. Cloud synchronization has
only been simulated by merging synthetic files, not tested with a live service.

## Data sources

These are the fields the helper reads. Not all CLI versions or subscription
plans expose the same fields.

- **Claude:** `template/statusline.sh` receives
  `rate_limits.seven_day.{used_percentage,resets_at}` and
  `rate_limits.five_hour.{used_percentage,resets_at}` on stdin. It appends
  `usage/claude.jsonl` rows `{t,sid,sd:{p,r},fh:{p,r}}` on changes or after five
  minutes. `usage/.claude-last` debounces writes; `usage/claude-shape.json` records
  field names only. `sd.r` is normally an integer reset epoch and
  `fh.r` can be null: an absent five-hour reset stays unknown. The helper
  accepts numeric seconds, milliseconds or timezone-qualified ISO reset values,
  but requires a numeric observation time and percentage.
- **Codex:** `$CODEX_HOME/sessions/**/rollout-*.jsonl` (default `$HOME/.codex`)
  contains `timestamp` and `payload.rate_limits`. Under `primary` or `secondary`,
  `window_minutes` identifies weekly (10080) or five-hour (300), with
  `used_percent` and epoch-second `resets_at`. Never assume `secondary` means
  weekly: weekly can appear in `primary`. When `limit_id`
  exists, this reader accepts only `codex`; absence is accepted for older records.
  Existing `codex exec` jobs write these records; the reminder never starts one.
- **Credits:** Codex records can carry
  `payload.rate_limits.credits.{has_credits,balance,unlimited}` but no reset-credit
  inventory or expiry fields. These fields do not establish redeemable reset
  credits, so the helper ignores them. Neither the local Codex state database
  nor `config.toml` holds reset-credit fields in the versions checked; other
  versions may store them elsewhere. Credit count,
  eligibility, scope and expiry require user entry from the provider UI; the
  agent must not open that UI to discover them.
- **Routing and probing:** `scripts/usage-route.sh` reads the Claude history and
  Codex rollouts, caches normalized Codex rows in `usage/codex-row.cache` and
  `usage/codex-row-forecast.cache`, and keeps routing hysteresis in
  `usage/route-state.json` and `usage/codex-route-state.json`. Ordinary allocation
  leads with fresh actual use and points left per day after cost and reserve.
  The secondary forecast uses consumption over elapsed days of the selected
  window (a one-hour denominator floor); first-day scheduled-window forecasts
  are flagged unreliable. An ordinary forecast alone never vetoes allocation.
  Sprint retains the six-hour/24-hour pace blend and burst checks, and considers the weekly
  window's last four hours, a default 99% target and five-hour headroom; it never
  resets a window. `scripts/usage-probe.sh run` **does spend quota** through
  `codex exec` and writes `usage/probe.stamp` and `usage/probe.log`; the Personal
  Assistant node can call it every thirty minutes. The prototype never invokes this probe.
- **Tick and protocol:** `scripts/tick.sh` already reports usage, routing/forecast
  and sprint advice, with watch-window state in `tick/`. The installed
  `template/CLAUDE.md` protocol externalizes memory and uses usage for allocation;
  it supplies no credit-expiry registry. This prototype adds the private ledger
  and user-only tick line; `usage-route.sh pick` and `balance` also read the ledger, read-only, and count a weekly credit that lapses before the reset in their ranking (README, Pick). Bands, launch routing and subscriptions are unchanged.

## Limits and verification

Imports read the last 1 MiB of Claude history and each of the forty newest
Codex rollouts by modification time. Missing records, truncated tails, schema
changes, quota spent on other machines without synchronized evidence, or sparse
history can leave windows unknown/stale or miss a pressure estimate. Neither
an elapsed reset nor a dismissed credit proves a fresh quota balance; a newer
observation must establish the next window. Expiry reminders do not need usage
readings. The current window is the latest reset seen, so after an early reset a
stale session re-logging the old window does not bring it back; resets within
three minutes of it count as one window, as in `usage-route.sh`. Within a window
the highest reading counts, except that a reading from the first two minutes
after a reset can still carry the previous window's percentage, so it is ignored
and the window counts as unknown until a later reading exists. A reading whose
reset lies more than one window ahead of its own time is impossible and ignored.
Unavailable usage files or directories are skipped independently; readable
sources and saved observations still contribute, subject to the freshness rule.
An unreadable source cannot suppress recorded credit-expiry reminders. This
best-effort handling applies only to usage imports: unreadable, damaged or
conflicting ledger records still stop the check without emitting reminders.

Pressure reminders are a best-effort forecast from passively recorded usage.
Around a reset, with reset stamps that differ between sessions, or when usage
rises and then stays flat near the limit, a pressure reminder can arrive early
or not at all, and because a pressure reminder, once its receipt is saved, uses
up that credit's pressure warning, an early one leaves none for later. Expiry
reminders do not depend on usage readings and are not affected. Further known
limits: readings whose reset stamp is more than three minutes from the latest
one seen fall outside the current window (as in `usage-route.sh`), so stamps
that drift between sessions can leave too few readings for a forecast; an expiry
reminder is sent only if a check runs during the last hour before the credit
expires; on Python 3.9 an expiry written with an offset without a colon
(`+0100`) is rejected as an invalid `expires` value (write `+01:00`); a quoted
`~` in a usage-source path is not expanded; and on macOS, when an existing
ledger directory carries an access control list, an ordinary tick shows only the
generic "reminder check failed" line and marks its report `INCOMPLETE` (run any
writing command to see the reason).

The shell tests use scratch homes, synthetic records and provider/network
tripwires, including parsing, time boundaries, receipts, malformed data, merged
ledgers with tens of thousands of records, retention, injected observation,
pruning, receipt and stdout failures, and both installation
copy lists followed by an installed tick. Real subscription operations, desktop
or phone delivery, cloud sync and full machine bootstrap are not exercised.
