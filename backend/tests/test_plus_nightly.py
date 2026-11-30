#!/usr/bin/env python3
"""The nightly OPS+/ERA+ step (plus/nightly.py) on a made-up four-club league.

⚠️ THE CHECKS THAT MATTER:
  • the park adjusts both ways: the same batting line is worth less in the hitters' park, the same pitching line more
  • option B (Isaac 2026-11-28): last season's figures take this season's games in as they come, but only for a club
    in the same ballpark; a club that moved keeps last season's own years, and this season uses its new park alone
  • a row with no club or league stays blank (and is listed); too many blank rows refuse the night
  • the write changes OPS_plus / ERA_plus of the two seasons and nothing else, reads back equal, and a second night with
    nothing new writes nothing
  • the season rows changing between the calculation and the write refuse it (a nightly phase writing meanwhile)
  • last season's regular moving more than 3% in one night with the same code refuses (unless accept_change)
  • a second run while one holds the lock stops; dry runs never write
Embedded Postgres (pgserver; FAILS without it). Standalone, no pytest. Run: <backend python> backend/tests/test_plus_nightly.py
"""
import csv
import datetime as dt
import json
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, '..'), os.path.join(HERE, '..', 'api')]
results = []


def check(label, ok, detail=''):
    results.append(bool(ok))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ('' if ok else f'  ({detail})'))


import pgserver  # noqa: E402
import psycopg2  # noqa: E402
from sqlalchemy import create_engine  # noqa: E402

from database.models import Base  # noqa: E402
from plus import nightly as N  # noqa: E402

TMP = tempfile.mkdtemp(prefix='plus_')
srv = pgserver.get_server(os.path.join(TMP, 'pg'), cleanup_mode='stop')
DSN = srv.get_uri()
Base.metadata.create_all(create_engine(DSN), tables=[Base.metadata.tables[t] for t in (
    'player_seasons', 'pitcher_seasons', 'player_season_stints', 'pitcher_season_stints', 'team_seasons',
    'team_game_results', 'retro_game_info', 'batting_gamelogs')])
TEAMS = ['AAA', 'BBB', 'CCC', 'DDD']                    # AAA: a hitters' park; DDD moves to a new park in 2026
TEAMS_CSV = os.path.join(TMP, 'Teams.csv')
with open(TEAMS_CSV, 'w', newline='') as f:
    w = csv.writer(f)
    w.writerow(['yearID', 'lgID', 'teamID', 'teamIDretro'])
    for y in (2023, 2024, 2025):
        for t in TEAMS:
            w.writerow([y, 'AL', t, t])
STATIC = os.path.join(TMP, 'static.json')
json.dump({'venues': {'2026': {'AAA': 'Alpha Park', 'BBB': 'Beta Field', 'CCC': 'Gamma Stadium', 'DDD': 'Omega Yard'}}},
          open(STATIC, 'w'))
N.DEFAULT_TEAMS = TEAMS_CSV
_compute = N.compute
N.compute = lambda cur, season, war_store=None, static_path=None, teams_csv=None: _compute(
    cur, season, war_store=None, static_path=STATIC, teams_csv=TEAMS_CSV)
N.REPORTS = os.path.join(TMP, 'reports')

conn = psycopg2.connect(DSN)
conn.autocommit = True
cur = conn.cursor()


def runs(y, h, a, i):
    """Scores: AAA's park (and DDD's new one in 2026) adds runs for both sides; the home side wins two games in three."""
    hitters = h == 'AAA' or (h == 'DDD' and y == 2026)
    base = 6 if hitters else 4
    return (base + 1, base - 1) if i % 3 else (base - 1, base + 1)


