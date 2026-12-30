"""Traded seasons on the team- and league-filtered leaderboards.

A traded player's season row carries ONE team (and that team's league), so
before this a filtered board credited his whole season to one club and left
him off the other. Isaac, 2026-12-02:

  1. (a) A team board ranks only what he did FOR THAT CLUB; the AL / NL filter
     splits the same way (his AL clubs only).
  2. (a) A traded season with no reliable club split (no breakdown) is LEFT OFF
     both clubs' boards — never credited whole to one of them.

The club lines are the player page's (season_teams: Retrosheet if it adds up
exactly, else Lahman, else none; the current season checked live against the
nightly stints), so a board and the player page always agree.

⚠️ WHOLE-SEASON STATS CAN'T BE SPLIT YET. WAR / oWAR / dWAR / OPS+ / ERA+ are
rated per season, not per club, so a traded season is left off team boards for
those stats (and off a league board unless every club was in that league) until
per-club values exist (Isaac's next two steps).

⚠️ A CLUB VALUE IS USED ONLY WHERE IT IS KNOWN. A column the club rows don't
verify counts as 0 only when the season row itself has 0 (or, for a finished
season, has nothing recorded — the season row's own rates read that as 0).
Otherwise the value is unknown and the line isn't ranked on any stat that needs
it. A missing value is never a guess.
"""
from __future__ import annotations

import logging
import os
import sys
import threading
import time
from typing import Optional

from sqlalchemy import text

from database import connection

# The club-split rule lives with the loader in scripts/ (main.py puts it on the path too).
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "scripts"))
import load_season_teams as rule  # noqa: E402
import season_teams  # noqa: E402

log = logging.getLogger(__name__)

WHOLE_SEASON = {"WAR", "oWAR", "dWAR", "OPS+", "ERA+"}

# Club code → the team_seasons codes that carry its league when the code itself has no row that year
# (Lahman names the AL Brewers ML4 and the Milwaukee Braves ML1; Retrosheet's ANA is Lahman's LAA).
_LEAGUE_ALIAS = {"MLN": ["ML1"], "MIL": ["ML4"], "ANA": ["LAA", "CAL"], "WSN": ["WAS", "MON"]}

_LEAGUES_TTL = 600
_leagues_cache: dict = {"at": 0.0, "map": {}}


def _leagues(db) -> dict:
    """{(year, team code): league} from team_seasons, cached ten minutes."""
    now = time.time()
    if now - _leagues_cache["at"] > _LEAGUES_TTL or not _leagues_cache["map"]:
        rows = db.execute(text("SELECT year, team_id, league FROM team_seasons")).all()
        _leagues_cache["map"] = {(int(y), t): lg for y, t, lg in rows if t}
        _leagues_cache["at"] = now
    return _leagues_cache["map"]


def club_league(leagues: dict, year: int, code: str) -> Optional[str]:
    lg = leagues.get((year, code))
    if lg is None:
        for alt in _LEAGUE_ALIAS.get(code, ()):
            lg = leagues.get((year, alt))
            if lg is not None:
                break
    return lg


def _season_rows(db, role: str, keys) -> dict:
    """The season rows of `keys`: {(player_id, year): {team, league, <STORE columns>}}."""
    if not keys:
        return {}
    t = rule.TABLES[role]
    cols = season_teams._cols(rule.STORE[role])
    pids = [k[0] for k in keys]
    years = [k[1] for k in keys]
    rows = db.execute(text(
        f"SELECT s.player_id, s.year, s.team, s.league, {', '.join('s.' + c for c in cols.split(', '))} "
        f"FROM {t['season']} s JOIN unnest(CAST(:p AS bigint[]), CAST(:y AS int[])) AS k(player_id, year) "
        f"ON s.player_id = k.player_id AND s.year = k.year"), {"p": pids, "y": years}).mappings().all()
    return {(r["player_id"], r["year"]): dict(r) for r in rows}


_TRADED_TTL = 600
_traded_cache: dict = {}
_traded_locks = {"bat": threading.Lock(), "pit": threading.Lock()}


