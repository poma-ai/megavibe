# Usage calibration: policy, admission and inherited briefs

Quota allocation should be reproducible after a fresh process starts. A useful
decision says which **measured limit** applies, which **spending target** applies,
and which **provider, model and effort** this particular unit should use. A
forecast is a planning estimate; it is neither a measurement nor a stop switch.

This change implements the smallest independent piece: an opt-in JSON policy,
`scripts/quota-decide.py`, its generated brief, and fixture tests. It does **not**
wire admission into existing launches, install a scheduler, start provider jobs,
redeem credits or change the existing router. Fleet enforcement, reservations
and automatic brief injection are the next integration steps described below.

## Diagnosis: remembering a rule is not executing it

The diagnosis below records the earlier design, before actual-use allocation
replaced forecast-based admission. Ordinary allocation now leads with fresh
actual use and points left per day, after cost and reserve. Its secondary
forecast uses elapsed-window consumption and flags the first day of a scheduled
window as unreliable; a forecast alone never triggers the hard backstop.
In this checkout the former
`.claude/rules/delegation.md` lives at
[`template/.claude/skills/delegation/SKILL.md`](../template/.claude/skills/delegation/SKILL.md).

| Historical failure mode | Why the earlier design permitted it | Required change |
|---|---|---|
| Premature quota stop: for example, 87% actual with a forecast above 100% could strand usable capacity and an expiring credit. | The earlier continuous-allocation paragraph defined its **hard backstop in terms of forecast**, and the protocol called it projected usage. | Actual-use backstop; a separate target budget; separately recorded credit expiry. |
| An earlier burst keeps restricting work hours into a quiet period. | The 6h/24h blend describes those trailing periods. A fresh *reading* does not make that historical average a measurement of current burn. Cross-reset pace can also inflate the new week's forecast. | Label the forecast's horizon and evidence; use fresh actual readings for admission. Never infer zero burn merely from no new samples. |
| Jobs inherit default effort or stop before their defined work is complete. | `codex-review.sh` accepts model/effort but defaults to user config; review prose explicitly says to omit effort. Agent briefs and raw exec prompts are written separately. The Agent advisory itself says it arrives after model selection. | One generated fragment plus adapter-applied model/effort parameters. Text mentioning high effort does not set the process's effort. |
| A compaction drops a temporary quota instruction. | Summaries select information; even durable memory requires retrieval and interpretation at every spawn. “Zero information loss” is too strong a claim for a control mechanism built on summaries. | Read the policy again at admission. Recovery displays policy state; it never reconstructs authorization from remembered prose. |
| Reset deadlines and credits disappear from working memory. | A note is not a timer, delivery receipt or inventory. Reset and credit expiry are different events. | Persist both, with one delivery owner and explicit deadlines, outside the coordinator's conversation. |

There are distinct calculations today: launch bands use a linear projection;
continuous allocation uses actual use and points left per day; sprint retains
the recent-pace blend, a burst adjustment,
another forecast gate and a five-hour projection. A session can simultaneously
receive “over, economize” and “sprint, use the top tier.” The prose resolves some
precedence, but asks each coordinator and each child to implement it again.
Further, “continuous” means *remember to check every time*, not an enforced
launch boundary. The review floor, reviewer pins, availability, target, backstop,
cost estimate and sprint exception are spread across long paragraphs.

Keep the useful distinction between availability and allocation. Keep the
review quality floor, useful-work requirement and re-evaluation between units.
Replace repetitive arithmetic and manual briefing with executable contracts.

## One private policy, separate observations

[`template/quota-policy.example.json`](../template/quota-policy.example.json)
is a complete v1 example, **disabled by default**. An owner explicitly selects a
private copy with `--policy FILE` or `MEGAVIBE_QUOTA_POLICY`; the command never
discovers policy in a cloned project's settings. The selected file is trusted
owner configuration, not a boundary against a malicious process that can edit
its contents or environment. Do not commit active deadlines or account data.

The file holds base rules and dated exceptions. Usage readings, work estimates,
reminder receipts and future launch reservations are facts/state, not additional
places to define allocation policy.

