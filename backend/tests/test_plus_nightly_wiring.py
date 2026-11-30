#!/usr/bin/env python3
"""How the server runs the nightly OPS+/ERA+ step (backend/api/main.py → plus/nightly.py in a subprocess).

⚠️ THE CHECKS THAT MATTER:
  • PLUS_NIGHTLY unset (or anything but dry_run/write) means OFF: nothing runs after the nightly or the catch-up
  • the admin trigger writes only when asked to ("mode": "write") AND PLUS_NIGHTLY is 'write', and only for the current
    season; anything else is a dry run; a bad season is a 400
  • a failed nightly or catch-up doesn't start the step
  • a report that can't be read, a crash or a timeout is reported as an error (and saved), never as success
  • a written night clears the payload cache; a second run while one is going is turned away
  • /plus/nightly-status reads the saved report (it survives a restart); a database error shows its kind only

No database, no network: the subprocess is replaced. Standalone, no pytest.
Run: <backend python> backend/tests/test_plus_nightly_wiring.py
"""
import json
import os
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, "..", "api"), os.path.join(HERE, ".."), os.path.join(HERE, "..", "scripts")]
os.environ["DATABASE_URL"] = "postgresql://x@localhost/x"           # unreachable on purpose
STORE = tempfile.mkdtemp(prefix="plus_store_")
WSTORE = tempfile.mkdtemp(prefix="war_store_")
os.environ["PLUS_STORE"] = STORE
os.environ["WAR_STORE"] = WSTORE
os.environ.pop("PLUS_NIGHTLY", None)
import main  # noqa: E402
from plus import nightly  # noqa: E402

results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


class Fake:
    def __init__(self, out='', err='', code=0, exc=None):
        self.out, self.err, self.code, self.exc, self.calls = out, err, code, exc, []

    def __call__(self, cmd, **kw):
        self.calls.append((cmd, kw))
        if self.exc:
            raise self.exc
        return subprocess.CompletedProcess(cmd, self.code, self.out, self.err)


print('the switch')
check('unset means off', main._plus_nightly_mode() == 'off')
for v, want in (('dry_run', 'dry_run'), (' WRITE ', 'write'), ('yes', 'off'), ('', 'off')):
    os.environ['PLUS_NIGHTLY'] = v
    check(f'PLUS_NIGHTLY={v!r} → {want}', main._plus_nightly_mode() == want, main._plus_nightly_mode())
os.environ.pop('PLUS_NIGHTLY')
f = Fake(out=json.dumps({'status': 'written'}))
main.subprocess.run = f
check('off: a run does nothing', main._run_plus_nightly('nightly') == {'status': 'off'} and not f.calls)
n = len(main.threading.enumerate())
main._start_plus_nightly('nightly')
check('off: no thread is started after the nightly', len(main.threading.enumerate()) == n)

print('a run')
os.environ['PLUS_NIGHTLY'] = 'dry_run'
f = Fake(out='a log line\n' + json.dumps({'status': 'dry_run', 'season': 2027, 'changes': {'ops': 3, 'era': 1}}))
main.subprocess.run = f
rep = main._run_plus_nightly('nightly')
cmd, kw = f.calls[0]
check('runs `python -m plus.nightly --mode dry_run --root <PLUS_STORE> --war-store <WAR_STORE>` from backend/',
      cmd[1:] == ['-m', 'plus.nightly', '--mode', 'dry_run', '--root', STORE, '--war-store', WSTORE]
      and kw['cwd'] == os.path.dirname(os.path.dirname(os.path.abspath(main.__file__))), (cmd, kw.get('cwd')))
check('in its own process with a timeout', kw.get('timeout') == main._PLUS_NIGHTLY_TIMEOUT_S)
check('the report is the last line of its output', rep['status'] == 'dry_run' and rep['season'] == 2027, rep)
main.subprocess.run = Fake(out='Traceback ...', err='boom', code=1)
check('no readable report → error', main._run_plus_nightly('nightly')['status'] == 'error')
main.subprocess.run = Fake(exc=subprocess.TimeoutExpired('x', 1))
check('a timeout → error', 'timed out' in main._run_plus_nightly('nightly')['error'])
saved = json.load(open(os.path.join(STORE, 'reports', 'latest.json')))
check('...and the error is saved as the latest report', saved['status'] == 'error' and saved.get('finished'), saved)
main._cache.set('k', 'v', 600)
main.subprocess.run = Fake(out=json.dumps({'status': 'unchanged'}))
main._run_plus_nightly('catchup')
check('an unchanged night leaves the payload cache', main._cache.get('k') == 'v')
main.subprocess.run = Fake(out=json.dumps({'status': 'written'}))
main._run_plus_nightly('catchup')
check('a written night clears it', main._cache.get('k') is None)
main._plus_nightly_state['running'] = True
check('a second run while one is going is turned away', main._run_plus_nightly('catchup')['status'] == 'already_running')
main._plus_nightly_state['running'] = False