PARK = {'AAA': 'ALP01', 'BBB': 'BET01', 'CCC': 'GAM01', 'DDD': 'DEL01'}
for y in (2024, 2025, 2026):
    for t in TEAMS:
        name = {'AAA': 'Alpha Park', 'BBB': 'Beta Field', 'CCC': 'Gamma Stadium', 'DDD': 'Delta Dome'}[t]
        cur.execute('INSERT INTO team_seasons (year, team_id, league, park_name) VALUES (%s, %s, %s, %s)',
                    (y, t, 'AL', None if y == 2026 else name))
    n = 0
    for h in TEAMS:
        for a in TEAMS:
            if h == a:
                continue
            for i in range(5):
                n += 1
                hs, as_ = runs(y, h, a, i)
                gid = f'retro-{h}{y}{n:04d}'
                if y < 2026:
                    cur.execute('INSERT INTO team_game_results (game_id, season, home_team, away_team, home_score, away_score, '
                                'played) VALUES (%s, %s, %s, %s, %s, %s, true)', (gid, y, h, a, hs, as_))
                    cur.execute('INSERT INTO retro_game_info (game_id, season, park_id) VALUES (%s, %s, %s)', (gid, y, PARK[h]))
                else:
                    for pid, ha, opp, ts, os_ in ((9001, 'H', a, hs, as_), (9002, 'A', h, as_, hs)):
                        cur.execute('INSERT INTO batting_gamelogs (player_id, game_id, game_date, season, opponent, home_away, '
                                    'team_score, opp_score) VALUES (%s, %s, %s, 2026, %s, %s, %s, %s)',
                                    (pid, f'g{n}', dt.date(2026, 5, 1) + dt.timedelta(days=n % 100), opp, ha, ts, os_))
LINE = dict(PA=500, AB=440, H=120, doubles=25, triples=2, HR=15, BB=50, HBP=5, SF=5)
bc = ', '.join(f'"{c}"' for c in LINE)
pid = 100
for y in (2024, 2025, 2026):
    for t in TEAMS:
        for k in range(3):
            pid += 1
            cur.execute(f'INSERT INTO player_seasons (player_id, year, team, league, "G", {bc}, "OPS_plus") VALUES '
                        f'(%s, %s, %s, \'AL\', 120, {", ".join(["%s"] * len(LINE))}, %s)',
                        (pid, y, t, *LINE.values(), 123.4 if y == 2024 else None))
        for k in range(2):
            pid += 1
            cur.execute('INSERT INTO pitcher_seasons (player_id, year, team, league, "G", "IP", "ER", "ERA_plus") VALUES '
                        '(%s, %s, %s, \'AL\', 30, 150.0, %s, %s)', (pid, y, t, 60 + 10 * k, 99.9 if y == 2024 else None))
cur.execute('INSERT INTO pitcher_seasons (player_id, year, team, league, "G", "IP", "ER") VALUES (900, 2026, %s, \'AL\', 10, 12.0, 0)',
            ('BBB',))                                   # no earned runs: no ERA+, and that's not a gap
cur.execute(f'INSERT INTO player_seasons (player_id, year, team, league, "G", {bc}) VALUES '
            f'(901, 2026, NULL, NULL, 5, {", ".join(["%s"] * len(LINE))})', tuple(LINE.values()))   # no club, no league


def pid_of(y, t, k=0, pitcher=False):
    cur.execute(f'SELECT player_id FROM {"pitcher" if pitcher else "player"}_seasons WHERE year = %s AND team = %s '
                'ORDER BY player_id', (y, t))
    return cur.fetchall()[k][0]


def computed(season=2026):
    c = psycopg2.connect(DSN)
    try:
        res = N.compute(c.cursor(), season)
        return res, N.plan(res)
    finally:
        c.close()


def stored(table, col, y):
    cur.execute(f'SELECT player_id, "{col}" FROM {table} WHERE year = %s', (y,))
    return dict(cur.fetchall())


def table_hash():
    cur.execute("SELECT md5(string_agg(md5((to_jsonb(x) - 'OPS_plus')::text), '' ORDER BY player_id, year)) FROM player_seasons x")
    a = cur.fetchone()[0]
    cur.execute("SELECT md5(string_agg(md5((to_jsonb(x) - 'ERA_plus')::text), '' ORDER BY player_id, year)) FROM pitcher_seasons x")
    return a, cur.fetchone()[0]