def _traded_with_rows(db, role: str) -> tuple[dict, dict]:
    """Every traded season of `role` (season_teams.traded_seasons) and its season row, kept ten
    minutes: ~8,000 batting seasons take 1-2 s to assemble, and they only change with the nightly.

    ⚠️ BUILT ONCE, NEVER BY EVERY WAITING REQUEST. Home asks for eight team boards together; when the
    copy ran out each of them rebuilt it at the same moment, and the page took nine seconds instead of
    one (measured on the live server, 2026-12-30). An old copy is served while one background thread
    replaces it; with no copy at all, the first request builds and the others wait for its result."""
    hit = _traded_cache.get(role)
    if hit is None:
        with _traded_locks[role]:
            hit = _traded_cache.get(role) or _build_traded(db, role)
    elif time.time() - hit[0] >= _TRADED_TTL and _traded_locks[role].acquire(blocking=False):
        try:
            threading.Thread(target=_refresh_traded, args=(role,), name=f"club-boards-{role}", daemon=True).start()
        except RuntimeError:                    # no thread to spare: the old copy stands, the next request retries
            _traded_locks[role].release()
    return hit[1], hit[2]


def _build_traded(db, role: str) -> tuple:
    started = time.time()
    traded = season_teams.traded_seasons(db, role)
    hit = _traded_cache[role] = (started, traded, _season_rows(db, role, list(traded)))
    return hit


def _refresh_traded(role: str) -> None:
    """Replace `role`'s copy on a session of its own. The caller holds the role's lock; it is released here."""
    try:
        with connection.get_session() as db:
            _build_traded(db, role)
    except Exception as exc:  # noqa: BLE001 — the old copy stays in use, and the next request tries again
        log.warning("club boards (%s): refresh failed, keeping the old copy: %s", role, exc)
    finally:
        _traded_locks[role].release()


def warm(reason: str) -> None:
    """Build both roles' copies off the request path: at startup, and after the nightly changes them."""
    started = time.time()
    for role, lock in _traded_locks.items():
        lock.acquire()
        _refresh_traded(role)
    log.info("club boards warmup (%s): %.1fs", reason, time.time() - started)


def _part(role: str, col: str, club_value, season_value, year: int):
    """One club's value of `col` for summing, or None when it isn't known (see the module note)."""
    if club_value is not None:
        return rule.outs(club_value) if (role == "pit" and col == "IP") else int(club_value)
    if season_value is None:
        return 0 if year <= rule.LAST_LOADED_SEASON else None
    return 0 if float(season_value) == 0 else None


def _matches_team(code: str, team: str, matchers: dict) -> bool:
    m = matchers.get(team)
    return bool(m) and code in (m.get("codes") or [])


def plan(db, role: str, *, stat: str, team: Optional[str], league: Optional[str],
         year_from: Optional[int], year_to: Optional[int], matchers: dict, season_matches) -> tuple[set, list]:
    """(drop, lines) for a filtered board.

    `drop` — the (player_id, year) season rows the board must NOT rank as they stand (a traded season
    whose row the filter would otherwise pick up whole). `lines` — what replaces them: one line per
    traded season that has a breakdown, summing only the clubs inside the filter:
      {player_id, year, team (the club shown), league, parts: {column: int | None}, pa_floor}
    (IP in outs). Whole-season stats get no lines. `season_matches(row)` says whether a season row
    passes the board's SQL team/league filter."""
    if not team and not league:
        return set(), []
    traded, seasons = _traded_with_rows(db, role)
    lo = -1 if year_from is None else year_from
    hi = 10 ** 6 if year_to is None else year_to
    leagues = _leagues(db)
    store = rule.STORE[role]
    drop: set = set()
    lines: list = []
    for key, info in traded.items():
        if not lo <= key[1] <= hi:
            continue
        srow = seasons.get(key)
        if srow is None:
            continue
        year = key[1]
        clubs = [(c["team"], club_league(leagues, year, c["team"]), c["stats"]) for c in info["teams"]]
        if team is None and all(lg == league for _, lg, _ in clubs):
            continue                      # every club in the league: the season row is already right
        if season_matches(srow):
            drop.add(key)
        if stat in WHOLE_SEASON or info["source"] is None:
            continue                      # can't be split: left off (decision 2a / whole-season note)
        inside = [c for c in clubs
                  if (team is None or _matches_team(c[0], team, matchers)) and (league is None or c[1] == league)]
        if not inside:
            continue
        parts = {}
        for col in store:
            vals = [_part(role, col, st.get(col), srow.get(col), year) for _, _, st in inside]
            parts[col] = None if any(v is None for v in vals) else sum(vals)
        floor = None
        if role == "bat":
            floor = sum(v for v in (parts.get(c) for c in ("AB", "BB", "HBP", "SH", "SF")) if v is not None)
        lines.append({"player_id": key[0], "year": year, "team": inside[-1][0], "league": inside[-1][1],
                      "parts": parts, "pa_floor": floor})
    return drop, lines


# ---------------------------------------------------------------------------
# A line's value on a board — the same formulas and rounding as the season rows
# ---------------------------------------------------------------------------

