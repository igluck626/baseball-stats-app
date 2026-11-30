"""Nightly OPS+ and ERA+ for the current season and the one before it.

Isaac 2026-11-28: build it ("1. Yes"), and keep last season's figures updating while this season's games come in
("Option B makes more sense if things are prone to change"). The method is the one approved 2026-11-11 and written
then for every season 1898-2026 (tools scripts plus/final4.py): Total Baseball park factors from our own game scores
(war/parks.py, the same code the WAR step uses), OPS+ = 100 × (OBP / lgOBP′ + SLG / lgSLG′ − 1) with the league figures
times the batting park factor ^ 0.44 and pitchers' own hitting left out of the league figures, ERA+ = 100 × lgERA′ / ERA
with the league ERA times the pitching park factor and one extra out added to IP. A traded player's line on each club
uses that club's league and park, when his club lines add up to his season row.

Run by the nightly as a separate process (`python -m plus.nightly --mode dry_run|write`). It prints one JSON report as
its last line. Exit 0 = done (written, unchanged or dry run); 2 = refused by a check (nothing written); 1 = error.

Which park factor
  • this season (S): last season's and this season's factors weighted by home games when the team's main ballpark is
    the same as last season (or unknown, reported); a different ballpark: this season alone, and until it has ten home
    and ten road games, last season's factor, labelled (the WAR step's rule, Isaac 2026-11-25: war.compute.current_park)
  • last season (S − 1): the three years S − 2, S − 1, S, each only when the team played in the same ballpark(s) as in
    S − 1 (option B: S's games count as they come in, so S − 1 moves a little through the season and settles when S ends)
  Seasons Retrosheet has published compare the parks they list (5+ home games); a season rebuilt from our game logs has
  no park ids, so it compares ballpark names instead (team_seasons.park_name, balldontlie's venue), by first word.

What it writes: player_seasons.OPS_plus and pitcher_seasons.ERA_plus, rounded to 0.1, for the rows of S − 1 and S and
nothing else; a row that can't be computed (no at-bats; no earned runs; no league or park) gets NULL, as on 2026-11-11.
Write (mode 'write' only), one transaction: lock_timeout, statement_timeout, LOCK both tables, the season rows the
calculation read must be unchanged, UPDATE only the rows whose value changes, read back every value of both seasons
equal to the plan, every other column and row unchanged by content hash; commit; read back again on a fresh connection.
"""
import argparse
import datetime as dt
import hashlib
import json
import math
import os
import subprocess
import sys
import time
from collections import Counter, defaultdict
from zoneinfo import ZoneInfo

HERE = os.path.dirname(os.path.abspath(__file__))
BACKEND = os.path.dirname(HERE)
if BACKEND not in sys.path:
    sys.path.insert(0, BACKEND)

from war import parks as _parks  # noqa: E402
from war.common import norm_team  # noqa: E402
from war.compute import DEFAULT_TEAMS, _first_word, current_park  # noqa: E402

ET = ZoneInfo('America/New_York')
LOCK_KEY = 0x504C5553                       # 'PLUS': one run at a time
K_OPS = 0.44                                # park strength on league OBP/SLG (approved 2026-11-11)
ERA_EXTRA_IP = 1 / 3                        # one extra out (approved 2026-11-11)
BAT = ['PA', 'AB', 'H', 'doubles', 'triples', 'HR', 'BB', 'HBP', 'SF']
NEL = {'NNL', 'ECL', 'ANL', 'NSL', 'EWL', 'NN2', 'NAL', 'IND', 'EAS', 'WES', 'NAC', 'INT'}
RETRO2BDL = {v: k for k, v in _parks.BDL2RETRO.items()}
TABLES = (('player_seasons', 'OPS_plus', 'ops'), ('pitcher_seasons', 'ERA_plus', 'era'))