print('the calculation')
res, new = computed()
a26, b26 = pid_of(2026, 'AAA'), pid_of(2026, 'BBB')
check('the same batting line is worth less in the hitters\' park (AAA) than elsewhere',
      new['ops'][(a26, 2026)] < new['ops'][(b26, 2026)], (new['ops'][(a26, 2026)], new['ops'][(b26, 2026)]))
pa, pb = pid_of(2026, 'AAA', 0, True), pid_of(2026, 'BBB', 0, True)
check('the same pitching line is worth more there', new['era'][(pa, 2026)] > new['era'][(pb, 2026)],
      (new['era'][(pa, 2026)], new['era'][(pb, 2026)]))
check('the club that moved is reported, with both ballparks', 'Delta Dome → Omega Yard' in res['notes'].get('2026 DDD', ''),
      res['notes'])
check('no other club is reported', set(res['notes']) == {'2026 DDD'}, res['notes'])
check('a row with no club or league stays blank', new['ops'][(901, 2026)] is None)
check('a pitcher with no earned runs has no ERA+', new['era'][(900, 2026)] is None)
check('values are rounded to 0.1', all(v is None or round(v, 1) == v for k in new for v in new[k].values()))
check('only the two seasons are planned', {k[1] for key in new for k in new[key]} == {2025, 2026})
lg = res['league']
check('the whole league comes out near 100', all(95 <= v <= 105 for v in lg.values()) and '2026 AL OPS+' in lg, lg)
r, w, m = N.check(res, new, 2026, False)
check('the blank no-club row is listed, not refused', not r and any('1 rows left without an OPS+' in x for x in w), (r, w))

print('option B: last season takes this season\'s games in, same ballpark only')
a25, d25 = pid_of(2025, 'AAA'), pid_of(2025, 'DDD')
with_26 = (new['ops'][(a25, 2025)], new['ops'][(d25, 2025)])
cur.execute('CREATE TABLE hold AS SELECT * FROM batting_gamelogs')
cur.execute('DELETE FROM batting_gamelogs')
_, new0 = computed()
cur.execute('INSERT INTO batting_gamelogs SELECT * FROM hold')
cur.execute('DROP TABLE hold')
check('AAA (same park): its 2025 figure changes once 2026\'s games count', new0['ops'][(a25, 2025)] != with_26[0],
      (new0['ops'][(a25, 2025)], with_26[0]))
check('DDD (moved): its 2025 figure ignores 2026\'s games', new0['ops'][(d25, 2025)] == with_26[1],
      (new0['ops'][(d25, 2025)], with_26[1]))

print('the write')
h0 = table_hash()
rep = N.run(2026, 'dry_run', DSN)
check('a dry run reports the changes and writes nothing', rep['status'] == 'dry_run' and table_hash() == h0
      and all(v is None for v in stored('player_seasons', 'OPS_plus', 2026).values()), rep.get('status'))
rep = N.save_report(TMP, N.run(2026, 'write', DSN))
s26 = stored('player_seasons', 'OPS_plus', 2026)
check('written: every value of both seasons equals the plan', rep['status'] == 'written'
      and all(N._same(s26[p], v) for (p, y), v in new['ops'].items() if y == 2026)
      and all(N._same(stored('pitcher_seasons', 'ERA_plus', 2025)[p], v) for (p, y), v in new['era'].items() if y == 2025), rep)
check('every other column and row is unchanged (2024\'s values too)', table_hash() == h0
      and set(stored('player_seasons', 'OPS_plus', 2024).values()) == {123.4}
      and set(stored('pitcher_seasons', 'ERA_plus', 2024).values()) == {99.9})
check('the fresh read-back is in the report', (rep.get('write') or {}).get('fresh_read_back') == 'equal', rep.get('write'))
rep2 = N.run(2026, 'write', DSN)
check('a second night with nothing new writes nothing', rep2['status'] == 'unchanged', rep2.get('status'))

