#!/usr/bin/env python3
"""Generated traces against the redemption-mark rules of scripts/usage-route.sh.

Each trace knows the true account level at every moment. Sessions report it with a lag of a point, sleepers re-render
the value they last saw, answers in flight at a credit report the old level within 15 minutes, late observers wake
after a credit; credits go to 0 or part of the way; marks are written on time, a few minutes early or late, by the
`redeemed` command from the history as it stood. Checked:
  1. used (status) equals the true level within one point (or the level of up to 15 minutes ago: sessions report as
     rarely as that), from 15 minutes after the latest mark plus the latest a mark is written (the documented lag);
  2. with no marks file, status and forecast are byte for byte what origin/main prints (when MAIN_SCRIPT is given).
Usage: usage-redeemed-property.py ROUTER_SCRIPT [MAIN_SCRIPT] [TRACES]
"""
import json, math, os, random, subprocess, sys, tempfile

ROUTER = sys.argv[1]
MAIN = sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] != '-' else None
TRACES = int(sys.argv[3]) if len(sys.argv) > 3 else 12
BASE = 1900000000                       # artificial epoch
RESET = BASE + 4 * 86400                # the window ends four days after the trace starts


def run(script, mode, env, peek=True):
    args = ['bash', script] + mode.split() + (['--peek'] if peek and mode in ('status',) else [])
    return subprocess.run(args, env=env, capture_output=True, text=True, timeout=60).stdout


def trace(rng):
    """rows (t, sid, p), credits [(t, new_level)], truth function."""
    start = RESET - 604800 + 3 * 86400  # three days into the window
    end = start + 30 * 3600
    ncred = rng.randint(0, 3)
    ctimes = sorted(rng.sample(range(start + 3600, end - 3 * 3600, 3 * 3600), ncred))   # credits at least 3 h apart (marks within 2 h are one credit)
    events = []                         # (t, level after) for climbs and credits
    level, t, ci = rng.randint(20, 60), start, 0
    while t < end:
        if ci < len(ctimes) and t >= ctimes[ci]:
            level = rng.choice([0, 0, max(0, level - rng.randint(10, 60))])
            events.append((ctimes[ci], level, 'credit')); ci += 1
        elif rng.random() < 0.35 and level < 100:
            level += 1
            events.append((t, level, 'use'))
        t += 300
    creds = [(e[0], e[1]) for e in events if e[2] == 'credit']

    def truth(x):
        v = None
        for et, lv, _ in events:
            if et <= x:
                v = lv
        return v if v is not None else events[0][1] if events else level
    first = events[0][1] if events else level

    def level_at(x):
        v = first if not events or x < events[0][0] else None
        for et, lv, _ in events:
            if et <= x:
                v = lv
        return v

    rows = []
    sessions = ['s%d' % i for i in range(rng.randint(3, 7))]
    seen, fell = {}, {}
    for s in sessions:
        kind = rng.choice(['active', 'active', 'active', 'sleeper', 'late'])
        lag = rng.choice([0, 0, 1])
        x = start + rng.randint(0, 3600)
        stop = end if kind != 'sleeper' else start + rng.randint(2, 10) * 3600
        while x < end:
            if kind == 'late' and any(ct < x < ct + 2 * 3600 for ct, _ in creds):
                x += 600; continue  # asleep through the credit, wakes later with a fresh reading
            v = level_at(x)
            if x >= stop:
                v = seen.get(s, v)  # a sleeper re-renders what it last read
            else:
                v = max(0, v - lag)
                for ct, _ in creds:  # an answer in flight at the credit: the old level, within 15 minutes, and only
                    # before this session's first answer after the credit (no real session returned to its old level
                    # after seeing a fall; out-of-order answers inside one session are a recorded known gap)
                    if ct <= x < ct + 900 and not fell.get((s, ct)) and rng.random() < 0.3:
                        v = level_at(ct - 1)
                    elif ct <= x:
                        fell[(s, ct)] = True
                seen[s] = v
            rows.append((x, s, v))
            x += rng.choice([20, 60, 120, 300, 900])
    rows.sort()
    return rows, creds, level_at, end


def write_rows(path, rows, upto):
    with open(path, 'w') as f:
        for t, s, p in rows:
            if t <= upto:
                f.write(json.dumps({'t': t, 'sid': s, 'sd': {'p': p, 'r': RESET}}) + '\n')