# checks
UNCOMPUTED_ALLOW = (5, 0.01)    # rows with at-bats (earned runs) left without a value: max(5, 1% of such rows)
LEAGUE_BAND = (95.0, 105.0)     # a league's own aggregate OPS+ / ERA+ (2025: 99.6-100.4); only leagues with enough play
LEAGUE_MIN = (2000, 2000)       # ... PA for OPS+, IP for ERA+ (a week of games: the park mix alone puts a league at 94-106)
JUMP = 0.03                     # last season: a regular's value moving more than 3% (and a point) in one night, same code
                                # (2026 replay: the biggest one-night move was 0.9%, the night a club's own factor joined)
JUMP_MIN = (100, 30)            # ... a regular = this many PA / IP


class Refuse(Exception):
    pass


def commit_id():
    c = os.environ.get('RAILWAY_GIT_COMMIT_SHA')
    if c:
        return c[:7]
    try:
        return subprocess.run(['git', '-C', BACKEND, 'rev-parse', '--short', 'HEAD'], capture_output=True, text=True,
                              check=True).stdout.strip()
    except Exception:
        return 'unknown'


def code_hash():
    """8 hex over this step's code and the park code it uses: 'same code' for the one-night jump check."""
    h = hashlib.sha256()
    files = sorted(os.path.join(HERE, f) for f in os.listdir(HERE) if f.endswith('.py'))
    files += [os.path.join(BACKEND, 'war', f) for f in ('parks.py', 'compute.py', 'common.py')]
    for f in files:
        h.update(os.path.relpath(f, BACKEND).encode())
        h.update(open(f, 'rb').read())
    return h.hexdigest()[:8]


def _team(t, league):
    t = norm_team(t, league)
    return 'ANA' if t == 'LAA' else t           # the Angels are ANA in Retrosheet's codes (and in war/parks.py)


def venues(season, war_store, static_path=None):
    """{balldontlie abbreviation: main home ballpark} for `season` from the WAR step's game list (<war_store>/bdlYYYY),
    else from war/static/current_season.json's venues, else None."""
    p = os.path.join(war_store or '', f'bdl{season}', 'games.json')
    if war_store and os.path.exists(p):
        c = defaultdict(Counter)
        for g in json.load(open(p)):
            ht = g.get('home_team') if isinstance(g.get('home_team'), dict) else {}
            if not g.get('postseason') and g.get('status') == 'STATUS_FINAL' and (ht.get('id') or 0) > 0 and g.get('venue'):
                c[ht['abbreviation']][g['venue']] += 1
        if c:
            return {a: v.most_common(1)[0][0] for a, v in c.items()}
    from war import static_inputs
    return json.load(open(static_path or static_inputs.PATH)).get('venues', {}).get(str(season))