print('guards')
c = psycopg2.connect(DSN)
c.set_session(isolation_level='REPEATABLE READ', readonly=True)
digest = N._inputs_digest(c.cursor(), 2026)
c.close()
cur.execute('UPDATE player_seasons SET "H" = "H" + 1 WHERE player_id = %s AND year = 2026', (b26,))
res2, new2 = computed()
try:
    N.write(DSN, 2026, new2, N.changes(res2, new2), digest)
    check('season rows changed after the calculation: refused', False)
except N.Refuse as e:
    check('season rows changed after the calculation: refused, nothing written', 'changed after' in str(e)
          and N._same(stored('player_seasons', 'OPS_plus', 2026)[b26], new['ops'][(b26, 2026)]), str(e))
cur.execute('UPDATE player_seasons SET "H" = "H" - 1 WHERE player_id = %s AND year = 2026', (b26,))
old = new['ops'][(a25, 2025)]
cur.execute('UPDATE player_seasons SET "OPS_plus" = %s WHERE player_id = %s AND year = 2025', (round(old * 1.1, 1), a25))
rep = N.run(2026, 'dry_run', DSN)
check('last season\'s regular moving 10% overnight with the same code: refused', rep['status'] == 'refused'
      and 'in one night' in ' '.join(rep['refusals']), rep.get('refusals'))
rep = N.run(2026, 'write', DSN, accept_change=True)
check('...accept_change lets it through, with a warning', rep['status'] == 'written'
      and any('in one night' in x for x in rep['warnings']), (rep.get('status'), rep.get('refusals')))
N.save_report(TMP, rep)
for p in range(910, 920):
    cur.execute(f'INSERT INTO player_seasons (player_id, year, team, league, "G", {bc}) VALUES '
                f'(%s, 2026, NULL, NULL, 5, {", ".join(["%s"] * len(LINE))})', (p, *LINE.values()))
rep = N.run(2026, 'write', DSN)
check('too many rows that can\'t be computed: refused, nothing written', rep['status'] == 'refused'
      and 'could not be computed' in ' '.join(rep['refusals']), rep.get('refusals'))
cur.execute('DELETE FROM player_seasons WHERE player_id BETWEEN 910 AND 919')
r, _w, _m = N.check(dict(res, league={'2026 AL OPS+': 120.0}), new, 2026, False)
check('a whole league far from 100: refused', any('away from 100' in x for x in r), r)
print('big nights and busy tables')
for p in range(20000, 21500):                     # 1,500 more rows of 2025: more than one 1,000-row page
    cur.execute(f'INSERT INTO player_seasons (player_id, year, team, league, "G", {bc}) VALUES '
                f'(%s, 2025, \'CCC\', \'AL\', 20, {", ".join(["%s"] * len(LINE))})', (p, *[max(1, v // 10) for v in LINE.values()]))
rep = N.save_report(TMP, N.run(2026, 'write', DSN, accept_change=True))
s25 = stored('player_seasons', 'OPS_plus', 2025)
check('a night changing more than 1,000 rows of a table is written, every page counted',
      rep['status'] == 'written' and rep['write']['updated']['ops'] >= 1500
      and all(s25[p] is not None for p in range(20000, 21500)), (rep.get('status'), rep.get('refusals'), rep.get('write')))
busy = psycopg2.connect(DSN)
busy.cursor().execute('LOCK TABLE pitcher_seasons IN EXCLUSIVE MODE')
cur.execute('UPDATE player_seasons SET "OPS_plus" = NULL WHERE player_id = 20000 AND year = 2025')
rep = N.run(2026, 'write', DSN)
check('tables kept locked by another writer: refused (not an error), nothing written', rep['status'] == 'refused'
      and 'locked' in ' '.join(rep['refusals']) and stored('player_seasons', 'OPS_plus', 2025)[20000] is None, rep.get('refusals'))
busy.rollback(); busy.close()
lk = psycopg2.connect(DSN)
lk.cursor().execute('SELECT pg_advisory_lock(%s)', (N.LOCK_KEY,))
check('a second run while one holds the lock stops', N.run(2026, 'write', DSN)['status'] == 'locked')
lk.close()

print(f'\n{sum(results)}/{len(results)} passed')
sys.exit(0 if all(results) else 1)