| Field | v1 meaning |
|---|---|
| `version`, `enabled` | Exactly `1` and a boolean. Unknown fields and duplicate JSON keys are errors. |
| `providers` | One or both of `claude`, `codex`; no credentials or account identifiers. |
| `hard_stop_actual_percent` | Per-provider actual cap, 1–100, applied to **every observed window**, including five-hour limits. At or above it, admit nothing on that provider. |
| `target_percent` | Weekly allocation objective, at most the actual cap. Ordinary units must fit actual + estimated cost + reserve below or equal to it. |
| `reserve_percent` | Margin in percentage points, independently in each window, for quantization, unobserved consumption and subsequent work. Not a measured token cost. |
| `priority` | 0–100; higher wins among providers that can admit the unit. Supports “spend Codex, spare Claude.” |
| `max_reading_age_seconds` | 1–3600; at the age boundary, observations are stale. Example: ten minutes. No silent paid refresh. |
| `required_windows` | Must include `weekly`; example also requires Codex `five_hour`. A reported additional window is always checked, even if not required. Missing, stale or expired required evidence is unknown capacity. |
| `sprint` | `enabled`, `within_hours` (up to 24), `target_percent`, `max_unit_minutes` (up to 60). Automatic sprint requires time for the unit before reset and within its size bound. |
| `tiers` | Explicit `model`/`effort` pairs for `normal`, `conserve`, `sprint`, `mechanical`, `review`. Work uses its phase's tier. Mechanical and review units keep their dedicated tiers in every phase. |
| `overrides` | Unique neutral `id`, `provider`, `starts_at`, exclusive `expires_at`, `set`; optional `weekly_reset_at` binds it to one observed reset. All times are seconds or ISO8601 with an explicit timezone. |

Overrides may set only `target_percent`, `priority`, and `phase` (`normal`,
`conserve`, `sprint`). They cannot raise the actual cap, change freshness checks
or downgrade the dedicated review tier. Overlapping intervals for one provider
are rejected, including future intervals; there is no hidden last-writer-wins
ordering. Expired entries remain readable history and cease applying without a
cleanup job. All entries, even expired ones, must validate.

The example's Wednesday deadline is illustrative: replace or remove its dates.
Its Codex override raises the target to 99, raises priority, and selects the
sprint tier even outside the usual last four hours; the small-unit bound still
applies. The accompanying Claude override selects the conserve tier and lowers
its target until the same deadline. Enter that intent **once**, in this file.
Every subsequent admission sees it. A different observed Codex reset ends its
window-bound exception immediately, including an early reset after redemption.
The Claude exception expires on time. A Claude rule can bind to Claude's own
weekly reset; cross-provider reset binding is unsupported in v1.

99% with a one-point reserve is a near-cap goal, not a promise of exactly 100%
utilization. Whole-percent measurements and simultaneous spending cannot support
that promise. A deliberate base policy may target 100 and reduce the reserve,
but overrides cannot change the actual cap or reserve. Do not manufacture work,
lower review quality, or restart useful running jobs just to spend quota.

## One admission command

Run from a checkout, with a private policy copy and a unit description. The
existing setup/update `scripts/*.py` copy lists also install this command;
no installer change or new automatic invocation is needed.

```bash
# PRIVATE_CONFIG names an existing private directory outside the repository.
umask 077
export MEGAVIBE_QUOTA_POLICY="$PRIVATE_CONFIG/quota-policy.json"
cp template/quota-policy.example.json "$MEGAVIBE_QUOTA_POLICY"
# Edit the private copy: enabled=true; verify models, windows, margins and dates.
python3 scripts/quota-decide.py --unit unit.json
```

An example `unit.json`:

```json
{
  "kind": "work",
  "duration_minutes": 20,
  "eligible_providers": ["claude", "codex"],
  "cost_percent": {
    "claude": {"weekly": 0.5, "five_hour": 3},
    "codex": {"weekly": 1, "five_hour": 5}
  }
}
```

Kinds are `work`, `mechanical`, `review`. Values above are illustrative estimates,
not conversion rates between subscriptions. The caller must supply conservative
estimates for the **selected phase/model/effort**, including input/context cost;
when phase is uncertain, use the largest applicable estimate. A weekly point
and a five-hour point are different units. A weekly cost is required for every
eligible provider (missing: invalid input); a missing five-hour cost for a
checked window returns `wait`; zero, negative, boolean and non-finite costs are errors.

`eligible_providers` is the caller's capability assertion: it must already
intersect backend availability, subscription access, model availability, task
quality requirements and reviewer allow-lists. v1 does not probe CLIs or logins.
Example model names are configurable labels, not a guarantee every account
exposes them. Unsupported model/effort must produce a launch failure and a fresh
decision; never silently substitute defaults. v1 chooses one reader, not the
composition or independence of an entire review round.