# Forecast band: readings are whole percents, so each part of a horizon can lose up to a point to truncation; with two
# parts that is up to 2 points over the 6 h horizon (weight 0.6) and over the 24 h one (weight 0.4), a pace error of
# about 2/6 x 0.6 + 2/24 x 0.4 = 0.23 points per hour, times the hours left, plus 8 points of sampling lag. The defect
# this guards against (a partial credit's level read as use) is off by 37 to 370 points in the same cases.
def band(hours_left):
    return 8 + 0.23 * hours_left


def reference_forecast(rows, marks, t):
    """The forecast the documented rule gives (README, "Recent-pace forecast" and the redemption mark), computed from the
    same rows independently of the router, for these traces only (full horizons, every session falling at a credit, one
    window, no reading at a mark's second): per horizon H (6 and 24 hours), the use is the highest reading up to t minus the
    highest reading strictly before the horizon began; a mark splits the horizon, and a part after a mark counts from its
    first reading (every session here falls at a credit, so every reading after a mark counts). Pace = 0.6 x the 6 h use / 6
    + 0.4 x the 24 h use / 24; forecast = used (the highest reading since the last mark) + pace x hours left."""
    seen = [(tt, v) for tt, _, v in rows if tt <= t]
    past = [m for m in marks if m <= t]
    used = max(v for tt, v in seen if not past or tt > past[-1])

    def use(h):
        hs = t - h * 3600
        total, lo = 0, None
        for hi in past + [None]:   # the parts: readings after lo (a mark) and before hi (the next mark)
            part = [(tt, v) for tt, v in seen if (lo is None or tt > lo) and (hi is None or tt < hi)]
            if part and not (hi is not None and hi < hs):
                before = [v for tt, v in part if tt < hs]
                total += max(v for _, v in part) - (max(before) if before else min(part)[1])
            lo = hi
        return total
    pace = 0.6 * use(6) / 6 + 0.4 * use(24) / 24
    return used + pace * (RESET - t) / 3600.0


def reference_tolerance(hours_left):
    # the router computes the forecast from the unrounded pace and prints it to 1 decimal
    return 0.05 + 1e-6


def forecast_traces(rng, run_env, tmp):
    """Constant true rates with credits (full and partial) and a flat stretch after a partial credit, readings from a day
    before the first credit so every horizon is covered. At 1, 3, 7 and 20 hours after each credit the router's
    end-of-window forecast must equal the documented rule's (reference_forecast, to the router's rounding) and lie within
    BAND of the true end value."""
    fails = checks = 0
    cases = [(1.0, [(10, 0)]), (1.0, [(10, 25)]), (0.5, [(8, 40), (20, 0)]), (0.0, [(10, 25)])]
    for n, (rate, credits) in enumerate(cases):
        start = RESET - 604800 + 2 * 86400
        pre = 74 if rate == 0 else 60 if credits[0][1] >= 30 else 30   # the flat case: 74, a credit to 25, then nothing; a partial credit starts higher
        cts = [(start + h * 3600, lv) for h, lv in credits]
        end = start + 44 * 3600

        def last(t):   # the exact true level: whole points, rate points per hour since the last credit (or the start)
            s0, v0 = start, pre
            for ct, lv in cts:
                if ct <= t:
                    s0, v0 = ct, lv
            return v0 + math.floor(rate * (t - s0) / 3600 + 1e-9)
        rows = []
        for s, off, step in (('a', 0, 120), ('b', 37, 300), ('c', 91, 600)):
            t = start - 86400 + off
            while t <= end:
                rows.append((t, s, last(t)))
                t += step
        rows.sort()
        marks, state = tmp + '/fm%d.jsonl' % n, tmp + '/fs%d.json' % n
        env = dict(run_env, MEGAVIBE_USAGE_MARKS=marks, MEGAVIBE_USAGE_STATE=state)
        for ct, _ in cts:
            write_rows(tmp + '/u.jsonl', rows, ct)
            run(ROUTER, 'redeemed %d' % ct, dict(env, MEGAVIBE_NOW=str(ct)), peek=False)
        for ct, _ in cts:
            for h in (1, 3, 7, 20):
                t = ct + h * 3600
                if t > end or any(ct < c2 <= t for c2, _ in cts):
                    continue
                # the newest reading is 25 minutes old: a pace measured to it, or hours left counted from it, instead of
                # from now, differs from the rule (checks that fall on a reading cannot tell them apart)
                write_rows(tmp + '/u.jsonl', rows, t - 1500)
                out = run(ROUTER, 'forecast', dict(env, MEGAVIBE_NOW=str(t)))
                try:
                    fc = float(out.split('|')[3])
                except (IndexError, ValueError):
                    fc = float('nan')
                if not math.isfinite(fc):   # every case has a day of readings: no forecast is a failure, not a skip
                    checks += 1
                    fails += 1
                    print('FAIL forecast case %d (rate %s, credits %s) at %d h after a credit: no forecast in %r' % (n, rate, credits, h, out.strip()))
                    continue
                true_end = last(t) + rate * (RESET - t) / 3600.0
                ref = reference_forecast([r for r in rows if r[0] <= t - 1500], [c for c, _ in cts], t)
                checks += 1
                if abs(fc - ref) > reference_tolerance((RESET - t) / 3600.0):
                    fails += 1
                    print('FAIL forecast case %d (rate %s, credits %s) at %d h after a credit: %s, documented rule %.2f' % (n, rate, credits, h, fc, ref))
                checks += 1
                if abs(fc - true_end) > band((RESET - t) / 3600.0):
                    fails += 1
                    print('FAIL forecast case %d (rate %s, credits %s) at %d h after a credit: %s, true end %.1f' % (n, rate, credits, h, fc, true_end))
    return checks, fails