# --- the calculation ---------------------------------------------------------------------------------------------------
def compute(cur, season, war_store=None, static_path=None, teams_csv=DEFAULT_TEAMS):
    """{'ops': {(pid, year): value}, 'era': {...}, 'rows': {...}, 'notes': {...}, 'league': {...}} for S − 1 and S."""
    S, P = season, season - 1
    years = (P, S)

    def q(sql, *a):
        cur.execute(sql, a)
        return cur.fetchall()

    cols = ', '.join(f'"{c}"' for c in BAT)
    bat = q(f'SELECT player_id, year, team, league, "G", {cols}, "OPS_plus" FROM player_seasons WHERE year IN (%s, %s)', P, S)
    bst = q(f'SELECT player_id, year, team, stint_order, {cols} FROM player_season_stints WHERE year IN (%s, %s)', P, S)
    pit = q('SELECT player_id, year, team, league, "G", "IP", "ER", "ERA_plus" FROM pitcher_seasons WHERE year IN (%s, %s)', P, S)
    pst = q('SELECT player_id, year, team, stint_order, "IP", "ER" FROM pitcher_season_stints WHERE year IN (%s, %s)', P, S)
    tsr = q('SELECT year, team_id, league, park_name FROM team_seasons WHERE year BETWEEN %s AND %s', S - 2, S)

    A, one_year = _parks.build(cur, teams_csv, y0=S - 2, current=S)

    team_lg, park_name = {}, {}
    for y, t, L, pn in tsr:
        team_lg[(y, _team(t, L))] = L
        if pn and pn.strip():
            park_name[(y, _team(t, L))] = pn.strip()
    votes = defaultdict(Counter)
    for r in bat:
        if r[2] and r[3]:
            votes[(r[1], _team(r[2], r[3]))][r[3]] += 1
    for k, v in votes.items():
        team_lg.setdefault(k, v.most_common(1)[0][0])

    # ---- park factors
    V = {y: venues(y, war_store, static_path) for y in (S - 2, P, S)}
    notes = {}

    def parkset(y, t):
        p = A.get((y, t), {}).get('parks')
        return frozenset(x for x, c in p.items() if c >= 5) if p else None

    def name(y, t):
        if parkset(y, t) is None and V.get(y):           # a season rebuilt from game logs: balldontlie's venue first
            v = V[y].get(RETRO2BDL.get(t, t))
            if v:
                return v
        return park_name.get((y, t))

    def same(t, ya, yb):
        """True / False = the same main ballpark(s) in both seasons; None = no record to compare."""
        a, b = parkset(ya, t), parkset(yb, t)
        if a and b:
            return a == b
        na, nb = name(ya, t), name(yb, t)
        if na is None or nb is None:
            return None
        return _first_word(na) == _first_word(nb)

    fy = lambda yy, t: (one_year(yy, t, True), A[(yy, t)]['hg']) if (yy, t) in A else (None, 0)
    _pc = {}

    def pf(y, t, i):                                     # i = 0 batting factor, 1 pitching factor
        if (y, t, i) in _pc:
            return _pc[(y, t, i)]
        if not t or (y, t) not in team_lg:               # a row with no club (or one we can't place): no factor
            return None
        if y == S:
            s_ = same(t, S, P)
            v, note = current_park(i, s_, fy(S, t), fy(P, t))
            if note:
                notes[(y, t)] = note
            elif s_ is None and A.get((S, t), {}).get('hg'):
                notes[(y, t)] = 'no record of last season\'s ballpark: borrowed it as if unchanged'
            elif s_ is False:
                notes[(y, t)] = f'a different ballpark from last season ({name(P, t)} → {name(S, t)}): this season alone'
        else:
            use = []
            for yy in (P - 1, P, S):
                s_ = True if yy == P else same(t, yy, P)
                if s_ is None and (yy, t) in A and A[(yy, t)]['hg']:
                    notes[(y, t)] = f'no record of the {yy} ballpark: counted it as the same'
                if s_ is not False:
                    use.append(yy)
            vals = [(r, w) for r, w in (fy(yy, t) for yy in use) if r]
            v = sum(r[i] * w for r, w in vals) / sum(w for _, w in vals) if vals else None
        _pc[(y, t, i)] = v
        return v

    # ---- each player's lines (one per club when the club lines add up to the season row)
    n = lambda v: v or 0
    bst_by, pst_by = defaultdict(list), defaultdict(list)
    for r in bst:
        bst_by[(r[0], r[1])].append(r)
    for r in pst:
        pst_by[(r[0], r[1])].append(r)
    pitG = {(r[0], r[1]): r[4] or 0 for r in pit}
    bat_lines, pit_lines = {}, {}
    for r in bat:
        pid, y, team, lg, G = r[:5]
        cnt = [n(x) for x in r[5:14]]
        if not cnt[1]:
            continue
        st = bst_by.get((pid, y))
        lines = [(_team(s[2], lg), [n(x) for x in s[4:13]]) for s in sorted(st, key=lambda s: s[3])] if st else None
        if not lines or [sum(l[1][i] for l in lines) for i in (0, 1, 2, 5, 6)] != [cnt[i] for i in (0, 1, 2, 5, 6)]:
            lines = [(_team(team, lg), cnt)]
        bat_lines[(pid, y)] = dict(lg=lg, G=G or 0, cnt=cnt, lines=lines)
    for r in pit:
        pid, y, team, lg, G, IP, ER = r[:7]
        if not IP:
            continue
        st = pst_by.get((pid, y))
        lines = [(_team(s[2], lg), n(s[4]), n(s[5])) for s in sorted(st, key=lambda s: s[3])] if st else None
        if not lines or sum(l[2] for l in lines) != n(ER) or abs(sum(l[1] for l in lines) - IP) > 0.34:
            lines = [(_team(team, lg), IP, n(ER))]
        pit_lines[(pid, y)] = dict(lg=lg, IP=IP, ER=n(ER), lines=lines)

    # ---- league figures (pitchers' own hitting left out)
    def is_pitcher(pid, y, G):
        pg = pitG.get((pid, y), 0)
        return pg > 0 and pg >= 0.5 * max(G, 1)
    T = defaultdict(lambda: [0] * 9)
    for (pid, y), d in bat_lines.items():
        if is_pitcher(pid, y, d['G']):
            continue
        for team, cnt in d['lines']:
            L = team_lg.get((y, team)) or d['lg']
            T[(y, L)] = [a + b for a, b in zip(T[(y, L)], cnt)]
    T.pop((P, None), None); T.pop((S, None), None)          # rows with no league don't make a league
    LGB = {k: ((H + BB + HBP) / (AB + BB + HBP + SF), (H + D + 2 * Tr + 3 * HR) / AB)
           for k, (PA, AB, H, D, Tr, HR, BB, HBP, SF) in T.items() if AB}
    E = defaultdict(lambda: [0.0, 0])
    for (pid, y), d in pit_lines.items():
        for team, IP, ER in d['lines']:
            L = team_lg.get((y, team)) or d['lg']
            E[(y, L)][0] += IP
            E[(y, L)][1] += ER
    E.pop((P, None), None); E.pop((S, None), None)
    LGE = {k: 9 * er / ip for k, (ip, er) in E.items() if ip}

    # ---- OPS+ and ERA+
    ops, ops_parts = {}, {}
    for (pid, y), d in bat_lines.items():
        PA, AB, H, D, Tr, HR, BB, HBP, SF = d['cnt']
        oden = AB + BB + HBP + SF
        if not AB or not oden:
            continue
        xo = xs = wo = ws = 0
        ok = True
        for team, cnt in d['lines']:
            L = team_lg.get((y, team)) or d['lg']
            lv, p = LGB.get((y, L)), pf(y, team, 0)
            if lv is None or p is None:
                ok = False
                break
            w_o = cnt[1] + cnt[6] + cnt[7] + cnt[8]
            xo += w_o * lv[0] * p ** K_OPS
            wo += w_o
            xs += cnt[1] * lv[1] * p ** K_OPS
            ws += cnt[1]
        if ok and wo and ws:
            ops[(pid, y)] = 100 * (((H + BB + HBP) / oden) / (xo / wo) + ((H + D + 2 * Tr + 3 * HR) / AB) / (xs / ws) - 1)
            ops_parts[(pid, y)] = (xo, wo, xs, ws)
    era, era_parts = {}, {}
    for (pid, y), d in pit_lines.items():
        if not d['ER']:
            continue
        x = w = 0
        ok = True
        for team, IP, ER in d['lines']:
            L = team_lg.get((y, team)) or d['lg']
            lv, p = LGE.get((y, L)), pf(y, team, 1)
            if lv is None or p is None:
                ok = False
                break
            x += IP * lv * p
            w += IP
        if ok and w:
            era[(pid, y)] = 100 * (x / w) / (9 * d['ER'] / (d['IP'] + ERA_EXTRA_IP))
            era_parts[(pid, y)] = (x, w)

    # ---- each league's own aggregate (a whole league should come out near 100: the integrity check)
    league = {}
    agg = defaultdict(lambda: [0, 0, 0, 0, 0, 0, 0, 0])   # bat: OBP num, OBP den, TB, AB, xo, wo, xs, ws
    for k, (xo, wo, xs, ws) in ops_parts.items():
        d = bat_lines[k]
        if is_pitcher(k[0], k[1], d['G']):
            continue
        PA, AB, H, D, Tr, HR, BB, HBP, SF = d['cnt']
        a = agg[(k[1], d['lg'])]
        for i, v in enumerate((H + BB + HBP, AB + BB + HBP + SF, H + D + 2 * Tr + 3 * HR, AB, xo, wo, xs, ws)):
            a[i] += v
    for (y, L), a in agg.items():
        if a[1] >= LEAGUE_MIN[0]:
            league[f'{y} {L} OPS+'] = round(100 * ((a[0] / a[1]) / (a[4] / a[5]) + (a[2] / a[3]) / (a[6] / a[7]) - 1), 2)
    # ERA+: every pitcher with innings counts here, those with no earned runs too (they have no ERA+ of their own, and
    # leaving them out would put a league below 100 in April, when many relievers haven't allowed a run yet)
    eg = defaultdict(lambda: [0.0, 0.0, 0.0])               # Σ IP × league ERA × park, Σ IP, Σ ER
    for (pid, y), d in pit_lines.items():
        parts = []
        for team, IP, ER in d['lines']:
            L = team_lg.get((y, team)) or d['lg']
            lv, p = LGE.get((y, L)), pf(y, team, 1)
            if lv is None or p is None:
                parts = None
                break
            parts.append(IP * lv * p)
        if parts is None:
            continue
        e = eg[(y, d['lg'])]
        e[0] += sum(parts); e[1] += d['IP']; e[2] += d['ER']
    for (y, L), e in eg.items():
        if e[1] >= LEAGUE_MIN[1] and e[2]:
            league[f'{y} {L} ERA+'] = round(100 * (e[0] / e[1]) / (9 * e[2] / e[1]), 2)

    rows = {'ops': {(r[0], r[1]): dict(old=r[14], AB=n(r[6]), PA=n(r[5]), league=r[3]) for r in bat},
            'era': {(r[0], r[1]): dict(old=r[7], IP=float(n(r[5])), ER=n(r[6]), league=r[3]) for r in pit}}
    return dict(ops=ops, era=era, rows=rows, notes={f'{y} {t}': v for (y, t), v in sorted(notes.items(), key=str)},
                league=league)