Each invocation reads the policy and observations anew, then:

1. Validate inputs; resolve active, unexpired, reset-matching overrides.
2. For each eligible provider, choose normal/sprint/override phase and the task
   tier. Apply the actual cap first. A forecast never participates in this test.
3. Require fresh, non-future observations in unexpired windows. Passing a reset
   time does not imply zero use. Even a stale observation at the cap in the same
   live window remains evidence to stop admission there.
4. Check actual + unit estimate + reserve in every observed/required window.
   Ordinary weekly work uses the target; short windows use the actual cap.
   Required review may exceed the soft weekly target, but must fit the actual
   cap with its estimate and reserve. If it cannot, review remains incomplete;
   neither a quota override nor a fallback declares it done.
5. Rank admissible providers by priority, then
   `(target - actual - reserve) / hours_until_reset / estimated_weekly_cost`,
   clamped to zero. Break exact ties by provider name. This favors capacity that
   needs spending soon, continuously normalized by the unit's expected cost.
6. Emit the selection, per-provider reasons, evidence, active expiries, policy
   SHA-256 and a generated `brief`. `valid_until` is at most 60 seconds away and
   also bounded by selected readings, resets, sprint start/last-start boundaries
   and relevant override transitions. Validity ends exclusively at that instant.
   Policy edits, new readings or a changed unit invalidate it sooner.

Required review bypasses only the soft target; it does not bypass missing or
stale evidence. A forced sprint unit exceeding its size/time bound returns
`split_sprint_unit` (cap, evidence and budget denials are reported first when they
also apply; every reason means wait). A long unit outside an automatic sprint's size bound instead
uses ordinary targets/tiers. A sprint needs strictly more time than the estimated
unit duration; its last viable start is not itself a valid launch time. Split
such work if the owner wants the sprint tier. Recheck immediately before launch.

| Exit | JSON `decision` | Caller action |
|---|---|---|
| 0 | `allow` | Use `selection.provider`, `.model`, `.effort` for exactly this unit; append `brief`. |
| 1 | `wait` | Start no candidate; inspect each reason, refresh evidence or split/re-estimate work. |
| 2 | `error` | Invalid/unreadable selected input. Correct it; do not treat it as spare capacity. |
| 3 | `disabled` | No policy selected, or `enabled:false`; no admission decision was made. |

JSON is the default; `--format brief` renders the identical decision as text.
An explicit missing policy is an error, not an implicit opt-out. Without a
policy, neither the unit nor usage sources are read. The command itself makes
no directories, caches, ledger entries, notifications, network or provider calls.

### Readings and reproducibility

The default input is **recent local observations**, not a synchronous provider
query. Claude comes from `MEGAVIBE_USAGE_FILE`, otherwise the statusline log in
the configured Megavibe usage directory. Codex comes from rollout files under
`MEGAVIBE_CODEX_HOME`, otherwise `CODEX_HOME`, otherwise the CLI's default state
directory. Sources and data shapes match `usage-route.sh`: Claude `t/sd/fh`,
Codex `timestamp/payload.rate_limits`. Codex windows are recognized by
`window_minutes` (10080 or 300), never by primary/secondary position; non-Codex
limit IDs are ignored. Credentials and conversation bodies are not output.

The reader takes at most the last 1 MiB per file, from the forty newest Codex
rollouts by modification time and the Claude history. Directory discovery still
walks the rollout tree; v1 is not a per-tool latency-bounded hook. Partial or
malformed log lines are skipped; future observations cannot supply capacity.
Reset stamps within three minutes of a fixed group anchor are treated as one
window, retaining its largest observed percentage. Comparisons do not chain
through adjacent stamps. The latest valid observation chooses a group, but if
it would return to an earlier reset while a later live generation is known,
simultaneous observations name different groups, or another group's reset is within
three minutes of the selected anchor (even after that reset has passed), admission reports
`conflicting_reset` and applies no window-bound override. A grouping boundary
alone cannot establish a new window or discard nearby cap evidence. Further
readings in that overlapping group remain ambiguous; obtain a coherent fresh
snapshot or a clearly separate newer generation to resolve it. A clearly newer
generation clears the older high-water mark. Bindings use the same three-minute
tolerance; override expiry remains exact. The earliest reset in a group is the
conservative deadline.
Explicitly absent/invalid windows in the latest source snapshot cannot borrow
older observations: required or previously reported windows become unknown.
If Codex reports a recognized window twice, an invalid entry keeps that window
unknown even when its sibling is valid, regardless of primary/secondary order.
Missing/null Codex limit IDs mean the legacy default bucket.
Within an unchanged reset timestamp a
lower reading cannot prove a credit reset or a correction; a future provider
adapter needs verified reset-generation evidence to distinguish those cases.

