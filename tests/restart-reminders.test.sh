#!/bin/bash
# Generated harness payloads; no live Claude, processes or tmux required.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd -P)
python3 - "$REPO" <<'PY'
import json
import os
import random
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

repo = Path(sys.argv[1])
passed = failed = 0

def check(label, fn):
    global passed, failed
    try:
        fn()
        passed += 1
        print('PASS ' + label, flush=True)
    except (AssertionError, ValueError, subprocess.TimeoutExpired) as e:
        failed += 1
        print('FAIL ' + label + ': ' + str(e), flush=True)

with tempfile.TemporaryDirectory(prefix='restart-reminders-') as tmp:
    root = Path(tmp)
    project = root / 'project'
    logs = project / '.agent/LOGS'
    logs.mkdir(parents=True)
    home = root / 'home'
    mv = home / '.megavibe'
    (mv / 'scripts').mkdir(parents=True)
    shutil.copy2(repo / 'scripts/restart.sh', mv / 'scripts/restart.sh')
    (mv / '.update-applied').write_text('v2')
    env = dict(os.environ, HOME=str(home), MEGAVIBE_HOME=str(mv),
               MEGAVIBE_LAUNCH_VERSION='v1', MEGAVIBE_DISK_WATCH='0',
               MEGAVIBE_BG_WATCH='1', MEGAVIBE_WATCHER='0',
               CLAUDE_CONFIG_DIR=str(home / '.claude'))
    for key in ('MEGAVIBE_RESTART_MARKER', 'MEGAVIBE_RESTART_PICKUP',
                'MEGAVIBE_BG_MATCH_DEADLINE_SECS'):
        env.pop(key, None)
    hooks = repo / 'template/.claude/hooks'
    def run(script, payload='', args=(), overrides=None, timeout=15):
        data = payload if isinstance(payload, str) else json.dumps(payload)
        result = subprocess.run(['/bin/bash', str(script), *args], input=data,
                                text=True, capture_output=True, cwd=project,
                                env=dict(env, **(overrides or {})), timeout=timeout)
        assert result.returncode == 0, (result.returncode, result.stderr[:300])
        assert not result.stderr, result.stderr[:300]
        return result.stdout
    def hook(name, payload, **kw):
        return run(hooks / (name + '.sh'), payload, **kw)
    def stop(sid, tasks=None, **kw):
        result = dict(hook_event_name='Stop', session_id=sid, **kw)
        if tasks is not None:
            result['background_tasks'] = tasks
        return result
    def task(id, **kw):
        return dict(dict(id=id, status='running'), **kw)
    def tracked(sid, tasks):
        (logs / ('.bg-tasks.' + sid + '.jsonl')).write_text(''.join(
            json.dumps(dict(id=t['id'], path=t.get('path', ''), kind='bash',
                            started=t.get('started', int(time.time()) - 600), nudged=0)) + '\n'
            for t in tasks))
    def message(out):
        obj = json.loads(out)
        return obj.get('reason', obj.get('systemMessage', ''))

    def midturn():
        payload = dict(hook_event_name='PostToolUse', session_id='midturn',
                       tool_name='Read', tool_input={'file_path': 'README.md'}, tool_response={})
        out = hook('log-tool-event', payload)
        assert '/megavibe-restart' not in out
        assert not (project / '.agent/sessions/midturn/.update-nudge-seen').exists()
        out = message(hook('nudge-restart', stop('midturn', [])))
        assert out.index('0 running') < out.index('/megavibe-restart')
    check('1 mid-turn update offer defers to the current Stop inventory', midturn)

    bulk = [task('task-%05d-' % i + 'x' * 160, command='sleep 600') for i in range(8000)]
    def large_nudge():
        out = hook('nudge-restart', stop('large', bulk))
        text = message(out)
        assert len(out.encode()) < 4000
        assert '8000 running' in text and '/megavibe-restart' not in text
        assert '.background-inventory.large.json' in text
        assert len(json.loads((logs / '.background-inventory.large.json').read_text())) == 8000
        assert (mv / '.restart-nudged.large.v2.busy').exists()
        assert not (mv / '.restart-nudged.large.v2').exists()
        assert hook('nudge-restart', stop('large', bulk)) == ''
        assert '/megavibe-restart' in message(hook('nudge-restart', stop('large', [])))
        # Armed restart capture and subsequent PostToolUse also ingest large files.
        helper = mv / 'scripts/restart.sh'
        original = helper.read_bytes()
        marker = root / 'restart-marker'
        marker.touch()
        helper.write_text('#!/bin/bash\n[ "$1" = active ]\n')
        active_env = {'MEGAVIBE_RESTART_MARKER': str(marker), 'MEGAVIBE_BG_WATCH': '0'}
        tracked('armed', bulk)
        snapshot = logs / '.restart-tasks.armed.json'
        snapshot.write_text(json.dumps(bulk))
        try:
            assert hook('watch-background', stop('armed', bulk), overrides=active_env) == ''
            assert len(json.loads(snapshot.read_text())) == 8000
            output = root / 'new.output'
            output.touch()
            payload = dict(hook_event_name='PostToolUse', session_id='armed', tool_name='Agent',
                           tool_input={'description': 'fixture'},
                           tool_response={'isAsync': True, 'agentId': 'new-job', 'outputFile': str(output)})
            active_env['MEGAVIBE_BG_WATCH'] = '1'
            hook('watch-background', payload, overrides=active_env)
            assert len(json.loads(snapshot.read_text())) == 8001
            before = snapshot.read_bytes()
            payload['transcript_path'] = '/example/armed/subagents/agent-child.jsonl'
            payload['tool_response']['agentId'] = 'child-job'
            hook('watch-background', payload, overrides=active_env)
            assert snapshot.read_bytes() == before
        finally:
            helper.write_bytes(original)
    check('2 long bulk inventories use bounded text and retain the full list', large_nudge)

    def live_first():
        tasks = [task('recent', started=int(time.time())), task('overdue'), task('complete', status='completed')]
        tracked('mixed', tasks)
        out = message(hook('watch-background', stop('mixed', tasks)))
        inventory, due = out.split('Need a heartbeat', 1)
        assert '2 running' in inventory and 'recent' in inventory and 'overdue' in inventory
        assert 'recent' not in due and 'complete' not in inventory
        assert 'overdue' in due
    check('3 watcher leads with all live tasks before overdue tasks', live_first)

    def no_jq():
        empty_bin = root / 'empty-bin'
        empty_bin.mkdir()
        for args in (('tasks',), ('tasks', 'missing')):
            out = run(repo / 'scripts/restart.sh', args=args, overrides={'PATH': str(empty_bin)})
            assert 'unknown' in out and 'jq' in out
        for name in ('nudge-restart', 'watch-background', 'log-tool-event'):
            assert hook(name, stop('missing', []), overrides={'PATH': str(empty_bin)}) == ''
    check('4 tasks and hooks degrade gracefully without jq', no_jq)

    def unknown():
        sid = 'unknown'
        (logs / ('.restart-tasks.' + sid + '.json')).write_text('[]')
        for payload in (stop(sid), stop(sid, {}), stop(sid, [None]), stop(sid, [{}]),
                        stop(sid, [], agent_id='child'),
                        stop(sid, [], transcript_path='/example/subagents/agent-child.jsonl'),
                        stop(sid, [], stop_hook_active=True)):
            assert hook('nudge-restart', payload, overrides={'MEGAVIBE_BG_WATCH': '0'}) == ''
            assert not (mv / ('.restart-nudged.' + sid + '.v2')).exists()
        # Failure to save the full inventory leaves the one-shot flag unclaimed.
        blocked = logs / '.background-inventory.unwritable.json'
        blocked.mkdir()
        assert hook('nudge-restart', stop('unwritable', [])) == ''
        assert not (mv / '.restart-nudged.unwritable.v2').exists()
        # A non-directory LOGS path simulates an unusable inventory destination.
        saved = project / '.agent/saved-logs'
        logs.rename(saved)
        logs.write_text('unavailable')
        try:
            assert hook('nudge-restart', stop('unwritable', [])) == ''
            assert not (mv / '.restart-nudged.unwritable.v2').exists()
        finally:
            logs.unlink()
            saved.rename(logs)
        assert '/megavibe-restart' in message(hook('nudge-restart', stop(sid, [])))
    check('5 missing or malformed inventory never authorizes an offer', unknown)

    def isolation():
        tracked('parent', [task('parent-job')])
        path = logs / '.bg-tasks.parent.jsonl'
        before = path.read_bytes()
        doubled = json.dumps(stop('parent', [task('parent-job')])) + '\n' + json.dumps(stop('sibling', []))
        for name in ('watch-background', 'nudge-restart'):
            assert hook(name, doubled) == ''
        assert path.read_bytes() == before
        for payload in ('{}\n{', '[]', '{}',
                        json.dumps(dict(stop('parent', []), hook_event_name='Stop\0Bash\0other'))):
            assert hook('watch-background', payload) == ''
        assert path.read_bytes() == before
        output = root / 'child.output'
        output.touch()
        payload = dict(hook_event_name='PostToolUse', session_id='parent', tool_name='Agent',
                       transcript_path='/example/parent/subagents/agent-child.jsonl',
                       tool_input={'description': 'fixture'},
                       tool_response={'isAsync': True, 'agentId': 'child-job', 'outputFile': str(output)})
        assert 'Do not arm a Monitor' in hook('watch-background', payload)
        assert path.read_bytes() == before
        assert not (logs / '.restart-tasks.parent.json').exists()
        assert 'child-job' not in message(hook('watch-background', stop('parent', [task('parent-job')])))
    check('6 multiple payloads and path-only subagents cannot mix session state', isolation)

    def assert_unknown(out, sid, tasks):
        obj = json.loads(out)
        text = message(out)
        assert 'decision' not in obj and 'reason' not in obj, obj
        assert 'coverage UNKNOWN' in text and 'could not be checked in time' in text, text
        assert '%d running' % len(tasks) in text and tasks[0]['id'][:128] in text, text
        assert 'Need a heartbeat' not in text and 'no heartbeat' not in text
        assert len(out.encode()) < 6000, len(out.encode())
        inventory = logs / ('.background-inventory.' + sid + '.json')
        assert [r['id'] for r in json.loads(inventory.read_text())] == [t['id'] for t in tasks]
        assert not nudged_ids(sid)
        assert not (logs / ('.background-reminder.' + sid + '.txt')).exists()

    def density():
        tracked('dense', bulk)
        start = time.monotonic()
        out = hook('watch-background', stop('dense', bulk), timeout=5,
                   overrides={'MEGAVIBE_BG_MATCH_DEADLINE_SECS': '0'})
        elapsed = time.monotonic() - start
        assert elapsed < 3, elapsed  # Zero deadline plus inventory/report overhead.
        assert_unknown(out, 'dense', bulk)
        print('  full-density zero-deadline watcher: %.3f s' % elapsed, flush=True)

    def heartbeat_recipe():
        # Obtain the actual Bash recipe, including its quoting and printf text.
        temp = root / 'recipe-tmp'
        output = temp / ('claude-%d' % os.getuid()) / 'fixture/session/tasks/recipe-job.output'
        output.parent.mkdir(parents=True, exist_ok=True)
        output.touch()
        out = hook('watch-background', dict(hook_event_name='PostToolUse', session_id='recipe',
            tool_name='Bash', tool_input={'run_in_background': True, 'command': 'sleep 600'},
            tool_response={'backgroundTaskId': 'recipe-job'}), overrides={'TMPDIR': str(temp)})
        context = json.loads(out)['hookSpecificOutput']['additionalContext']
        recipe = context.split('command:\n', 1)[1].split('\nEach beat', 1)[0]
        assert 'while sleep ' in recipe and 'wc -c' in recipe and 'tail -c 200' in recipe
        return lambda id, path: recipe.replace(str(output), path).replace('recipe-job', id)

    def realistic_tasks(count, recipe, orphans=True):
        workers = [task('worker-%04d' % i, path='/example/output-%04d.log' % i,
                        command='sleep 600') for i in range(count)]
        beats = []
        for i, worker in enumerate(workers):
            # Mix coverage by ID alone, path alone, both, and an orphaned beat.
            target_id = worker['id'] if i % 4 in (1, 3) or (not orphans and i % 4 == 0) else 'absent-%04d' % i
            target_path = worker['path'] if i % 4 in (2, 3) else '/example/absent-%04d.log' % i
            beats.append(task('heartbeat-%04d' % i, command=recipe(target_id, target_path)))
        return workers + beats

    def nudged_ids(sid):
        return {r['id'] for r in map(json.loads,
            (logs / ('.bg-tasks.' + sid + '.jsonl')).read_text().splitlines()) if r['nudged']}

    def brute_due(tasks):
        live = [t for t in tasks if t['status'] == 'running']
        def names(command, worker):
            return worker['id'] in command or bool(worker.get('path') and worker['path'] in command)
        return {w['id'] for w in live
                if not any(t['id'] != w['id'] and names(t.get('command') or '', w) for t in live)
                and not any(t['id'] != w['id'] and names(w.get('command') or '', t) for t in live)}

    def realistic_density():
        recipe = heartbeat_recipe()
        rng = random.Random(42)
        # Independent realistic IDs and paths avoid an artificially tiny shared trie.
        def token():
            return '%032x' % rng.getrandbits(128)
        workers = [task(token()[:12], path='/example/claude-501/' + token() + '/' +
                        token() + '/tasks/' + token()[:12] + '.output',
                        command='sleep 600') for _ in range(4000)]
        beats = [task(token()[:12], command=recipe(w['id'], w['path'])) for w in workers]
        tasks = workers + beats
        for deadline in ('0', '1', None):
            sid = 'realistic-' + (deadline or 'default')
            tracked(sid, tasks)
            state = logs / ('.bg-tasks.' + sid + '.jsonl')
            before = state.read_bytes()
            start = time.monotonic()
            overrides = {} if deadline is None else {'MEGAVIBE_BG_MATCH_DEADLINE_SECS': deadline}
            out = hook('watch-background', stop(sid, tasks), overrides=overrides, timeout=6)
            elapsed = time.monotonic() - start
            budget = 2 if deadline is None else int(deadline)
            print('  realistic randomized 8000-task watcher (4000 workers + 4000 heartbeats), '
                  '%s s deadline: %.3f s' % (budget, elapsed), flush=True)
            assert elapsed < budget + 3, elapsed
            assert_unknown(out, sid, tasks)
            assert state.read_bytes() == before, 'timeout changed coverage/nudge state'
            assert hook('watch-background', stop(sid, tasks, stop_hook_active=True),
                        overrides=overrides) == '', 'active Stop cycle must not repeat'
    check('7 full tracking density uses the deadline and retains inventory', density)
    check('realistic 8000-task coverage times out without blocking or losing inventory', realistic_density)

    def coverage_oracle():
        recipe = heartbeat_recipe()
        small = realistic_tasks(16, recipe)
        # Substrings, shared paths, overlapping suffixes, self references,
        # control characters and literal escapes must retain contains semantics.
        small += [task('prefix'), task('fix'), task('prefix-long'),
                  task('self-only', command=recipe('self-only', '/example/self.log')),
                  task('shared-a', path='/example/shared file.log'),
                  task('shared-b', path='/example/shared file.log'),
                  task('escaped', path='/example/line\nwith\tback\\slash.log'),
                  task('unicode', path='/example/café.log'),
                  task('punctuation', path='/example/[a]^-.log'),
                  task('punctuation-beat', command=recipe('untracked', '/example/[a]^-.log')),
                  task('suffix-beat', command=recipe('prefix-longer', '/example/shared file.log')),
                  task('escape-beat', command=recipe('untracked', '/example/line\nwith\tback\\slash.log')),
                  task('unicode-beat', command=recipe('untracked', '/example/café.log')),
                  task('finished-beat', status='completed', command=recipe('worker-0000', '/absent')),
                  task('null-command', command=None)]
        rng = random.Random(0)
        for order in range(3):
            rng.shuffle(small)
            sid = 'oracle-%d' % order
            tracked(sid, small)
            hook('watch-background', stop(sid, small))
            assert nudged_ids(sid) == brute_due(small), (nudged_ids(sid), brute_due(small))
    check('default deadline preserves the normal-size substring oracle', coverage_oracle)

    def slow_matching_processes():
        bin_dir = root / 'slow-match-bin'
        bin_dir.mkdir()
        pid_file = root / 'slow-match.pid'
        for tool in ('jq', 'awk'):
            shim = bin_dir / tool
            shim.write_text('#!/bin/bash\n'
                'if { [ "$SLOW_MATCH" = jq ] && [ "${1:-}" = -r ] && '
                '[ "${2:-}" = --slurpfile ]; } || '
                '{ [ "$SLOW_MATCH" = state ] && [ "${1:-}" = -sc ]; } || '
                '{ [ "$SLOW_MATCH" = awk ] && [ "${1:-}" = -F ]; }; then\n'
                '  echo "$$" > "$SLOW_PID"\n  exec sleep 30\nfi\n'
                'exec "$REAL_' + tool.upper() + '" "$@"\n')
            shim.chmod(0o755)
        for mode in ('jq', 'state', 'awk'):
            sid = 'slow-' + mode
            tasks = [task('slow-worker'), task('slow-beat', command='tail slow-worker')]
            tracked(sid, tasks)
            before = (logs / ('.bg-tasks.' + sid + '.jsonl')).read_bytes()
            overrides = {'PATH': str(bin_dir) + os.pathsep + env['PATH'],
                         'REAL_JQ': shutil.which('jq'), 'REAL_AWK': shutil.which('awk'),
                         'SLOW_MATCH': mode, 'SLOW_PID': str(pid_file),
                         'MEGAVIBE_BG_MATCH_DEADLINE_SECS': '01'}
            start = time.monotonic()
            try:
                out = hook('watch-background', stop(sid, tasks), overrides=overrides, timeout=5)
                assert time.monotonic() - start < 4
                assert_unknown(out, sid, tasks)
                assert (logs / ('.bg-tasks.' + sid + '.jsonl')).read_bytes() == before
                pid = int(pid_file.read_text())
                # The deadline must reap the entire matching pipeline, including
                # state-reading process substitutions, and leave no sleeping child.
                for _ in range(10):
                    try:
                        os.kill(pid, 0)
                    except ProcessLookupError:
                        break
                    time.sleep(0.1)
                else:
                    raise AssertionError('matching child survived the deadline: ' + mode)
            finally:
                if pid_file.exists():
                    try:
                        os.kill(int(pid_file.read_text()), 9)
                    except ProcessLookupError:
                        pass
                    pid_file.unlink()
    check('deadline kills slow jq, state reads and awk without leaving children', slow_matching_processes)

    def full_preview():
        snapshot = logs / '.restart-tasks.preview.json'
        snapshot.write_text(json.dumps(bulk))
        for form in ((), ('full',), ('--full',)):
            out = run(repo / 'scripts/restart.sh', args=('tasks', 'preview', *form))
            assert len(out.encode()) < 4000
            assert '8000' in out and str(snapshot.relative_to(project)) in out
        assert len(json.loads(snapshot.read_text())) == 8000
    check('8 tasks full is bounded and points to the complete snapshot', full_preview)

    def snapshot_isolation():
        tracked('observed', [task('own-job')])
        sibling = logs / '.restart-tasks.sibling.json'
        sibling.write_text('[{"id":"sibling-job"}]')
        before = {p.name: p.read_bytes() for p in logs.iterdir() if p.is_file()}
        out = run(repo / 'scripts/restart.sh', args=('tasks', 'observed'))
        assert 'own-job' in out and 'sibling-job' not in out
        assert before == {p.name: p.read_bytes() for p in logs.iterdir() if p.is_file()}
        snapshot = logs / '.restart-tasks.observed.json'
        snapshot.write_text('[]')
        newer = int(time.time()) + 2
        os.utime(snapshot, (newer, newer))
        assert '0 running' in run(repo / 'scripts/restart.sh', args=('tasks', 'observed'))
        snapshot.write_text('{')
        os.utime(snapshot, (newer, newer))
        assert 'unknown' in run(repo / 'scripts/restart.sh', args=('tasks', 'observed'))
        assert 'unknown' in run(repo / 'scripts/restart.sh', args=('tasks', 'absent'))
    check('snapshot previews stay read-only and isolated, with unknown evidence explicit', snapshot_isolation)

    def newer_tool_records():
        sid = 'newer-record'
        snapshot = logs / ('.restart-tasks.' + sid + '.json')
        snapshot.write_text('[]')
        os.utime(snapshot, (1, 1))
        output = root / 'preview.output'
        output.touch()
        hook('watch-background', dict(hook_event_name='PostToolUse', session_id=sid,
             tool_name='Agent', tool_input={'description': 'fixture'},
             tool_response={'isAsync': True, 'agentId': 'new-job', 'outputFile': str(output)}))
        out = run(repo / 'scripts/restart.sh', args=('tasks', sid))
        assert 'new-job' in out and '0 running' not in out, out
        assert '.bg-tasks.' + sid in out
    check('newer tool evidence supersedes an old empty preview', newer_tool_records)

    def same_second_preview():
        sid = 'fractional-record'
        snapshot = logs / ('.restart-tasks.' + sid + '.json')
        snapshot.write_text('[]')
        tracked(sid, [task('new-fractional-job')])
        recorded = logs / ('.bg-tasks.' + sid + '.jsonl')
        second = 1700000000 * 10**9
        os.utime(snapshot, ns=(second + 100000000, second + 100000000))
        for fraction in (900000000, 100000000):
            os.utime(recorded, ns=(second + fraction, second + fraction))
            out = run(repo / 'scripts/restart.sh', args=('tasks', sid))
            assert '0 running' not in out and 'new-fractional-job' in out, out
        # A definitely later Stop can still establish zero running tasks.
        os.utime(snapshot, ns=(second + 2 * 10**9, second + 2 * 10**9))
        assert '0 running' in run(repo / 'scripts/restart.sh', args=('tasks', sid))
    check('same-second and tied mtimes keep newer tool evidence visible', same_second_preview)

    def distinct_inventory_ids():
        ids = ['x' * 128 + suffix for suffix in ('-a', '-b')]
        out = hook('watch-background', stop('distinct', [task(id) for id in ids]),
                   args=('--inventory',))
        saved = json.loads((logs / '.background-inventory.distinct.json').read_text())
        assert [row['id'] for row in saved] == ids, 'full inventory truncated identifiers'
        assert len(out.encode()) < 1000
    check('full inventory retains distinct long identifiers', distinct_inventory_ids)

    def independent_inventory():
        for interval in ('090', '080'):
            out = hook('nudge-restart', stop('interval-' + interval, []),
                       overrides={'MEGAVIBE_BG_CHECK_SECS': interval})
            assert '0 running' in message(out)
    check('update inventory does not depend on heartbeat arithmetic', independent_inventory)

    def failed_delivery():
        read_fd, write_fd = os.pipe()
        os.close(read_fd)
        try:
            result = subprocess.run(['/bin/bash', str(hooks / 'nudge-restart.sh')],
                input=json.dumps(stop('closed-output', [])), text=True, stdout=write_fd,
                stderr=subprocess.PIPE, cwd=project, env=env, timeout=15)
        finally:
            os.close(write_fd)
        assert result.returncode == 0, result.returncode
        assert not result.stderr, result.stderr
        assert not (mv / '.restart-nudged.closed-output.v2').exists()
        assert '/megavibe-restart' in message(hook('nudge-restart', stop('closed-output', [])))
    check('closed stdout releases the update claim and exits successfully', failed_delivery)

    def malformed_registry():
        registry = home / '.claude/sessions'
        registry.mkdir(parents=True, exist_ok=True)
        entry = registry / (str(os.getpid()) + '.json')
        entry.write_text('{')
        try:
            assert 'unknown' in run(repo / 'scripts/restart.sh', args=('tasks',))
        finally:
            entry.unlink()
    check('malformed current-session registry reports unknown', malformed_registry)

    # Model another inventory publisher replacing the shared destination just
    # after our rename. Rendering must still use this invocation's observation.
    def concurrent_inventory():
        bin_dir = root / 'publish-bin'
        bin_dir.mkdir()
        replacement = root / 'other-inventory.json'
        mv_shim = bin_dir / 'mv'
        mv_shim.write_text('#!/bin/bash\n"$REAL_MV" "$@" || exit $?\n'
                           'case "${!#}" in *.background-inventory.*.json) '
                           'cp "$OTHER_INVENTORY" "${!#}" ;; esac\n')
        mv_shim.chmod(0o755)
        overrides = {'PATH': str(bin_dir) + os.pathsep + env['PATH'],
                     'REAL_MV': shutil.which('mv'), 'OTHER_INVENTORY': str(replacement)}
        for sid, own, other in [('race-empty', [], [task('other-job')]),
                                ('race-busy', [task('own-job')], [])]:
            replacement.write_text(json.dumps(other))
            text = message(hook('nudge-restart', stop(sid, own), overrides=overrides))
            assert str(len(own)) + ' running' in text, text
            assert 'other-job' not in text
            assert ('/megavibe-restart' in text) == (len(own) == 0)
    check('concurrent inventory publication cannot change a rendered offer', concurrent_inventory)

    def private_report_temps():
        bin_dir = root / 'temp-bin'
        bin_dir.mkdir()
        audit = root / 'temp-audit.jsonl'
        # Audit creation, permissions and cleanup without redirecting any write.
        shim = bin_dir / 'mktemp'
        shim.write_text('#!/bin/bash\np=$("$REAL_MKTEMP" "$@") || exit $?\n'
                        'printf "%s\\n" "$p" >> "$TEMP_AUDIT"\n'
                        'printf "%s\\n" "$p"\n')
        shim.chmod(0o755)
        overrides = {'PATH': str(bin_dir) + os.pathsep + env['PATH'],
                     'REAL_MKTEMP': shutil.which('mktemp'), 'TEMP_AUDIT': str(audit)}
        tracked('private-temps', [task('job-a')])
        assert 'Need a heartbeat' in message(hook('watch-background',
            stop('private-temps', [task('job-a')]), overrides=overrides))
        allocated = audit.read_text().splitlines() if audit.exists() else []
        assert len(allocated) == 2, 'both new reports must allocate private temporary files'
        assert len(set(allocated)) == 2 and all(not (project / p).exists() for p in allocated)
        for name in ('.background-inventory.private-temps.json', '.background-reminder.private-temps.txt'):
            assert (logs / name).stat().st_mode & 0o777 == 0o600
    check('new inventory and heartbeat reports use private temporary files', private_report_temps)

    def report_destination():
        sid = 'report-directory'
        tasks = [task('job-a')]
        tracked(sid, tasks)
        destination = logs / ('.background-reminder.' + sid + '.txt')
        destination.mkdir()
        state = logs / ('.bg-tasks.' + sid + '.jsonl')
        before = state.read_bytes()
        assert hook('watch-background', stop(sid, tasks)) == ''
        assert not list(destination.iterdir())
        assert state.read_bytes() == before
    check('heartbeat report rejects a non-file destination before consuming a nudge', report_destination)

    def coverage():
        cases = [('by-id', 'tail job-a', ''), ('by-path', 'tail /example/custom.log', '/example/custom.log'),
                 ('quoted', 'tail "/example/file with spaces.log"', '/example/file with spaces.log')]
        for sid, command, path in cases:
            tasks = [task('job-a', path=path), task('monitor', command=command)]
            tracked(sid, tasks)
            assert hook('watch-background', stop(sid, tasks)) == '', sid
        tracked('self', [task('job-a')])
        assert 'Need a heartbeat (1)' in message(hook('watch-background', stop('self', [task('job-a', command='echo job-a')])))
    check('coverage matches IDs and quoted paths but excludes self references', coverage)

print('restart-reminders tests: %d passed, %d failed' % (passed, failed))
sys.exit(bool(failed))
PY