_BAT_COUNT = {"HR": "HR", "RBI": "RBI", "H": "H", "R": "R", "SB": "SB", "BB": "BB",
              "2B": "doubles", "3B": "triples", "SO": "SO", "PA": "PA", "AB": "AB"}
_PIT_COUNT = {"SO": "SO", "W": "W", "SV": "SV", "H": "H", "BB": "BB", "HR": "HR", "CG": "CG", "SHO": "SHO"}


def _need(p: dict, *cols):
    vals = [p.get(c) for c in cols]
    return None if any(v is None for v in vals) else vals


def bat_value(p: dict, stat: str, *, rounded: bool = True) -> Optional[float]:
    """A batting line's `stat` from its parts (None when a needed part is unknown)."""
    r = (lambda v, d: round(v, d)) if rounded else (lambda v, d: v)
    if stat in _BAT_COUNT:
        v = p.get(_BAT_COUNT[stat])
        return None if v is None else float(v)
    if stat in ("AVG", "SLG", "ISO", "OBP", "OPS"):
        got = _need(p, "AB", "H", "doubles", "triples", "HR")
        if not got or not got[0]:
            return None
        ab, h, d, t, hr = got
        avg, slg = h / ab, (h + d + 2 * t + 3 * hr) / ab
        if stat == "AVG":
            return r(avg, 3)
        if stat == "SLG":
            return r(slg, 3)
        if stat == "ISO":
            return r(slg - avg, 3)
        o = _need(p, "BB", "HBP", "SF")
        if not o:
            return None
        bb, hbp, sf = o
        den = ab + bb + hbp + sf
        if not den:
            return None
        obp = (h + bb + hbp) / den
        return r(obp, 3) if stat == "OBP" else r(obp + slg, 3)
    if stat in ("K%", "BB%"):
        got = _need(p, "PA", "SO" if stat == "K%" else "BB")
        return r(got[1] / got[0], 3) if got and got[0] else None
    if stat == "wOBA":
        got = _need(p, "AB", "H", "doubles", "triples", "HR", "BB", "IBB", "HBP", "SF")
        if not got:
            return None
        ab, h, d, t, hr, bb, ibb, hbp, sf = got
        ubb = bb - ibb
        den = ab + ubb + sf + hbp
        if den <= 0:
            return None
        num = 0.69 * ubb + 0.72 * hbp + 0.89 * (h - d - t - hr) + 1.27 * d + 1.62 * t + 2.10 * hr
        return r(num / den, 3)
    return None


def pit_value(p: dict, stat: str, *, rounded: bool = True) -> Optional[float]:
    """A pitching line's `stat` from its parts (IP in outs)."""
    r = (lambda v, d: round(v, d)) if rounded else (lambda v, d: v)
    if stat in _PIT_COUNT:
        v = p.get(_PIT_COUNT[stat])
        return None if v is None else float(v)
    outs = p.get("IP")
    if stat == "IP":
        return None if outs is None else round(outs / 3.0, 3)
    if not outs:
        return None
    ip = outs / 3.0
    if stat == "ERA":
        got = _need(p, "ER")
        return r(9 * got[0] / ip, 2) if got else None
    if stat == "WHIP":
        got = _need(p, "BB", "H")
        return r((got[0] + got[1]) / ip, 3) if got else None
    if stat == "SO/9":
        got = _need(p, "SO")
        return r(9 * got[0] / ip, 2) if got else None
    if stat == "BB/9":
        got = _need(p, "BB")
        return r(9 * got[0] / ip, 2) if got else None
    if stat == "FIP":
        got = _need(p, "HR", "BB", "HBP", "SO")
        if not got:
            return None
        hr, bb, hbp, so = got
        return r((13 * hr + 3 * (bb + hbp) - 2 * so) / ip + 3.10, 2)
    return None


def qualifies(line: dict, role: str, eligibility: Optional[str], min_pa: int, min_ip: float) -> bool:
    """The board's PA / IP qualifier on the club line (a PA the clubs don't verify is judged on the
    plate appearances they do — AB + BB + HBP + SH + SF known — which can only be fewer)."""
    if eligibility == "PA":
        pa = line["parts"].get("PA")
        return (pa if pa is not None else (line["pa_floor"] or 0)) >= min_pa
    if eligibility == "IP":
        outs = line["parts"].get("IP")
        return outs is not None and outs / 3.0 >= min_ip
    return True


def value(line: dict, role: str, stat: str) -> Optional[float]:
    return (bat_value if role == "bat" else pit_value)(line["parts"], stat)