def plan(res):
    """{'ops': {(pid, year): new or None}, 'era': {...}} for every row of the two seasons: the value to store."""
    out = {}
    for key in ('ops', 'era'):
        out[key] = {}
        for k in res['rows'][key]:
            v = res[key].get(k)
            out[key][k] = None if v is None else (round(v, 1) + 0.0)
    return out


def _same(a, b):
    if a is None or b is None:
        return a is None and b is None
    return abs(float(a) - float(b)) < 1e-9


def changes(res, new):
    return {key: sorted(k for k, v in new[key].items() if not _same(v, res['rows'][key][k]['old'])) for key in new}


# --- checks ------------------------------------------------------------------------------------------------------------
def check(res, new, season, same_code, accept_change=False):
    refuse, warn, m = [], [], {}
    allow = lambda spec, n: max(spec[0], spec[1] * n)
    for key, label, need in (('ops', 'OPS+', lambda r: r['AB'] > 0), ('era', 'ERA+', lambda r: r['IP'] > 0 and r['ER'] > 0)):
        due = [k for k, r in res['rows'][key].items() if need(r) and (r['league'] or '') not in NEL]
        miss = [k for k in due if new[key][k] is None]
        m[f'{key}_rows'] = len(due)
        m[f'{key}_uncomputed'] = len(miss)
        if len(miss) > allow(UNCOMPUTED_ALLOW, len(due)):
            refuse.append(f'{len(miss)} of {len(due)} rows that need an {label} could not be computed: {miss[:10]}')
        elif miss:
            # a career OPS+ / ERA+ reads "—" while one of its seasons has none (data_service), so these are listed
            warn.append(f'{len(miss)} rows left without an {label} (their careers show "—"): {miss[:10]}')
        bad = [k for k, v in new[key].items() if v is not None and not math.isfinite(v)]
        if bad:
            refuse.append(f'{label} not finite: {bad[:5]}')
    m['league'] = res['league']
    off = {k: v for k, v in res['league'].items() if not LEAGUE_BAND[0] <= v <= LEAGUE_BAND[1]}
    if off:
        refuse.append(f'a whole league comes out away from 100: {off}')
    for t, note in res['notes'].items():
        warn.append(f'park factor {t}: {note}')
    # last season's regulars: a big move in one night with the same code is a data problem, not a park factor drifting
    jumps = []
    for key, mins in (('ops', lambda r: r['PA'] >= JUMP_MIN[0]), ('era', lambda r: r['IP'] >= JUMP_MIN[1])):
        for k, v in new[key].items():
            r = res['rows'][key][k]
            if k[1] == season - 1 and mins(r) and v is not None and r['old'] is not None:
                a = abs(v - float(r['old']))
                jumps.append((round(a / max(abs(float(r['old'])), 1.0), 4), round(a, 1), key, k))
    jumps.sort(reverse=True)
    m['biggest_last_season_change'] = list(jumps[0]) if jumps else None
    big = [j for j in jumps if j[0] > JUMP and j[1] > 1.0]
    if same_code and big:
        (refuse if not accept_change else warn).append(
            f'last season\'s {big[0][2]} for {big[0][3]} would move {big[0][1]} ({big[0][0]:.1%}) in one night with the '
            f'same code ({len(big)} rows over {JUMP:.0%})')
    return refuse, warn, m