print('after a failed nightly')
os.environ['PLUS_NIGHTLY'] = 'write'
n = len(main.threading.enumerate())
main._start_plus_nightly('nightly', 'boom: the batters phase failed')
check('a failed nightly doesn\'t start the step', len(main.threading.enumerate()) == n)

print('the admin trigger')
from fastapi import HTTPException  # noqa: E402
f = Fake(out=json.dumps({'status': 'dry_run'}))
main.subprocess.run = f
os.environ['PLUS_NIGHTLY'] = 'off'
r = main.start_plus_nightly({'season': 2026})
time.sleep(0.3)
check('with PLUS_NIGHTLY off it runs a dry run, season passed', r['mode'] == 'dry_run' and r['args'] == ['--season', '2026']
      and f.calls and f.calls[0][0][4] == 'dry_run', (r, f.calls))
os.environ['PLUS_NIGHTLY'] = 'write'
r = main.start_plus_nightly({})
time.sleep(0.3)
check('with PLUS_NIGHTLY write, a request without "mode" is a dry run', r['mode'] == 'dry_run', r)
r = main.start_plus_nightly({'mode': 'write', 'accept_change': True})
time.sleep(0.3)
check('"mode": "write" writes, accept_change passed through', r['mode'] == 'write' and r['args'] == ['--accept-change'], r)
os.environ['PLUS_NIGHTLY'] = 'dry_run'
r = main.start_plus_nightly({'mode': 'write', 'accept_change': True})
time.sleep(0.3)
check('a requested write is a dry run unless PLUS_NIGHTLY is write (accept_change dropped)',
      r['mode'] == 'dry_run' and r['args'] == [], r)
os.environ['PLUS_NIGHTLY'] = 'write'
for body, why in (({'mode': 'write', 'season': 2025}, 'a past season write'), ({'season': 'x'}, 'a non-year'),
                  ({'season': 99999}, 'out of range')):
    try:
        main.start_plus_nightly(body)
        check(f'400 for {why}', False, 'accepted')
    except HTTPException as e:
        check(f'400 for {why}', e.status_code == 400, e.status_code)
time.sleep(0.3)

print('the status endpoint')
os.environ['PLUS_NIGHTLY'] = 'dry_run'
os.remove(os.path.join(STORE, 'reports', 'latest.json'))
check('no report yet → last is null', main.plus_nightly_status()['last'] is None)
nightly.save_report(STORE, {'status': 'dry_run', 'season': 2027, 'seasons': [2026, 2027], 'code': 'abcd1234',
                            'changes': {'ops': 5, 'era': 2}, 'changes_by_season': {'ops': {'2027': 5}},
                            'measures': {'ops_uncomputed': 0, 'era_uncomputed': 1, 'league': {'2027 AL OPS+': 100.1}},
                            'warnings': ['a', 'b']})
st = main.plus_nightly_status()
check('reads the saved report: status, seasons, changes, uncomputed, league, warning count',
      st['last']['status'] == 'dry_run' and st['last']['seasons'] == [2026, 2027] and st['last']['changes'] == {'ops': 5, 'era': 2}
      and st['last']['uncomputed'] == [0, 1] and st['last']['league'] == {'2027 AL OPS+': 100.1}
      and st['last']['warnings'] == 2 and st['last']['finished'], st)
check('and says which mode the server is in', st['mode'] == 'dry_run')
nightly.save_report(STORE, {'status': 'error', 'season': 2027,
                            'error': 'OperationalError: connection to server at "db.internal" (10.0.0.1), user "postgres" failed'})
check('a database error shows its kind only (no host or user)', main.plus_nightly_status()['last']['error'] == 'OperationalError')
nightly.save_report(STORE, {'status': 'written', 'season': 2027, 'code': 'abcd1234'})
check('a written run is also kept as last_written (the jump check\'s reference)',
      json.load(open(os.path.join(STORE, 'reports', 'last_written.json')))['code'] == 'abcd1234')
nightly.save_report(STORE, {'status': 'dry_run', 'season': 2027, 'code': 'ffff0000'})
check('...and a later dry run doesn\'t replace it', json.load(open(os.path.join(STORE, 'reports', 'last_written.json')))['code'] == 'abcd1234')

os.environ.pop('PLUS_NIGHTLY', None)
print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
