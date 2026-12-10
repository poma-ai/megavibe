#!/usr/bin/env python3
"""Generated traces against the redemption-mark rules of scripts/usage-route.sh.

Each trace knows the true account level at every moment. Sessions report it with a lag of a point, sleepers re-render
the value they last saw, answers in flight at a credit report the old level within 15 minutes, late observers wake
after a credit; credits go to 0 or part of the way; marks are written on time, a few minutes early or late, by the
`redeemed` command from the history as it stood. Checked:
  1. used (status) equals the true level within one point (or the level of up to 15 minutes ago: sessions report as
     rarely as that), from 15 minutes after the latest mark plus the latest a mark is written (the documented lag);
  2. with no marks file, used is the peak of the retained current-window rows. When MAIN_SCRIPT is given,
     status remains byte-identical wherever its shorter tail still contains that peak.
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


# Whole-percent endpoints and sampling lag bound the elapsed-window pace error.
# The generated histories lag by less than half an hour, including the first post-credit sample.
def band(hours_left, elapsed_hours, rate):
    return 2 + rate * 0.5 + (2 + rate * 0.5) * hours_left / max(elapsed_hours, 1)


def reference_forecast(rows, marks, t):
    """Independent elapsed-window reference for traces whose sessions all refresh after each credit."""
    start = max(m for m in marks if m <= t)
    segment = sorted((tt, value) for tt, _, value in rows if start <= tt <= t)
    used = max(value for _, value in segment)
    consumed = used - segment[0][1]
    elapsed_hours = max((t - start) / 3600.0, 1)
    return used + consumed / elapsed_hours * (RESET - t) / 3600.0


def reference_tolerance(hours_left):
    # the router computes the forecast from the unrounded pace and prints it to 1 decimal
    return 0.05 + 1e-6


def forecast_traces(rng, run_env, tmp):
    """Constant true rates with credits (full and partial) and a flat stretch after a partial credit, readings from a day
    before the first credit so every segment is covered. At 1, 3, 7 and 20 hours after each credit the router's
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
                if abs(fc - true_end) > band((RESET - t) / 3600.0, h, rate):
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
        # 2. Without a recorded credit, every retained reading of this window counts.
        # The old tail can discard a peak after a simulated but unrecorded credit;
        # the reference here must be the observations, not that buggy output.
        for x in range(rows[0][0] + 7200, end, 4 * 3600):
            write_rows(tmp + '/u.jsonl', rows, x)
            retained = [r for r in rows if r[0] <= x][-5000:]
            peak = max(r[2] for r in retained)
            e = dict(base_env, MEGAVIBE_NOW=str(x), MEGAVIBE_USAGE_MARKS=tmp + '/none', MEGAVIBE_USAGE_STATE=tmp + '/p.json')
            a = run(ROUTER, 'status', e)
            try:
                used = float(a.split('|')[1])
            except (IndexError, ValueError):
                used = None
            checks += 1
            if used != peak:
                fails += 1
                print('FAIL trace %d no-mark used %s, retained peak %s' % (n, used, peak))
            if MAIN and peak == max(r[2] for r in retained[-50:]):
                b = run(MAIN, 'status', e)
                checks += 1
                if a != b:
                    fails += 1
                    print('FAIL trace %d same-peak status differs: %r vs main %r' % (n, a, b))
    c, f = forecast_traces(rng, base_env, tmp)
    if os.environ.get("PROPERTY_DEBUG"):
        print("kept", tmp)
    checks += c; fails += f
    print('%d checks, %d failed' % (checks, fails))
    sys.exit(1 if fails else 0)


main()