def main():
    rng = random.Random(int(os.environ.get('PROPERTY_SEED', '20261205')))
    fails = checks = 0
    tmp = tempfile.mkdtemp(prefix='redeemed-prop.')
    base_env = {k: v for k, v in os.environ.items() if not k.startswith('MEGAVIBE_')}
    base_env.update(HOME=tmp, MEGAVIBE_HOME=tmp + '/mv', MEGAVIBE_USAGE_FILE=tmp + '/u.jsonl')
    for n in range(TRACES):
        rows, creds, level_at, end = trace(rng)
        marks = tmp + '/m%d.jsonl' % n
        state = tmp + '/s%d.json' % n
        env = dict(base_env, MEGAVIBE_USAGE_MARKS=marks, MEGAVIBE_USAGE_STATE=state)
        # the marks, written by the command from the history as it stood (on time, early or late)
        for ct, _ in creds:
            at = ct + rng.choice([0, 0, -240, 300, 1800])
            write_rows(tmp + '/u.jsonl', rows, at)
            run(ROUTER, 'redeemed %d' % at, dict(env, MEGAVIBE_NOW=str(at)), peek=False)
        # 1. used against the truth, stepping through the trace with the state written as launches and hooks do
        latest = lambda x: max([ct + 900 + 1800 for ct, _ in creds if ct <= x] or [0])   # 15 min + the latest mark offset
        for x in range(rows[0][0] + 3600, end, 1800):
            write_rows(tmp + '/u.jsonl', rows, x)
            run(ROUTER, 'status', dict(env, MEGAVIBE_NOW=str(x)), peek=False)
            if x < latest(x):
                continue
            out = run(ROUTER, 'status', dict(env, MEGAVIBE_NOW=str(x)))
            try:
                used = float(out.split('|')[1])
            except (IndexError, ValueError):
                continue
            truth = level_at(x)
            low = min(level_at(y) for y in range(x - 900, x + 1, 60)) - 1   # sessions report as rarely as every 15 minutes
            checks += 1
            if not (low <= used <= truth + 1):
                fails += 1
                print('FAIL trace %d at +%ds: used %s, true %s (credits %s)' % (n, x - rows[0][0], used, truth, creds))
        # 2. no marks: byte for byte what main prints
        if MAIN:
            for x in range(rows[0][0] + 7200, end, 4 * 3600):
                write_rows(tmp + '/u.jsonl', rows, x)
                for mode in ('status', 'forecast'):
                    e = dict(base_env, MEGAVIBE_NOW=str(x), MEGAVIBE_USAGE_MARKS=tmp + '/none', MEGAVIBE_USAGE_STATE=tmp + '/p.json')
                    a, b = run(ROUTER, mode, e), run(MAIN, mode, e)
                    checks += 1
                    if a != b:
                        fails += 1
                        print('FAIL trace %d no-mark %s differs: %r vs main %r' % (n, mode, a, b))
    c, f = forecast_traces(rng, base_env, tmp)
    if os.environ.get("PROPERTY_DEBUG"):
        print("kept", tmp)
    checks += c; fails += f
    print('%d checks, %d failed' % (checks, fails))
    sys.exit(1 if fails else 0)


main()