# --- write -------------------------------------------------------------------------------------------------------------
def _inputs_digest(cur, season):
    """The columns the calculation reads from the two seasons' rows, their club lines and the clubs' league and park (a
    change to anything else, a timestamp or the column this step writes, is not a reason to refuse)."""
    bc = ', '.join(f'"{c}"' for c in BAT)
    sqls = [(f'SELECT md5(string_agg(md5(row(player_id, year, team, league, "G", {bc})::text), \'\' ORDER BY player_id, year)) '
             'FROM player_seasons WHERE year IN (%s, %s)', (season - 1, season)),
            ('SELECT md5(string_agg(md5(row(player_id, year, team, league, "G", "IP", "ER")::text), \'\' ORDER BY player_id, year)) '
             'FROM pitcher_seasons WHERE year IN (%s, %s)', (season - 1, season)),
            (f'SELECT md5(string_agg(md5(row(player_id, year, team, stint_order, {bc})::text), \'\' '
             'ORDER BY player_id, year, stint_order, team)) FROM player_season_stints WHERE year IN (%s, %s)', (season - 1, season)),
            ('SELECT md5(string_agg(md5(row(player_id, year, team, stint_order, "IP", "ER")::text), \'\' '
             'ORDER BY player_id, year, stint_order, team)) FROM pitcher_season_stints WHERE year IN (%s, %s)', (season - 1, season)),
            ('SELECT md5(string_agg(md5(row(year, team_id, league, park_name)::text), \'\' ORDER BY year, team_id)) '
             'FROM team_seasons WHERE year BETWEEN %s AND %s', (season - 2, season))]
    h = []
    for sql, args in sqls:
        cur.execute(sql, args)
        h.append(cur.fetchone()[0])
    return hashlib.sha256('|'.join(map(str, h)).encode()).hexdigest()[:16]