Bounded tails can miss evidence, interleaved accounts are unsupported, and local
logs may not yet include work on another machine. One account per provider and
one decision owner are assumptions. Missing data is **unknown**, never free
capacity. The stricter ten-minute example can wait while the existing half-hour
probe is idle, and a Codex that has not run recently may lack a fresh reading
(`stale_reading`, or `unknown_reading` when none is in the scanned history) until a
Codex job or the probe writes one; the command must not silently spend quota to
refresh itself.

For offline replay or a separate collector, use `--readings FILE --now TIME`.
`TIME` accepts finite epoch seconds (integer, decimal or exponent notation) or
timezone-qualified ISO8601; fractional seconds are kept to microseconds.
The normalized v1 contract is:

```json
{
  "version": 1,
  "providers": {
    "codex": {
      "weekly": {"used_percent": 87, "observed_at": "2027-01-06T10:00:00Z", "resets_at": "2027-01-06T12:00:00Z"},
      "five_hour": {"used_percent": 30, "observed_at": "2027-01-06T10:00:00Z", "resets_at": "2027-01-06T12:00:00Z"},
      "forecast_percent": 180
    }
  }
}
```

Missing/null windows are unknown. A supplied snapshot is trusted to contain the
collector's conservative actual; malformed snapshots are errors rather than
partially accepted capacity. `forecast_percent` is optional display-only data:
changing 180 to 999 cannot change admission, rank, phase or model. The local
adapter does not compute a second forecast. `--now` is for replay/tests only.

For later planning, retain `usage-route.sh forecast` with sample age, horizon,
pace span, and confidence. Compare its elapsed-window estimate with a short recent slope
and queued work, and let bursts decay. Use that to schedule useful backlog and
choose conservative unit estimates, not to declare actual exhaustion. Zero
recent measured rise has quantization uncertainty; no recent sample is unknown.
Do not add a unit's estimate to a forecast that already includes that same
planned work. Meter estimation error by task/model/effort from completed units,
not API prices presented as subscription percentages.

## Make every spawn inherit the decision

The brief generator is implemented. Automatic attachment and argument setting
at all entry points are **designed, not implemented in this first step**:

| Spawn path | Required adapter behavior |
|---|---|
| Claude Agent tool | Before selection/launch, obtain admission, set the actual model/effort through supported fields, and prepend `brief` to the prompt. A hook that merely adds context after selection is insufficient. Where effort cannot be set per call, use a supported configured agent/worker or report unsupported; do not claim the brief sets effort. |
| Raw `codex exec` implementation/fix jobs | A single launch wrapper obtains admission, applies `--model` and the CLI reasoning-effort config, and prepends `brief` on stdin. Raw calls in the managed workflow must be redirected through this boundary. |
| `codex-review.sh`, `claude-review.sh` | Preserve their sandbox, sweep and reviewer eligibility gates; apply the admitted model/effort and same generated fragment. Policy-selected review effort replaces the “omit effort” rule only for opted-in calls. |
| Loops, watcher digests, sweeps, retries, second opinions | Admit each new unit/iteration and each fallback. Inherit the private policy reference, not a copied weekly goal. Resolve policy again before children and descendants launch. |
| Session start and compaction recovery | Render current policy/overrides and point to the admission command. Recovery does not replay an old permission or rely on a summary to preserve deadlines. |

Build these on one helper, not four prompt templates. The generated text carries
provider targets and priorities, the actual backstop, active expiry times, this
unit's provider/model/effort, measured use and reset, and the instruction to finish
defined work and verification. Task-specific acceptance criteria, reviewer
materiality, process safety and scope still accompany it; quota text is not a
replacement for a good task brief. Adapters use structured output, never `eval`
of generated text. Pin the policy digest and decision to the launch record so
missing fragments or mismatched effective CLI settings can be audited.

Full fleet admission also needs **atomic reservations**. Under one local lock,
read fresh observations and outstanding unit claims, subtract remaining estimated
claims per window, decide, reserve, then launch. Release/reconcile on completion
or confirmed failure; a lease expiring is not proof a child stopped. Reconcile
claims with the observation timestamp/generation so already-metered use is not
counted twice. Include coordinator consumption and unmanaged spending in the
margin. Use a single admission owner for several machines; file synchronization
alone is not a distributed lock. Never terminate running jobs just to rebalance.

