#!/usr/bin/env python3
"""Our own WAR, version 3 (approved 2026-12-24): version 2's formula and settings, run on corrected season lines (plate
appearances, sacrifice hits, and the four 1947 seasons that had Negro Leagues games added in).

⚠️ THE CHECKS THAT MATTER:
  • war_params_v3.json differs from war_params_v2.json only in version and frozen_at
  • v3 is the default everywhere a version is picked (compute, build_history), so the nightly writes the served version
  • the corrected inputs are in: Boudreau 1944 is rated on 681 plate appearances, Doby 1947 on Cleveland's 33
  • a fresh v3 run matches tests/fixtures/war_v3_golden.json (when the input files are on this machine; SKIPPED, not
    passed, without them)

Standalone, no pytest. Run: <backend python> backend/tests/test_war_v3_package.py
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
BACKEND = os.path.dirname(HERE)
sys.path.insert(0, BACKEND)
results = []


def check(label, ok, detail=""):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  ({detail})"))


PDIR = os.path.join(BACKEND, 'war', 'params')
P2 = json.load(open(os.path.join(PDIR, 'war_params_v2.json')))
P3 = json.load(open(os.path.join(PDIR, 'war_params_v3.json')))
from war.compute import DEFAULT_PARAMS, compute                                 # noqa: E402

print("v3's settings are v2's")
check('version is v3', P3.get('version') == 'v3', P3.get('version'))
diff = sorted(k for k in set(P2) | set(P3) if P2.get(k) != P3.get(k))
check('only version and frozen_at differ', diff == ['frozen_at', 'version'], diff)
check('v3 is the default settings file', os.path.basename(DEFAULT_PARAMS) == 'war_params_v3.json', DEFAULT_PARAMS)
check('build_history builds v3 by default', "default='v3'" in open(os.path.join(BACKEND, 'war', 'build_history.py')).read())

print('a fresh v3 run')
inputs = os.environ.get('WAR_INPUTS', os.path.expanduser('~/baseballstats-tools/scripts/war'))
if not all(os.path.exists(os.path.join(inputs, f)) for f in ('bat_raw.pkl', 'fld2_raw.pkl', 'tz_raw.pkl', 'coverage.json',
                                                            'coverage_league.json', 'li_raw.pkl', 'bdl26.pkl', 'bdl26_li.pkl')):
    print(f'  [SKIPPED] input files not found in {inputs} (run on the machine that holds them)')
else:
    from war import golden
    from war.dbconn import conn
    r = compute(conn().cursor(), inputs, current=int(os.environ.get('WAR_SEASON', '2026')))
    check('labelled v3', r['params'] == 'v3', r['params'])
    diffs = golden.compare(golden.summary(r), json.load(open(os.path.join(HERE, 'fixtures', 'war_v3_golden.json'))))
    check('matches tests/fixtures/war_v3_golden.json', not diffs, diffs[:8])
    b, d = r['hit'][(111272, 1944)], r['hit'][(113411, 1947)]
    check('Boudreau 1944: 681 plate appearances, about 9.2 WAR', b['PA'] == 681 and 9.0 < b['war'] < 9.4, (b['PA'], b['war']))
    check("Doby 1947: Cleveland's 33 plate appearances, below 0.1 WAR", d['PA'] == 33 and d['war'] < 0.1, (d['PA'], d['war']))

print(f"\n{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