def _others(cur, season):
    """Count and content hash of each table with the written column left out for the two seasons."""
    out = []
    for tbl, col, _k in TABLES:
        cur.execute(f"SELECT count(*), md5(string_agg(md5(CASE WHEN year IN (%s, %s) THEN (to_jsonb(x) - '{col}')::text "
                    f"ELSE x::text END), '' ORDER BY player_id, year)) FROM {tbl} x", (season - 1, season))
        out.append(cur.fetchone())
    return out


def _read_values(cur, season):
    out = {}
    for tbl, col, key in TABLES:
        cur.execute(f'SELECT player_id, year, "{col}" FROM {tbl} WHERE year IN (%s, %s)', (season - 1, season))
        out[key] = {(p, y): v for p, y, v in cur.fetchall()}
    return out


def _equal(got, new):
    for key in new:
        if set(got[key]) != set(new[key]):
            return f'{key}: rows differ ({len(set(got[key]) ^ set(new[key]))})'
        for k, v in new[key].items():
            if not _same(got[key][k], v):
                return f'{key} {k}: stored {got[key][k]!r}, planned {v!r}'
    return None


def write(dsn, season, new, changed, digest):
    """The guarded update. Returns a dict; raises Refuse (rolled back)."""
    import psycopg2
    import psycopg2.errors
    from psycopg2.extras import execute_values
    conn = psycopg2.connect(dsn)
    try:
        cur = conn.cursor()
        cur.execute("SET lock_timeout = '10s'")
        cur.execute("SET statement_timeout = '120s'")
        try:
            cur.execute('LOCK TABLE player_seasons, pitcher_seasons IN SHARE ROW EXCLUSIVE MODE')
        except psycopg2.errors.LockNotAvailable:
            raise Refuse('the season tables stayed locked for 10 seconds (a nightly phase writing): try again later')
        if _inputs_digest(cur, season) != digest:
            raise Refuse('the season rows changed after the calculation read them (a nightly phase wrote meanwhile)')
        before = _others(cur, season)
        updated = {}
        for tbl, col, key in TABLES:
            vals = [(k[0], k[1], new[key][k]) for k in changed[key]]
            if not vals:
                updated[key] = 0
                continue
            n = 0
            for i in range(0, len(vals), 1000):          # one statement per page; rowcount is per statement, so add up
                chunk = vals[i:i + 1000]
                execute_values(cur, f'UPDATE {tbl} t SET "{col}" = v.new::double precision FROM (VALUES %s) AS '
                                    'v(pid, yr, new) WHERE t.player_id = v.pid AND t.year = v.yr', chunk, page_size=len(chunk))
                n += cur.rowcount
            if n != len(vals):
                raise Refuse(f'{tbl}: updated {n} rows, planned {len(vals)}')
            updated[key] = n
        bad = _equal(_read_values(cur, season), new)
        if bad:
            raise Refuse(f'read-back differs inside the transaction: {bad}')
        if _others(cur, season) != before:
            raise Refuse('other columns or rows changed')
        conn.commit()
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()
    conn2 = psycopg2.connect(dsn)                    # never trust the writer's own return: read back fresh
    try:
        cur2 = conn2.cursor()
        bad = _equal(_read_values(cur2, season), new)     # only this step writes these two columns
    finally:
        conn2.close()
    if bad:
        raise RuntimeError(f'COMMITTED, but the fresh read-back differs: {bad}')
    # (other rows and columns were proven unchanged inside the transaction, under the lock; after the commit the
    # nightly may legitimately write them, so they aren't compared again here)
    return {'updated': updated, 'fresh_read_back': 'equal', 'others_unchanged': [b[0] for b in before]}