v1 reserves nothing. Two simultaneous `allow` results can spend the same room;
even serial decisions can do that before the next measurement arrives. Start
with offline replay or a controlled single-unit trial, not a claim that this is
an account-wide enforcement service. An adapter rollout is incomplete until all
spawn paths and fallback paths have tests for inherited goals and effective
settings, plus concurrent-admission tests. Provider-enforced limits remain the
ultimate stop; a local estimate cannot guarantee zero overshoot.

## Reset reminders and owner-enabled redemption

The reset-reminder helper (`scripts/quota-resets.sh`, see
[README-reset-reminders.md](README-reset-reminders.md)) keeps private
credit/observation/receipt records with `add`, `list`, `observe`, `due`,
`due --peek` and `done`; no ledger means no reminder opt-in. It passively reads
usage, reminds within an hour of credit expiry or predicted exhaustion, and
feeds tick or an owner-configured notification scheduler. This admission helper
does not call it. `done` dismisses
locally; it does not prove a reset occurred. Logging alone is not delivery.

Reuse that ledger and nominate one delivery owner independent of the coordinator
context. Keep reminder timing separate from allocation deadlines: a known reset
can activate a sprint; an expiring credit should generate an actionable notice
even when usage is stale. Persist clock times, receipt and delivery state, not
“Wednesday” in memory. Sleeping hosts and failed delivery still need an explicit
unacknowledged/deadline state. Private credit inventories and redemption audit
records must not enter public briefs or the repository.

Add a separate natural-reset reminder keyed by provider, window and reset time,
with a configurable lead (for example the sprint's four-hour boundary) and its
own delivery receipt. It must work without any credit entry: an upcoming weekly
reset and an expiring reset credit are independent notices. On a new observed
window, retire the old pending reset notice. This notification event is a design
extension of the reminder helper.

The reminder helper prohibits agent-triggered resets and interactive usage pickers.
The newly available RPC changes the possible mechanism, **not the owner's
authorization**. Keep that prohibition as the default. A later, explicitly
owner-enabled extension should use `account/rateLimitResetCredit/consume`, never
drive a TUI confirmation. There is no dry run and no undo. Neither a forecast,
a reminder, nor “spend the quota” is authorization to consume a reset credit.
No redemption configuration or implementation is accepted by v1.

Read-only local verification: `codex-cli 0.172.0` generated its app-server JSON
schemas with `codex app-server generate-json-schema --out <scratch-directory>`.
No account RPC was called. The generated contracts distinguish:

- `account/rateLimits/read`: optional reset-credit detail lookup; its response
  has `rateLimitResetCredits.availableCount` and optional detail rows containing
  expiry, status and an opaque credit ID. Missing details do not mean no credits;
  ordinary purchased-credit balance is a different field.
- `account/rateLimitResetCredit/consume`: required `idempotencyKey`, optional
  `creditId`; omitting the ID lets the backend choose. Outcomes include `reset`,
  `nothingToReset`, `noCredit`, `alreadyRedeemed`. This is a version-specific
  schema observation, not a tested account operation or plan-eligibility claim.

A future policy version can add disabled-by-default redemption permissions in
the **same private policy**: provider, named credit scope, authorization expiry,
maximum number of consumptions, minimum actual-use threshold and expiry lead
time. The owner enables that concrete scope once; authorized attempts need not
ask repeatedly. Automatic mode must require an explicitly selected eligible
credit even though the RPC permits an omitted ID. Do not enable it merely by
installing a reminder helper or copying the example quota policy.

Before a consume: acquire the single-owner lock, then re-read credit
eligibility/expiry, actual limits, the owner's live authorization, remaining
consumption budget and unresolved attempts. Under that same lock, reserve the
attempt and durably record the credit, policy digest and one random idempotency
key before invoking once and persisting the outcome. If the result is uncertain, mark the attempt
pending and reconcile account state; never retry with a new key or consume a
different credit speculatively. A retry of the same logical attempt must retain
its idempotency key. `alreadyRedeemed` is not a second new redemption;
`nothingToReset` is not success. Re-read actual windows after a successful reset
before admitting work, invalidate old decisions and bound overrides, then update
the private reminder ledger. An RPC success must not be simulated by writing a
zero-usage observation or dismissing a reminder.

This is intentionally a separate executor from admission: deciding may read
state; redeeming changes the account irreversibly. Its future tests must use a
fake RPC server for successful, refused, expired, timed-out and duplicate-key
attempts. The implementation in this change has no consume code path.

## Cut the prose when the mechanisms are connected

Do not add this whole document to the eagerly loaded protocol. It already calls
for an index rather than an encyclopedia. Proposed cuts, staged with adapter
integration so existing single-repo behavior stays intact:

1. Replace the long continuous-allocation and sprint paragraphs in
   `template/CLAUDE.md` with one opt-in invariant and a pointer. Delete the
   duplicated arithmetic and provider-backstop restatements from the delegation
   skill; keep the command's tested semantics here.
2. Preserve the actual-use hard backstop already used by ordinary allocation.
   Keep bands and forecasts separate from admission: elapsed-window forecasts
   are secondary planning information, with first-day scheduled-window forecasts
   flagged unreliable, so competing engines cannot both authorize a launch.
3. Replace the Codex review “leave effort off” instruction with explicit
   precedence: owner policy selects opted-in jobs' model/effort; legacy jobs keep
   their existing defaults. Retain dedicated reviewer quality requirements and
   enforce compatibility before launch. Eliminate model/effort tables repeated
   across prose and per-job prompts once the policy table supplies them.
4. Move historical measurements and anecdotes out of active instructions into
   the measurement README. Replace long numerical sprint recipes with a link to
   tests. Keep review composition and the materiality bar in one review section;
   quota logic must not silently waive them.
5. Replace “remember to brief every job” with adapter tests covering all spawn
   paths. Retain a short manual checklist only for explicitly unmanaged calls.

The replacement invariant can be four sentences: “For an enabled quota policy,
admit every new unit through the quota command and reservation boundary. Apply
the returned provider/model/effort and attach its generated brief. Forecasts
advise planning; actual usage supplies the hard backstop. Re-evaluate between
units, and leave unmet review requirements open.” The reservation boundary and
adapters must exist before this becomes an enforcement claim.

## First step and acceptance checks

Implemented: strict versioned policy validation; private-path opt-in; passive
local readings or replay snapshots; actual-use and per-unit budget checks;
provider/phase/tier selection; automatic override expiry and reset binding;
structured reasons, short-lived decisions and a common brief renderer. No new
dependencies beyond Python 3; shell regression entry point:

```bash
bash tests/quota-decide.test.sh
```

Fixtures cover 87% actual against a forecast above 100%, quiet/stale readings,
weekly and five-hour caps, missing evidence/costs, reset boundaries, high-water
readings, both Codex window positions, override start/expiry and early reset,
mechanical/review tiers, malformed policy, fractional epoch replay, deterministic
restart recovery, brief rendering, and absence of provider calls or writes.
They exercise neither real subscription use nor redemption. Existing
`usage-route.sh` forecast/sprint behavior remains a separate regression surface.

Known gaps: decisions are evaluated at one instant and carry a `valid_until` of
at most 60 seconds. Cases where a decision is right at evaluation time but no
longer right at some instant before its own `valid_until` are handled for exact
sprint cutoffs with fractional minutes or hours, readings that reach their age
limit or reset inside that window, and log rows stamped slightly in the future;
further cases of this class may remain. Worst effect: an allow stays advertised
for up to 60 seconds after the policy would say wait, so one unit can start up
to a minute after it should have waited for a cap or target. This is bounded because the helper is
opt-in and nothing calls it yet, `valid_until` never exceeds 60 seconds, every
call re-reads its evidence, and provider-enforced limits remain the hard stop.
Reset stamps that differ by more than 180 seconds from the selected one can
split one window, as in `usage-route.sh`. A reading logged just after a reset
can still carry the previous window's percentage. If that percentage meets or
exceeds the cap, it can trigger `actual_backstop` even after fresh lower
readings in the same reset group. The backstop clears when the row drops out of
the scanned log tail, a clearly separate newer reset group is selected, or the
selected window expires.

Next smallest step: one opt-in Codex launch adapter using the generated brief
and effective model/effort, with captured-argv/prompt tests. Then reservations
and remaining spawn adapters, followed by recovery/tick display and a fresh
observation collector. Owner-enabled redemption comes after those mechanisms,
with its own state-machine tests. Measure completed useful work, idle capacity
at reset, unexpected quota stops, stale-data waits and missing-brief launches;
do not optimize merely for a 100% meter.