# --- the run -----------------------------------------------------------------------------------------------------------
def run(season, mode, dsn, war_store=None, now=None, accept_change=False, static_path=None):
    import psycopg2
    t0 = time.time()
    now = now or dt.datetime.now(dt.timezone.utc)
    rep = {'season': season, 'seasons': [season - 1, season], 'mode': mode, 'started': now.isoformat(),
           'commit': commit_id(), 'status': None}
    lock = psycopg2.connect(dsn)
    lock.autocommit = True
    try:
        lc = lock.cursor()
        lc.execute('SELECT pg_try_advisory_lock(%s)', (LOCK_KEY,))
        if not lc.fetchone()[0]:
            return dict(rep, status='locked')
        conn = psycopg2.connect(dsn)
        try:
            conn.set_session(isolation_level='REPEATABLE READ', readonly=True)
            cur = conn.cursor()
            res = compute(cur, season, war_store=war_store, static_path=static_path)
            digest = _inputs_digest(cur, season)
        finally:
            conn.close()
        new = plan(res)
        code = code_hash()
        changed = changes(res, new)
        # the stored values are the last WRITTEN run's: the jump check applies when that run had this code
        same_code = (_last_written() or {}).get('code') == code
        refuse, warn, m = check(res, new, season, same_code, accept_change)
        rep.update(code=code, inputs=digest, measures=m, warnings=warn,
                   changes={key: len(v) for key, v in changed.items()},
                   changes_by_season={key: dict(Counter(k[1] for k in v)) for key, v in changed.items()})
        if refuse:
            return dict(rep, status='refused', refusals=refuse, seconds=round(time.time() - t0, 1))
        if not any(changed.values()):
            return dict(rep, status='unchanged', seconds=round(time.time() - t0, 1))
        if mode != 'write':
            return dict(rep, status='dry_run', seconds=round(time.time() - t0, 1))
        lc.execute('SELECT 1')
        rep['write'] = write(dsn, season, new, changed, digest)
        return dict(rep, status='written', seconds=round(time.time() - t0, 1))
    except Refuse as e:
        return dict(rep, status='refused', refusals=[str(e)], seconds=round(time.time() - t0, 1))
    finally:
        lock.close()


REPORTS = None                                       # set by main(): <root>/reports


def _last_written():
    try:
        return json.load(open(os.path.join(REPORTS, 'last_written.json'))) if REPORTS else None
    except (OSError, ValueError):
        return None


def save_report(root, rep, keep=60):
    """<root>/reports/latest.json and a dated copy (the last `keep` kept), for the status endpoint and monitoring."""
    if rep.get('status') == 'locked':
        return rep
    d = os.path.join(root, 'reports')
    os.makedirs(d, exist_ok=True)
    rep = dict(rep, finished=dt.datetime.now(dt.timezone.utc).isoformat())
    stamp = rep['finished'][:19].replace(':', '').replace('-', '')
    names = [f'{stamp}-{rep.get("season")}.json', 'latest.json'] + (['last_written.json'] if rep.get('status') == 'written' else [])
    for name in names:
        tmp = os.path.join(d, f'.{name}.tmp')
        with open(tmp, 'w') as f:
            json.dump(rep, f, default=str)
        os.replace(tmp, os.path.join(d, name))
    for n in sorted(x for x in os.listdir(d) if x[:1].isdigit())[:-keep]:
        os.remove(os.path.join(d, n))
    return rep


def main(argv=None):
    global REPORTS
    ap = argparse.ArgumentParser(description='Nightly OPS+ and ERA+ for the current season and the one before it')
    ap.add_argument('--mode', choices=('dry_run', 'write'), default='dry_run')
    ap.add_argument('--season', type=int, help='default: this year (Eastern)')
    ap.add_argument('--root', default=os.environ.get('PLUS_STORE', '/data/plus'), help='where reports are saved')
    ap.add_argument('--war-store', default=os.environ.get('WAR_STORE', '/data/war'),
                    help="the WAR step's balldontlie store (this season's ballparks)")
    ap.add_argument('--no-report', action='store_true', help="don't save the report")
    ap.add_argument('--accept-change', action='store_true',
                    help='one-off: let a big night-to-night change of last season through (after checking it)')
    a = ap.parse_args(argv)
    season = a.season or dt.datetime.now(ET).year
    REPORTS = os.path.join(a.root, 'reports')
    dsn = os.environ.get('DATABASE_URL')
    if not dsn:
        print(json.dumps({'season': season, 'status': 'error', 'error': 'DATABASE_URL is not set'}))
        return 1
    try:
        rep = run(season, a.mode, dsn, war_store=a.war_store, accept_change=a.accept_change)
    except Exception as e:
        import traceback
        rep = {'season': season, 'mode': a.mode, 'status': 'error', 'error': f'{type(e).__name__}: {e}',
               'traceback': traceback.format_exc()[-2000:]}
    if not a.no_report:
        try:
            rep = save_report(a.root, rep)
        except OSError as e:
            rep['report_not_saved'] = str(e)
    print(json.dumps(rep, default=str))
    return {'refused': 2, 'error': 1}.get(rep['status'], 0)


if __name__ == '__main__':
    sys.exit(main())
